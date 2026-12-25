{
  config,
  pkgs,
  pkgs-small,
  llm-pkgs,
  lib,
  ...
}:

{
  imports = [
    ./opencode
    ./sandbox.nix
  ];

  # home.packages = with llm-pkgs; [
  #   autolith
  # ];

  programs.antigravity-cli = {
    enable = true;
    package = llm-pkgs.antigravity-cli;
  };

  programs.claude-code = {
    enable = true;
    package = llm-pkgs.claude-code;
  };
}
