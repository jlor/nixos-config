# NInfer: a from-scratch C++/CUDA inference engine for a single RTX 5090.
# https://github.com/Neroued/ninfer (Apache-2.0)
#
# Not in nixpkgs, so the derivation lives here. Two things about it are unusual:
#
#  - It is RTX 5090-only by construction. CMakeLists.txt hard-rejects any
#    CMAKE_CUDA_ARCHITECTURES other than 120a, so this package dies the day the
#    GPU changes. nixpkgs' cudaCapabilities doesn't model the "a" suffix, which
#    is why the architecture goes in as a raw cmake flag.
#  - There is no binary cache for it. 564 CUDA/C++ translation units get built
#    locally on every bump of this file or of cudaPackages.
{ lib
, fetchFromGitHub
, runCommand
, cmake
, ninja
, pkg-config
, autoAddDriverRunpath
, cudaPackages_13_1
, ffmpeg
, libjpeg
, hwloc
, liburing
, curl
}:

let
  # Upstream validates on CUDA 13.4 but builds its own container on 13.1, and
  # 13.1 is the newest complete set in nixos-26.05: cudaPackages_13_3.cuda_cccl
  # evaluates as "0-unsupported". sm_120a needs >= 12.8 either way.
  cudaPackages = cudaPackages_13_1;
