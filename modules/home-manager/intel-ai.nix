{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.custom.intel-ai;

  # Same llama.cpp, two backends. SYCL is the fastest one measured on this
  # chip; Vulkan needs no oneAPI toolchain and sometimes wins on xe, so both
  # are provided and can be A/B tested with llama-bench-{sycl,vk}.
  llamaSycl = pkgs.llama-cpp.override { syclSupport = true; };
  llamaVulkan = pkgs.llama-cpp.override { vulkanSupport = true; };

  # Both builds install the same binary names, and they also ship the ggml
  # backend libraries inside `bin/` (loaded by name at runtime), so the two
  # packages cannot be copied under a prefix nor merged into one environment.
  # Dispatch to the real paths instead: `llama-sycl bench -m model.gguf`.
  mkLlama =
    name: package: extraEnv:
    pkgs.writeShellApplication {
      inherit name;
      text = ''
        ${extraEnv}
        if [ "$#" -eq 0 ]; then
          echo "usage: ${name} <cli|server|bench|quantize|tokenize|...> [args...]" >&2
          exit 2
        fi
        subcommand="$1"
        shift
        exec ${package}/bin/llama-"$subcommand" "$@"
      '';
    };

  # Defaults that keep the iGPU and the compositor from fighting each other:
  # full offload, flash attention, small batch bursts (the desktop shares both
  # the compute engines and the memory bus with the model).
  gpuFlags = "-ngl 99 -fa on -b 1024 -ub 256";

  # SYCL-specific environment: sysman telemetry, a persistent JIT kernel cache
  # (the first run compiles kernels for the GPU), and the knob nixpkgs itself
  # uses to keep the SYCL backend stable on integrated GPUs.
  syclEnv = ''
    export ZES_ENABLE_SYSMAN=1
    export SYCL_CACHE_PERSISTENT=1
    export SYCL_CACHE_DIR="${config.xdg.cacheHome}/sycl"
    export GGML_SYCL_USE_ASYNC_MEM_OP=0
  '';

  mkBench =
    name: package: extraEnv:
    pkgs.writeShellApplication {
      inherit name;
      text = ''
        ${extraEnv}
        exec ${package}/bin/llama-bench ${gpuFlags} -p 512 -n 128 -d 0,8192 "$@"
      '';
    };

  mkServe =
    name: package: extraEnv:
    pkgs.writeShellApplication {
      inherit name;
      text = ''
        ${extraEnv}
        exec ${package}/bin/llama-server ${gpuFlags} -c 32768 --cache-reuse 256 \
          --host 127.0.0.1 --port 8080 "$@"
      '';
    };

  llamaSyclTools = mkLlama "llama-sycl" llamaSycl syclEnv;
  llamaVulkanTools = mkLlama "llama-vk" llamaVulkan "";

  openvinoPython = pkgs.python3.withPackages (ps: [
    ps.openvino
    ps.openvino-genai
    ps.huggingface-hub # `hf download` for OpenVINO/GGUF models
  ]);

  # This environment ships binaries that already exist in the main development
  # Python env (both pull `bin/httpx` in through jupyter/huggingface-hub), which
  # makes `buildEnv` bail out. Expose them under a prefix instead: it also makes
  # it explicit which interpreter has OpenVINO importable.
  openvinoTools = pkgs.runCommandLocal "intel-ai-python-env" { } ''
    mkdir -p $out/bin
    for binary in python python3 hf; do
      ln -s "${openvinoPython}/bin/$binary" "$out/bin/intel-ai-$binary"
    done
  '';

  intelAiInfo = pkgs.writeShellApplication {
    name = "intel-ai-info";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
      pkgs.clinfo
      pkgs.vulkan-tools
      openvinoPython
      llamaSyclTools
      llamaVulkanTools
    ];
    text = ''
      echo "== OpenVINO devices =="
      python - <<'PY'
      import openvino as ov

      core = ov.Core()
      for device in core.available_devices:
          print(f"  {device}: {core.get_property(device, 'FULL_DEVICE_NAME')}")
      PY

      echo
      echo "== llama.cpp (SYCL) =="
      llama-sycl cli --list-devices || true

      echo
      echo "== llama.cpp (Vulkan) =="
      llama-vk cli --list-devices || true

      echo
      echo "== OpenCL =="
      clinfo -l || true

      echo
      echo "== Vulkan =="
      vulkaninfo --summary | sed -n '/^GPU0:/,/^GPU[1-9]:/{ /^GPU[1-9]:/d; p; }' || true
    '';
  };
in
{
  options.custom.intel-ai.enable = lib.mkEnableOption ''
    Intel GPU inference tooling (llama.cpp with SYCL and Vulkan backends, plus OpenVINO)
  '';

  config = lib.mkIf cfg.enable {
    home.packages = [
      llamaSyclTools
      llamaVulkanTools
      (mkBench "llama-bench-sycl" llamaSycl syclEnv)
      (mkBench "llama-bench-vk" llamaVulkan "")
      (mkServe "llama-serve-sycl" llamaSycl syclEnv)
      (mkServe "llama-serve-vk" llamaVulkan "")
      openvinoTools
      intelAiInfo
    ];

    # Applied to every login shell; the wrappers above export the same values
    # so they also work when launched from Hyprland.
    home.sessionVariables = {
      ZES_ENABLE_SYSMAN = "1";
      SYCL_CACHE_PERSISTENT = "1";
      SYCL_CACHE_DIR = "${config.xdg.cacheHome}/sycl";
      GGML_SYCL_USE_ASYNC_MEM_OP = "0";
    };
  };
}
