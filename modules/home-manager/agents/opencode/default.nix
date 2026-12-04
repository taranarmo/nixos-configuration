{
  llm-pkgs,
  lib,
  ...
}:

{
  programs.opencode = {
    enable = true;
    package = lib.mkDefault llm-pkgs.opencode;

    cli = {
      tabs = {
        mode = "off";
      };
    };
  };
}