in
cudaPackages.backendStdenv.mkDerivation (finalAttrs: {
  pname = "ninfer";
  # No tags and no releases upstream, so pin a commit. Bumping it means a long
  # local CUDA rebuild, so it is deliberately manual: renovate.json only tracks
  # flake.lock and GitHub Actions, and neither sees this rev.
  #
  # This rev is the one upstream published its own Qwen4-35B-A3B measurements
  # against, so it is the engine the artifact's serve recipe is known good on.
  # Anything older has no src/models/qwen4 at all.
  version = "0-unstable-2026-12-05";

  src = fetchFromGitHub {
    owner = "Neroued";
    repo = "ninfer";
    rev = "2e805846161afe47f7eb5a3739f72d3c310d829b";
    hash = "sha256-Q1RHYOxFNyopheuc1RwRTpCfb4FCIYGxC9VsAbvLmR0=";
  };

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    cudaPackages.cuda_nvcc
    # Puts /run/opengl-driver/lib on the RUNPATH so the real libcuda.so.1 from
    # the Nvidia driver is found at runtime, not the stub we link against.
    autoAddDriverRunpath
  ];

  buildInputs = [
    cudaPackages.cuda_cudart # CUDA::cudart, and the libcuda stub for CUDA::cuda_driver
    cudaPackages.cuda_cccl # Thrust/CUB headers
    cudaPackages.cuda_nvtx # CUDA::nvtx3
    # <cuda_profiler_api.h>, included by src/runtime/executor/measurement.cpp —
    # the --gpu-timing support that is new in this rev. No find_package covers
    # it, so a missing input is not a configure error: it compiles for several
    # minutes and then fails on the include. That is why the configure-only
    # check in docs/ai.md is necessary but not sufficient.
    cudaPackages.cuda_profiler_api
    ffmpeg # libavformat, libavcodec, libavutil, libswscale
    # find_package(JPEG) in cmake/Dependencies.cmake, linked as JPEG::JPEG by
    # src/media/CMakeLists.txt. New in the 2026-12-05 rev: src/media/decode has
    # its own jpeg.cpp against <jpeglib.h> now instead of decoding stills
    # through ffmpeg, so the October rev built fine without this.
    libjpeg
    hwloc
    liburing
    curl
  ];

  cmakeFlags = [
    (lib.cmakeFeature "CMAKE_CUDA_ARCHITECTURES" "120a")
    (lib.cmakeBool "NINFER_BUILD_APPS" true)
    (lib.cmakeBool "BUILD_TESTING" false)
    (lib.cmakeBool "NINFER_BUILD_BENCHMARKS" false)
  ];

  # FindCUDAToolkit expects the libcuda stub under <toolkit>/lib64/stubs; with
  # nixpkgs' split CUDA packages it sits in cuda_cudart's own lib/stubs.
  env.NVCC_PREPEND_FLAGS = "-L${lib.getLib cudaPackages.cuda_cudart}/lib/stubs";

  # The server and the CLI are the products; tests and benchmarks are off above.
  ninjaFlags = [ "ninfer" "ninfer-serve" ];

  # Upstream ships no install target: "run NInfer from its source build tree".
  #
  # The engine is split across five SHARED libraries (ninfer_ops, ninfer_core,
  # ninfer_cpu, ninfer_cpu_executor, ninfer_moe_cpu), so installing just the two
  # binaries produces a package that builds cleanly and then cannot start:
  # `ldd ninfer-serve` reports libninfer_*.so => not found. They go to $out/lib,
  # and postFixup puts that on the RUNPATH.
  installPhase = ''
    runHook preInstall
    install -Dm755 apps/ninfer apps/ninfer-serve -t "$out/bin"

    # Globbed rather than listed: which libraries exist is upstream's business
    # and has already changed once. Fail loudly if the split changes again and
    # this finds nothing, instead of shipping another package that cannot start.
    mapfile -t libs < <(find . -name 'libninfer_*.so*' -type f)
    if [ "''${#libs[@]}" -eq 0 ]; then
      echo "no libninfer_*.so found; did upstream go back to static linking?" >&2
      exit 1
    fi
    install -Dm755 "''${libs[@]}" -t "$out/lib"
    runHook postInstall
  '';

  # nixpkgs' ld wrapper turns every -L into a RUNPATH entry, which would leave
  # the libcuda stub ahead of the real driver and break at load time. This runs
  # after autoAddDriverRunpath, so the driver entry it added survives.
  # Also prepends $out/lib so the binaries and the libraries find each other;
  # the build tree paths they were linked against do not exist in the output.
  postFixup = ''
    for f in "$out"/bin/* "$out"/lib/*.so*; do
      kept=$(patchelf --print-rpath "$f" | tr ':' '\n' | grep -v '/lib/stubs$' | paste -sd: -)
      patchelf --set-rpath "$out/lib''${kept:+:$kept}" "$f"
    done
  '';

  # Qwen4's chat template accepts only xhigh/high/low/off as a reasoning effort
  # and *raises* on anything else instead of clamping ("Unsupported reasoning
  # effort"). Clients send their own ladders, so this folds the foreign rungs
  # onto Qwen's.
  #
  # omp reaches the template through `chat_template_kwargs.reasoning_effort` on
  # /v1/chat/completions (not a top-level field), which NInfer passes straight
  # in. Captured off the wire, omp clamps to its catalog's ceiling itself:
  #
  #   omp --thinking=     sends            needs mapping
  #   minimal, off        minimal          yes -> off
  #   low                 low              no
  #   medium              medium           yes -> high
  #   high, xhigh, max    high             no
  #   auto (the default)  high             no
  #
  # Smaller than the Qwen3.8 version of this patch, because Qwen4's ladder is a
  # 1:1 match for omp's once the two names omp uses and Qwen4 doesn't are
  # mapped: omp minimal/low/medium/high -> Qwen4 off/low/high/xhigh in spirit,
  # but `high` is left alone on purpose.
  #
  # `high` passes through rather than folding up to xhigh — the opposite of
  # what the Qwen3.8 patch did, and for the same reason. There, `high` was not
  # a rung at all and xhigh was the template's default, so mapping up was
  # forced. Here `high` *is* the template's own default, so passing it through
  # is what makes an explicit high behave like sending no effort at all.
  # Folding it to xhigh would instead silently run every default omp request at
  # maximum reasoning.
  #
  # `medium` rounds up to `high` (the nearer rung, and the default) rather than
  # down to `low`.
  #
  # `minimal` maps to `off`, which Qwen3.8 could not express — it had no off
  # rung, so `--thinking=off` used to land on `low` and still think a little.
  # It now actually disables thinking, which is what was asked for.
  #
  # `max` needs no mapping: omp never emits it, but /v1/messages is still
  # served, where the vocabulary is low/medium/high/xhigh/max — and medium is
  # handled above while max is already valid here.
  #
  # Genuinely unknown values still raise — the guard is widened, not removed.
  #
  # Patched rather than vendored so a `rev` bump picks up upstream's template
  # and only this normalisation stays ours.
  passthru.chatTemplate =
    runCommand "qwen4-effort-normalised.jinja" { } ''
      install -Dm644 ${finalAttrs.src}/tools/chat_templates/qwen4.jinja "$out"
      substituteInPlace "$out" \
        --replace-fail \
        "{%- set effort = reasoning_effort -%}" \
        "{%- set effort = reasoning_effort -%}{%- if effort == 'medium' -%}{%- set effort = 'high' -%}{%- elif effort == 'minimal' -%}{%- set effort = 'off' -%}{%- endif -%}"
    '';

  meta = {
    description = "Single-GPU C++/CUDA inference engine for Qwen checkpoints on an RTX 5090";
    homepage = "https://github.com/Neroued/ninfer";
    license = lib.licenses.asl20;
    mainProgram = "ninfer-serve";
    platforms = [ "x86_64-linux" ];
  };
})
