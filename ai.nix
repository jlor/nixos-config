# Local AI: NInfer serving an uncensored Qwen4-35B-A3B on the RTX 5090.
#
# Replaces the Ollama setup this file grew out of. The trade is deliberate:
# NInfer is written for this exact GPU and gives a 256k context, but it serves
# exactly one model and is built from source on this machine. See docs/ai.md.
{ pkgs, ... }:

let
  ninfer = pkgs.callPackage ./pkgs/ninfer.nix { };

  # The client for the local model. Claude Code can't fill this role: it
  # implements Anthropic's *platform*, while NInfer implements only the wire
  # format, so every hosted feature 400s — the effort vocabulary, server-side
  # web_search, and thinking.display='omitted' all did. omp speaks
  # openai-completions instead and runs web_search client-side, so the local
  # model gains search rather than losing it. ~/.omp config is in home.nix.
  omp = pkgs.callPackage ./pkgs/omp.nix { };

  # Qwen4-35B-A3B with the refusal directions removed — OpenUncensored's
  # directional ablation of the base weights (78 tensors, the residual writers
  # in layers 8-33), quantized to a native NInfer v3 artifact against the
  # official neroued artifact's activation calibration divisors.
  # Apache-2.0, like the official checkpoints.
  #
  # Not huihui-ai's abliteration, which is what the Qwen3.8 artifact used:
  # huihui does publish Huihui-Qwen4-35B-A3B-abliterated, but the only .ninfer
  # conversion of it needs the NInfer-all fork ("stock NInfer builds refuse
  # these files"), and this repo builds upstream NInfer.
  #
  # Checksum is the one published in the repo's model card, repeated in its
  # artifact manifest. Bump both together.
  modelRepo = "tuolaku/qwen4_35b_a3b_uncensored_allowA4.ninfer";
  modelFile = "qwen4_35b_a3b_uncensored_allowA4.ninfer";
  modelSha256 = "c5b3cd1dabd7f2e57b185aa5a918f9b3c6e1f3b35b175df7161ccc26915e6b5c";

  stateDir = "/var/lib/ninfer";
  modelPath = "${stateDir}/${modelFile}";

  # Public HTTP name, pinned so clients don't depend on whatever name is stored
  # inside the artifact (which is "Qwen4-35B-A3B-Uncensored-A4"). Purely an
  # alias; it selects no behaviour. Must match the model id in
  # config/omp/models.yml.
  modelId = "qwen4-35b-a3b";
  port = 8080;
