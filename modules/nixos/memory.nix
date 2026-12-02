{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.custom.memory;
in
{
  options.custom.memory = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable compressed in-RAM swap (zram), hibernation swapfile, and earlyoom.";
    };

    swapfileSizeMiB = lib.mkOption {
      type = lib.types.int;
      default = 16 * 1024;
      description = "Size of /var/lib/swapfile in MiB (should match or exceed host RAM for reliable hibernation).";
    };
  };

  config = lib.mkIf cfg.enable {
    # High-priority compressed in-RAM swap: absorbs day-to-day memory pressure
    # with zero SSD writes.
    zramSwap = {
      enable = true;
      algorithm = "zstd";
      memoryPercent = 50;
      priority = 100;
    };

    # Low-priority disk swapfile for hibernation / suspend-then-hibernate.
    # Priority 0 sits below zramSwap (100), and earlyoom triggers before
    # runaway memory pressure spills onto the SSD.
    swapDevices = [
      {
        device = "/var/lib/swapfile";
        size = cfg.swapfileSizeMiB;
        priority = 0;
      }
    ];

    # Tune VM reclaim for zram-first swapping (prefer compressing cold anonymous
    # pages in RAM over evicting executable page cache; disable swap readahead).
    boot.kernel.sysctl = {
      "vm.swappiness" = 100;
      "vm.page-cluster" = 0;
      "vm.watermark_boost_factor" = 0;
      "vm.watermark_scale_factor" = 125;
    };

    # Proactive userspace OOM killer to prevent desktop freezes and SSD swap
    # thrashing. With zram = 50% RAM and swapfile = 100% RAM, the disk swapfile
    # represents ~66.7% of SwapTotal; triggering at 68%/65% free swap kills the
    # single worst offender as zram fills up, before heavy writes hit the SSD.
    services.earlyoom = {
      enable = true;
      freeMemThreshold = 5;
      freeMemKillThreshold = 2;
      freeSwapThreshold = 68;
      freeSwapKillThreshold = 65;
      enableNotifications = true;
      extraArgs = [
        "--avoid"
        "^(Hyprland|uwsm|systemd|sddm|sshd|dbus-broker|waybar|hypridle|hyprlock)$"
        "--prefer"
        "^(cc1|cc1plus|ld|lld|rustc|nix|chromium|firefox|Web Content|Isolated Web Co)$"
      ];
    };
  };
}
