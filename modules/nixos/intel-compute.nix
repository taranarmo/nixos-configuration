{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.custom.intel-compute;
in
{
  options.custom.intel-compute.enable = lib.mkEnableOption ''
    Intel GPU compute stack (OpenCL 3.0 ICD and Level Zero user-space driver)
  '';

  config = lib.mkIf cfg.enable {
    # The kernel side is already handled by the `xe` driver
    # (see hosts/hp-omnibook.nix); this is the user-space half that makes the
    # Arc iGPU reachable from anything that is not Vulkan/GL.
    hardware.graphics.extraPackages = with pkgs; [
      intel-compute-runtime # NEO: OpenCL 3.0 ICD + Level Zero driver
      level-zero # libze_loader.so.1, used by SYCL, PyTorch XPU and oneDNN
    ];

    environment.systemPackages = with pkgs; [
      clinfo # `clinfo -l` lists OpenCL devices
      clpeak # measures real global bandwidth and FP32/FP16 throughput
      intel-gpu-tools # `gputop`: per-process GPU engine busy % on `xe` (`intel_gpu_top` is i915-only)
      nvtop # live GPU TUI supporting Intel xe
      vulkan-tools # `vulkaninfo --summary` for the Vulkan backend
    ];
  };
}
