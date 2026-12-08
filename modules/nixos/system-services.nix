{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  boot.tmp.cleanOnBoot = true;
  systemd.tmpfiles.rules = [
    "d /tmp/screenshots 1777 -"
  ];

  # Enable CUPS to print documents.
  services.printing.enable = true;
  services.avahi = {
    enable = true; # runs the Avahi daemon
    nssmdns4 = true; # enables the mDNS NSS plug-in
    openFirewall = true; # opens the firewall for UDP port 5353
    settings.publish = {
      "disable-publishing" = false;
      "disable-user-service-publishing" = false;
      "publish-addresses" = true;
      "publish-domain" = true;
      "publish-hinfo" = true;
      "publish-workstation" = true;
    };
  };

  services.xserver = {
    enable = true;
    xkb.layout = "eu,ru";
    xkb.variant = ",";
    xkb.options = "grp:caps_switch,grp:lalt_lshift_toggle,lv3:ralt_switch,compose:lwin-altgr,compose:rctrl-altgr";
  };

  services.displayManager.sddm = {
    enable = true;
    package = pkgs.kdePackages.sddm;
  };

  services.ollama.enable = false;
  services.pcscd.enable = true;
  services.fwupd.enable = true;
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend-then-hibernate";
    HandleLidSwitchExternalPower = "suspend-then-hibernate";
    HandleLidSwitchDocked = "suspend-then-hibernate";
  };

  # Hibernate cleanly to swapfile at critical battery (2%) instead of
  # HybridSleep (which stays in s2idle) or PowerOff (which drops unsaved state).
  services.upower.criticalPowerAction = "Hibernate";

  systemd.sleep.settings.Sleep = {
    HibernateDelaySec = "36h";
    HibernateOnACPower = "no";
    SuspendState = "mem";
  };

  # Avoid systemd-sleep user.slice freeze deadlocks with FUSE mounts (e.g.
  # gvfsd-fuse, xdg-document-portal) that time out and abort suspend.
  systemd.services.systemd-suspend = {
    overrideStrategy = "asDropin";
    environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "0";
  };
  systemd.services.systemd-hibernate = {
    overrideStrategy = "asDropin";
    environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "0";
  };
  systemd.services.systemd-hybrid-sleep = {
    overrideStrategy = "asDropin";
    environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "0";
  };
  systemd.services.systemd-suspend-then-hibernate = {
    overrideStrategy = "asDropin";
    environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "0";
  };

  hardware.enableAllFirmware = true;
}
