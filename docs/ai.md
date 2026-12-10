# AI

Two agents, two backends: **Claude Code against Anthropic** for real work, and
**omp against a local model on the 5090** for offline, private or idle-curiosity
work. Configured in `ai.nix` (the server, the model, both clients),
`pkgs/ninfer.nix` (the engine), `pkgs/omp.nix` (the local client) and `home.nix`
(omp's provider list).

- **Claude Code:** `claude` (log in on first run). Anthropic's API only — see
  "Why not Claude Code locally" below.
- **omp:** `omp` ([oh-my-pi](https://github.com/can1357/oh-my-pi)) for the local
  model. `omp` for a session, `omp -p "..."` for one shot,
  `omp --model ninfer/qwen4-35b-a3b` to force the local provider, `omp models ninfer`
  to check discovery. Its `web_search` runs client-side, so the local model can
  still search the web.
- **The engine:** [NInfer](https://github.com/Neroued/ninfer) serves an
  uncensored Qwen4-35B-A3B NVFP4. Written for this exact GPU, so it's two to three
  times faster than Ollama was, with a 262,144-token context instead of 64k.
  - **Not started at boot.** It holds ~30 GiB of the card's 32 GiB for as long as
    it runs, which leaves a game nothing to work with, so it's started on demand:
    ```bash
    sudo systemctl start ninfer   # and `stop` when you're done
    ```
  - `systemctl status ninfer` shows the server, `curl localhost:8080/health` its
    readiness, and `GET /v1/models` the model id and effective context length.
    Startup takes a few seconds while the weights load; omp will fail to
    connect until `/health` is ready.
  - For a plain chat without a client:
    ```bash
    curl http://127.0.0.1:8080/v1/chat/completions \
      -H 'Content-Type: application/json' \
      -d '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"hello"}],"max_tokens":256}'
    ```
- Local models are far weaker than Claude at multi-step coding; good for offline
  use, quick questions and privacy-sensitive code.

## Why not Claude Code locally

There used to be a `claude-local` wrapper pointing Claude Code at NInfer. It was
removed because it could not be made to work: Claude Code implements Anthropic's
**platform**, while NInfer implements only the **wire format**. Every hosted
feature returns a 400, and they surface one at a time as Claude Code decides to
use them:

| Feature | Result |
|---|---|
| `output_config.effort: high` | Was rejected by Qwen3.8's chat template; `high` is a valid rung on Qwen4, so this one happens to have healed |
| `web_search_20250305` | *"requires its predefined prompt schema or server executor, which NInfer does not provide"* |
| `thinking.display: omitted` | *"requires encrypted hidden-reasoning restore semantics that NInfer does not provide"* |

Each needs a separate workaround, and there is no reason to think the list is
finished — note that the effort row healed by accident, on a model swap, not
because anything was fixed. omp avoids the whole class by speaking
`openai-completions`.

## Reasoning effort is normalised

Qwen4's chat template accepts only `xhigh`/`high`/`low`/`off` and **raises** on
anything else rather than clamping, so `pkgs/ninfer.nix` patches it and passes
it with `--chat-template`.

omp reaches the template via `chat_template_kwargs.reasoning_effort`, which
NInfer forwards verbatim. What it actually sends, captured off the wire — note
it clamps `xhigh`/`max` down to `high` itself:

| `omp --thinking=` | sends | mapped to |
|---|---|---|
| `minimal`, `off` | `minimal` | `off` |
| `low` | `low` | unchanged |
| `medium` | `medium` | `high` |
| `high`, `xhigh`, `max`, `auto` (default) | `high` | unchanged |

Only one mapped rung comes up in normal use (`--thinking=off`), but the patch is
still load-bearing: `medium` would otherwise raise.

This is a smaller patch than the Qwen3.8 one it replaces, and inverts one of its
decisions. `high` now passes through **untouched** rather than folding up to
`xhigh`, for the same reason the old patch folded it: the goal is that an
explicit `high` behaves like sending no effort at all, and `high` is Qwen4's own
default where `xhigh` was Qwen3.8's. Folding it would silently run every default
omp request at maximum reasoning.

`minimal` maps to `off`, which Qwen3.8 couldn't express — it had no `off` rung,
so `--thinking=off` used to land on `low` and still think a little. It now
actually disables thinking.

`medium` rounds up to `high` (the nearer rung, and the default). `max` needs no
mapping now: omp never emits it, and on the `/v1/messages` endpoint NInfer still
serves — ladder `low`/`medium`/`high`/`xhigh`/`max` — `medium` is handled above
and `max` is already valid. Genuinely unknown values still raise.

## The model

[OpenUncensored's directional ablation](https://huggingface.co/OpenUncensored/Qwen4-35B-A3B-Uncensored)
of Qwen4-35B-A3B — the refusal directions removed from the base weights, 78
tensors differing from stock (the residual writers in layers 8–33) — quantized
to a native `.ninfer` artifact and published as
[`tuolaku/qwen4_35b_a3b_uncensored_allowA4.ninfer`](https://huggingface.co/tuolaku/qwen4_35b_a3b_uncensored_allowA4.ninfer).
Apache-2.0, like the official checkpoints. Removing refusals also costs some
instruction-following accuracy, which is the part that shows up when driving an
agent loop rather than chatting.

Not huihui-ai's abliteration, which the Qwen3.8 artifact used. huihui does
publish [`Huihui-Qwen4-35B-A3B-abliterated`](https://huggingface.co/huihui-ai/Huihui-Qwen4-35B-A3B-abliterated),
but the only `.ninfer` conversion of it needs the **NInfer-all** fork — "stock
NInfer builds refuse these files" — and this repo builds upstream NInfer. If a
stock-compatible huihui conversion appears, it's a drop-in `modelRepo` /
`modelFile` / `modelSha256` change.

`ninfer-model.service` downloads it in the background after the first boot and
verifies it against the checksum published in the repo's model card. The
download is resumable and the unit is a no-op once the model is in place, so a
failed download just retries — after a minute at first, backing off to every ten
minutes, and giving up into `systemctl --failed` after ten tries in six hours so
a permanent failure stops re-downloading. `journalctl -fu ninfer-model` follows
it; starting `ninfer` before it finishes just waits on it, since the server
requires the unit.

Budget 32 GiB of free space. This artifact is a native **v3** container, so it
goes straight into place — no v2→v3 upgrade step, and so no second full-size
rewrite and no transient double copy. That upgrade used to be the one place this
setup fell short of the repo's usual reproducibility (its tool stamped a fresh
`uuid4` into every output, leaving nothing to pin a checksum against); the file
that is verified is now the file that is served.

The artifact carries text, vision, MTP **and** a DFlash2 draft, which the
Qwen3.8 one lacked — so `ai.nix` runs `--spec dflash2 --draft-tokens 7
--proposal-head full`. Its 10.73 GiB NF4 PLE n-gram table is resident in host
RAM rather than VRAM (`--ple-placement auto` picks that on a 5090; `host` and
`disk` are the explicit alternatives). Vision is off, because it has to be
chosen at startup and costs VRAM; add `--vision` to `ExecStart` for image and
video prompts.

Vision being off is a two-sided setting: `config/omp/models.yml` declares
`input: [text]` to match. Without it omp assumes an openai-completions provider
takes images, and its `snapcompact` compaction method — which archives older
history as dense PNGs to save tokens — sends image blocks the server rejects
with `400 Vision is disabled for this server`. That fails *compaction*, not just
image prompts, so a long session stops being able to continue at all. If you add
`--vision`, add `image` back to the `input` list in the same change; budget for
it first, since the fixed vision allocations plus the media buffers
(`--media-cache-capacity` 1GiB and `--media-live-capacity` 2GiB by default) land
on a card where the 256k context pool already leaves little free, so expect to
lower `--max-context` to fit.

NInfer serves exactly one resident model per process, so unlike Ollama there's no
pulling another one on a whim. Swapping means editing `ai.nix` and
re-downloading; the official (censored) artifact is at
[`neroued/Qwen4-35B-A3B-NInfer`](https://huggingface.co/neroued/Qwen4-35B-A3B-NInfer),
whose serve recipe this one's flags are taken from.

## Building it

NInfer isn't in nixpkgs, so `pkgs/ninfer.nix` builds it from a pinned commit.
Two consequences worth knowing:

- **No binary cache.** 1,669 ninja targets compile on this machine — measured
  at **~9 minutes** on the 9800X3D's 16 cores. It happens when
  `pkgs/ninfer.nix` changes *at all* (`installPhase` and `postFixup` are part of
  the derivation hash, so even an install-only fix is a full rebuild) or when
  `cudaPackages_13_1` moves under it — including via a Renovate lock bump, which
  lands unattended through comin. The CUDA *toolkit* itself still comes from
  `cache.nixos-cuda.org`; only NInfer is built locally. The patched chat
  template hangs off `passthru`, which is outside the derivation hash, so
  retuning the effort mapping doesn't trigger a rebuild.
- **Upstream has no install target** ("run NInfer from its source build tree"),
  so `installPhase` places the artifacts by hand — and the engine is split
  across five `SHARED` libraries (`ninfer_ops`, `ninfer_core`, `ninfer_cpu`,
  `ninfer_cpu_executor`, `ninfer_moe_cpu`). Installing only the two binaries
  builds cleanly and then cannot start, with `libninfer_*.so => not found`. The
  libraries are globbed into `$out/lib` and `postFixup` prepends that to the
  RUNPATH; the glob fails the build if it ever matches nothing.
- **It is 5090-only by construction.** Upstream's CMake rejects any CUDA
  architecture other than `sm_120a`, so the package stops building the day the
  GPU changes.

Upstream has no tags or releases, so the commit in `pkgs/ninfer.nix` is bumped by
hand; Renovate doesn't watch it. To bump: set `rev`, run
`nix-prefetch-url --unpack https://github.com/Neroued/ninfer/archive/<rev>.tar.gz`,
convert with `nix hash convert --to sri --hash-algo sha256 <hash>`, and check
upstream's artifact format hasn't moved — it already broke v2 once.

Two things change across revs that CI cannot catch for you, because CI only
evaluates — both of them bit the Qwen4 bump:

- **Diff `cmake/Dependencies.cmake`** for new `find_package` /
  `pkg_check_modules` lines and add the matching `buildInputs`. The 2026-12-05
  rev added `find_package(JPEG)` (upstream grew its own
  `src/media/decode/jpeg.cpp` instead of decoding stills through ffmpeg), and a
  missing input fails in `configurePhase` — which at least fails in seconds
  rather than after a long compile.
- **Diff the `ninfer-serve` flags**, from the table in
  `src/product/config/schema.cpp`. A removed flag only shows up when the service
  fails to start, long after the build succeeded. The Qwen4 bump renamed
  `--kv-capacity` to `--context-capacity` (and changed it from a token count to
  a byte size), replaced `--lm-head-draft` with `--proposal-head`, and dropped
  `--device-state-slots` outright.

**Don't try to review a bump by reading diffs — build it.** The Qwen4 bump
failed three times in a row, each time one layer further out than the last
review had checked: a missing `find_package` input (configure), a missing bare
`#include` that no `find_package` covers (compile, minutes in), and five
uninstalled shared libraries (link, only visible via `ldd`). The build is ~9
minutes; that is cheaper than a failed deploy, because **comin retries a broken
build every 30 seconds forever** and each retry costs all 16 cores.

So the procedure after setting `rev` and `hash` is:

```bash
# 1. Build it for real, on a branch, before opening the PR.
nix build -L --no-link --impure --expr '
  let p = (builtins.getFlake "/home/jlor/nixos-config").nixosConfigurations.desktop.pkgs;
  in p.callPackage ./pkgs/ninfer.nix {}'

# 2. Prove it can actually start: nothing unresolved.
ldd result/bin/ninfer-serve | grep "not found"

# 3. Prove every flag in ai.nix's ExecStart still exists, by running it against
#    a path that does not exist. The engine echoes each accepted argument with
#    [argv:N] provenance and should fail only on "open: No such file or
#    directory" — any other error is a flag that moved.
result/bin/ninfer-serve /nonexistent.ninfer --host 127.0.0.1 --port 8080 ...
```

CUDA 13.1 is pinned rather than the newest available: upstream builds its own
container on 13.1, and `cudaPackages_13_3` is incomplete in nixos-26.05
(`cuda_cccl` evaluates as `0-unsupported`).

## omp's configuration

`~/.omp/agent/models.yml` comes from `config/omp/models.yml` in this repo, so
the provider definition is declarative. It repeats three values that `ai.nix`
owns — the port, the model id and the context window — and nothing checks that
they agree, so change them together. A `contextWindow` larger than the engine's
own ceiling just means omp builds prompts the engine then refuses.

`~/.omp/agent/config.yml` is deliberately **not** managed. omp rewrites it at
runtime (`omp setup`, `/model`, `/settings`), so declaring it would either fight
the app or drift silently from the repo. The consequence is that the chosen
default model is machine state, not repo state: after a reinstall, run
`omp setup` once, or use `omp --model ninfer/qwen4-35b-a3b` explicitly. Upstream
ships a home-manager module that writes `config.yml` as a *writable* copy for
this reason; this repo does not use it (see `pkgs/omp.nix` for why the flake
isn't consumed at all).

omp is packaged from its published release binary rather than built from source
— the full build is 2,076 derivations with no binary cache. Version bumps are
manual; the procedure is in `pkgs/omp.nix`.

## The CLI

`ninfer` (one-shot) and `ninfer-serve` are on `PATH`. The CLI loads its own copy
of the weights, so stop the service first:

```bash
sudo systemctl stop ninfer
ninfer /var/lib/ninfer/qwen4_35b_a3b_uncensored_allowA4.ninfer \
  --prompt "Explain prefill and decode." --max-context 32768 --max-new 2048
```
