{ pkgs, ... }:

{
  programs.mpv = {
    enable = true;
    scripts = [
      pkgs.mpvScripts.mpris
    ];
    config = {
      hwdec = "auto-safe";
      vo = "gpu-next";
    };
  };
}