in
{
  # `ninfer-serve --help`, and the one-shot `ninfer` CLI for poking at an
  # artifact. Note the CLI loads its own copy of the weights, so stop the
  # service first or the two fight over VRAM.
  environment.systemPackages = [ ninfer omp ];

  users.users.ninfer = {
    isSystemUser = true;
    group = "ninfer";
    home = stateDir;
    description = "NInfer inference server";
  };
  users.groups.ninfer = { };

  # Fetched into /var/lib/ninfer rather than the Nix store on purpose: a store
  # fetch would stall every nixos-rebuild switch — and so every comin deploy —
  # behind a 32 GiB download. This runs in the background instead, the way
  # Ollama's loadModels used to, and is a no-op once the model is in place.
  #
  # This artifact is a native v3 container, so unlike the Qwen3.8 one it goes
  # straight into place: no v2->v3 upgrade step, no second 20 GiB rewrite, and
  # no unpinnable uuid4 — the file that is verified is the file that is served.
  # That was the repo's one admitted gap in reproducibility, and it is gone.
  systemd.services.ninfer-model = {
    description = "Download the NInfer model artifact";
    # A permanent failure (a stale modelSha256, say) should end up in
    # `systemctl --failed`, not retry a 32 GiB download forever.
    startLimitIntervalSec = 6 * 3600;
    startLimitBurst = 10;
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.curl pkgs.coreutils ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "ninfer";
      Group = "ninfer";
      StateDirectory = "ninfer";
      # A 32 GiB download; systemd must not give up on it.
      TimeoutStartSec = "infinity";
      # Back off 60s → 10m over five failures: a boot-time race against
      # network-online.target still recovers in a minute, while a network that
      # stays down is retried every 10 minutes instead of every minute.
      Restart = "on-failure";
      RestartSec = "60s";
      RestartSteps = 5;
      RestartMaxDelaySec = "10m";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };

    script = ''
      set -euo pipefail

      expected=${modelSha256}
      stamp=${stateDir}/.verified

      # The stamp records the checksum of the artifact in place, so the 32 GiB
      # hash is not repeated on every boot. It is also what makes a modelSha256
      # bump re-download: the stamp no longer matches, so the guard falls
      # through even though a file of that name exists.
      if [ -e ${modelPath} ] && [ "$(cat "$stamp" 2>/dev/null)" = "$expected" ]; then
        echo "Model already present and verified."
        exit 0
      fi

      echo "Downloading the uncensored artifact (32 GiB, resumable)..."
      curl --fail --location --retry 5 --retry-delay 10 \
        --continue-at - \
        --output ${modelPath}.part \
        "https://huggingface.co/${modelRepo}/resolve/main/${modelFile}"

      echo "Verifying checksum..."
      actual=$(sha256sum ${modelPath}.part | cut -d' ' -f1)
      if [ "$actual" != "$expected" ]; then
        echo "checksum mismatch: got $actual, expected $expected" >&2
        rm -f ${modelPath}.part
        exit 1
      fi

      mv ${modelPath}.part ${modelPath}
      printf '%s\n' "$expected" > "$stamp"
      echo "Model ready."

      # The old Qwen3.8 artifact is deliberately *not* removed here: leaving it
      # means a `git revert` of this change comes back up without a 20 GiB
      # re-download. Reclaim the space by hand once Qwen4 has proven itself:
      #   sudo rm /var/lib/ninfer/qwen3_8_27b_nvfp4.ninfer
    '';
  };

  # Deliberately not in any target's wants: started on demand with
  # `sudo systemctl start ninfer`. The server pins ~30 GiB of the 5090's 32 GiB
  # for weights and the context pool the whole time it is up, which leaves a
  # game nothing to work with, so it does not belong in the boot path.
  # `requires` still pulls in ninfer-model, which is a no-op once the artifact
  # is in place.
  systemd.services.ninfer = {
    description = "NInfer inference server (uncensored Qwen4-35B-A3B NVFP4)";
    after = [ "ninfer-model.service" ];
    requires = [ "ninfer-model.service" ];

    serviceConfig = {
      # Three of the flags this unit used to pass no longer exist at the pinned
      # rev, so the engine bump and this rewrite have to land together:
      #   --kv-capacity       -> --context-capacity, and it now takes a byte
      #                          SIZE, not a token count
      #   --lm-head-draft     -> --proposal-head full
      #   --device-state-slots  gone; the context pool covers KV and State
      #
      # Flags below are upstream's own RTX 5090 recipe for this checkpoint.
      # 262144 is the context it publishes measurements at, which is *more*
      # than the 204800 the Qwen3.8 artifact managed: the MoE is 19.6-20.2 GiB
      # resident and the 10.73 GiB NF4 PLE n-gram table lives in host RAM
      # (--ple-placement auto picks that on a 5090; the box has 60 GiB), so
      # fp8 KV over a hybrid GDN/QSA stack fits a longer window than the dense
      # 27B did.
      #
      # --context-capacity auto rather than a number: "auto uses the startup
      # budget", i.e. the engine sizes the shared KV/State pool from whatever
      # is left after weights, and hard-coding bytes here would just be a
      # worse guess than its own measurement.
      #
      # One lane, not two — unchanged, and for the same reason. The context
      # pool is shared while --max-context is per request, so two lanes
      # oversubscribe it 2:1 with nothing catching that at admission. On the
      # old setup two large agent turns arriving together made the second
      # write run past its reservation ("KV write exceeds its page
      # reservation", HTTP 500) and left the engine wedged, 503ing every later
      # request until a restart. Nothing in the Qwen4 path says that class of
      # bug is gone, omp is a single user anyway, and a second request waiting
      # on the first is the cheap, safe failure mode.
      #
      # This artifact does carry a DFlash2 draft, which the Qwen3.8 one did
      # not — hence dflash2 at 7 draft tokens instead of MTP at 3.
      ExecStart = ''
        ${ninfer}/bin/ninfer-serve ${modelPath} \
          --host 127.0.0.1 \
          --port ${toString port} \
          --model-id ${modelId} \
          --max-context 262144 \
          --context-capacity auto \
          --max-concurrency 1 \
          --kv-dtype fp8 \
          --ple-placement auto \
          --spec dflash2 --draft-tokens 7 \
          --proposal-head full \
          --preserve-thinking \
          --chat-template ${ninfer.chatTemplate}
      '';

      User = "ninfer";
      Group = "ninfer";
      StateDirectory = "ninfer";
      Restart = "on-failure";
      RestartSec = "10s";

      # It pins the 10.73 GiB NF4 PLE n-gram table in host memory, plus the
      # host context cache; the systemd default of 8 MiB would fail the
      # allocation outright.
      LimitMEMLOCK = "infinity";
      LimitNOFILE = 65536;

      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      # No syscall filter: CUDA and liburing both need more than @system-service
      # reliably allows, and the endpoint is bound to localhost anyway.
    };
  };
}
