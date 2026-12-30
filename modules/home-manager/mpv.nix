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
      ytdl-format = "bestvideo[height<=?1440]+bestaudio/best";
    };
  };
}
