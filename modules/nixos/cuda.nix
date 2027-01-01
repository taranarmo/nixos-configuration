{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Enable CUDA support for packages
  nixpkgs.config.cudaSupport = true;
}
