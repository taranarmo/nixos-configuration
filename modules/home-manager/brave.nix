{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
{
  programs.brave = {
    enable = true;
  };
}
