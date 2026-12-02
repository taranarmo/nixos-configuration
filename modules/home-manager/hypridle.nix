# Hypridle is a daemon that listens for user activity and runs commands when the user is idle.
{ pkgs, ... }:
let
  dpmsOn = "hyprctl dispatch 'hl.dsp.dpms({ action = \"on\" })'";
  dpmsOff = "hyprctl dispatch 'hl.dsp.dpms({ action = \"off\" })'";
in
{
  home.packages = with pkgs; [
    hyprlock
  ];
  services.hypridle = {
    enable = true;
    settings = {

      general = {
        ignore_dbus_inhibit = false;
        lock_cmd = "pidof hyprlock || ${pkgs.hyprlock}/bin/hyprlock";
        before_sleep_cmd = "loginctl lock-session";
        after_sleep_cmd = dpmsOn;
      };

      listener = [
        {
          timeout = 600;
          on-timeout = "loginctl lock-session";
        }

        {
          timeout = 630;
          on-timeout = dpmsOff;
          on-resume = dpmsOn;
        }

        {
          timeout = 660;
          on-timeout = "systemctl suspend-then-hibernate";
        }
      ];
    };
  };
}
