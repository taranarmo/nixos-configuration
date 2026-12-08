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

  # Pin systemd-boot's oneshot entry to the currently booted kernel across
  # hibernation so kernel updates between boot and hibernate still resume.
  systemd.services.hibernate-boot-pin =
    lib.mkIf (config.boot.loader.systemd-boot.enable && config.boot.loader.efi.canTouchEfiVariables)
      {
        description = "Pin systemd-boot oneshot entry to current kernel across hibernation";
        wantedBy = [
          "hibernate.target"
          "hybrid-sleep.target"
          "suspend-then-hibernate.target"
        ];
        before = [
          "systemd-hibernate.service"
          "systemd-hybrid-sleep.service"
          "systemd-suspend-then-hibernate.service"
        ];
        unitConfig = {
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.writeShellScript "hibernate-boot-pin-start" ''
            read_efivar_utf16() {
              local path="$1"
              [ -r "$path" ] || return 1
              ${pkgs.coreutils}/bin/tail -c +5 "$path" \
                | ${pkgs.glibc.bin}/bin/iconv -f UTF-16LE -t UTF-8 2>/dev/null \
                | ${pkgs.coreutils}/bin/tr -d '\0'
            }

            efivar_dir=/sys/firmware/efi/efivars
            selected_var="$efivar_dir/LoaderEntrySelected-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
            default_var="$efivar_dir/LoaderEntryDefault-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"

            entry=$(read_efivar_utf16 "$selected_var" || true)
            [ -n "$entry" ] || exit 0

            default_entry=$(read_efivar_utf16 "$default_var" || true)
            if [ -z "$default_entry" ] && [ -r /boot/loader/loader.conf ]; then
              default_entry=$(${pkgs.gawk}/bin/awk '$1 == "default" {print $2; exit}' /boot/loader/loader.conf 2>/dev/null || true)
            fi

            if [ -n "$default_entry" ] && [ "$entry" = "$default_entry" ]; then
              exit 0
            fi

            if [ ! -f "/boot/loader/entries/$entry" ]; then
              echo "hibernate-boot-pin: booted entry $entry no longer exists in /boot/loader/entries; skipping" >&2
              exit 0
            fi

            ${pkgs.systemd}/bin/bootctl set-oneshot "$entry"
            ${pkgs.coreutils}/bin/touch /run/hibernate-boot-pin.active
            echo "pinned systemd-boot oneshot entry to $entry (default was ''${default_entry:-unset})"
          ''}";
          ExecStop = "${pkgs.writeShellScript "hibernate-boot-pin-stop" ''
            state_file=/run/hibernate-boot-pin.active
            oneshot_var=/sys/firmware/efi/efivars/LoaderEntryOneShot-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f

            if [ -f "$state_file" ]; then
              ${pkgs.coreutils}/bin/rm -f "$state_file"
              if [ -e "$oneshot_var" ]; then
                ${pkgs.systemd}/bin/bootctl set-oneshot "" 2>/dev/null || true
                echo "cleared unused systemd-boot oneshot entry after wake"
              fi
            fi
          ''}";
        };
      };

  hardware.enableAllFirmware = true;
}
