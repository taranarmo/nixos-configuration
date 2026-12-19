{ pkgs, ... }:

{
  programs.steam = {
    enable = true;
    gamescopeSession.enable = true;
    extest.enable = true;
    remotePlay.openFirewall = true; # Open ports in the firewall for Steam Remote Play
    dedicatedServer.openFirewall = true; # Open ports in the firewall for Source Dedicated Server
    extraPackages = with pkgs; [
      mangohud
    ];
    # GE-Proton from the pinned nixpkgs, listed in Steam's
    # "Force the use of a specific Steam Play compatibility tool" menu.
    # The module exports STEAM_EXTRA_COMPAT_TOOLS_PATHS itself, so builds
    # dropped into ~/.steam/root/compatibilitytools.d are not picked up.
    extraCompatPackages = [ pkgs.proton-ge-bin ];
  };
  programs.gamemode.enable = true;

  # Doom 2016 fix for distorted sound is PULSE_LATENCY_MSEC=50 %command%

  hardware.steam-hardware.enable = true;
}
