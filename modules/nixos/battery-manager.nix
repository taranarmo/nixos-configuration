{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.custom.battery-manager;

  isOnAcFn = ''
    is_on_ac() {
      local saw_ac_supply=0
      local ps type online bat status
      for ps in /sys/class/power_supply/*; do
        [ -d "$ps" ] || continue
        type=$(${pkgs.coreutils}/bin/cat "$ps/type" 2>/dev/null || true)
        if [ "$type" = "Mains" ] || [ "$type" = "USB" ]; then
          if [ -r "$ps/online" ]; then
            saw_ac_supply=1
            online=$(${pkgs.coreutils}/bin/cat "$ps/online" 2>/dev/null || echo 0)
            if [ "$online" = "1" ]; then
              return 0
            fi
          fi
        fi
      done
      if [ "$saw_ac_supply" = 1 ]; then
        return 1
      fi
      # Fallback only when no Mains/USB supply exposes an online attribute
      for bat in /sys/class/power_supply/BAT*; do
        [ -d "$bat" ] || continue
        status=$(${pkgs.coreutils}/bin/cat "$bat/status" 2>/dev/null || echo Unknown)
        if [ "$status" = "Charging" ] || [ "$status" = "Full" ]; then
          return 0
        fi
      done
      return 1
    }
  '';

  findBatFn = ''
    find_bat() {
      local b
      for b in /sys/class/power_supply/BAT*; do
        [ -d "$b" ] || continue
        printf '%s\n' "$b"
        return 0
      done
      return 1
    }
  '';

  # Helper script that writes to sysfs. Runs as root.
  writeScript = pkgs.writeShellScriptBin "battery-charge-control-write" ''
    set -euo pipefail

    ${isOnAcFn}

    detect_interface() {
      if [ -f "/sys/class/power_supply/BAT0/charge_control_limit_max" ]; then
        echo "sysfs_limit"
      elif [ -f "/sys/class/power_supply/macsmc-battery/charge_control_limit_max" ]; then
        echo "apple_limit"
      elif [ -f "/sys/class/power_supply/BAT0/charge_control_end_threshold" ]; then
        echo "thinkpad_limit"
      elif [ -f "/sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode" ]; then
        echo "ideapad_acpi"
      elif [ -f "/sys/bus/platform/drivers/ideapad_laptop/VPC2004:00/conservation_mode" ]; then
        echo "ideapad"
      elif [ -f "/sys/devices/platform/ideapad/conservation_mode" ]; then
        echo "ideapad_alt"
      elif [ -f "/sys/devices/platform/lg-laptop/battery_care_limit" ]; then
        echo "lg"
      elif [ -f "/sys/devices/platform/samsung/battery_life_extender" ]; then
        echo "samsung"
      elif [ -f "/sys/class/power_supply/BAT0/charge_behaviour" ]; then
        echo "hp_behaviour"
      else
        echo "none"
      fi
    }

    interface=$(detect_interface)

    if [ "$interface" = "none" ]; then
      echo "Hardware battery threshold control not supported on this machine." >&2
      exit 1
    fi

    if [ "$#" -ne 1 ]; then
      echo "Usage: $0 <80|100>" >&2
      exit 1
    fi

    val="$1"
    if [ "$val" != "80" ] && [ "$val" != "100" ]; then
      echo "Invalid limit: $val. Must be 80 or 100." >&2
      exit 1
    fi

    case "$interface" in
      sysfs_limit)
        echo "$val" > /sys/class/power_supply/BAT0/charge_control_limit_max
        ;;
      apple_limit)
        echo "$val" > /sys/class/power_supply/macsmc-battery/charge_control_limit_max
        ;;
      thinkpad_limit)
        echo "$val" > /sys/class/power_supply/BAT0/charge_control_end_threshold
        ;;
      ideapad_acpi)
        if [ "$val" = "80" ]; then
          echo 1 > /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode
        else
          echo 0 > /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode
        fi
        ;;
      ideapad)
        if [ "$val" = "80" ]; then
          echo 1 > /sys/bus/platform/drivers/ideapad_laptop/VPC2004:00/conservation_mode
        else
          echo 0 > /sys/bus/platform/drivers/ideapad_laptop/VPC2004:00/conservation_mode
        fi
        ;;
      ideapad_alt)
        if [ "$val" = "80" ]; then
          echo 1 > /sys/devices/platform/ideapad/conservation_mode
        else
          echo 0 > /sys/devices/platform/ideapad/conservation_mode
        fi
        ;;
      lg)
        if [ "$val" = "80" ]; then
          echo 1 > /sys/devices/platform/lg-laptop/battery_care_limit
        else
          echo 0 > /sys/devices/platform/lg-laptop/battery_care_limit
        fi
        ;;
      samsung)
        if [ "$val" = "80" ]; then
          echo 1 > /sys/devices/platform/samsung/battery_life_extender
        else
          echo 0 > /sys/devices/platform/samsung/battery_life_extender
        fi
        ;;
      hp_behaviour)
        # HP firmware exposes charge modes (auto / inhibit-charge /
        # force-discharge), not % thresholds. Record the requested limit and
        # let battery-charge-hold.service enforce it with hysteresis; apply
        # immediately too for instant feedback.
        mkdir -p /var/lib/battery-charge-hold
        if [ "$val" = "80" ]; then
          echo 80 > /var/lib/battery-charge-hold/limit
          chmod 644 /var/lib/battery-charge-hold/limit
          # Make sure the hold daemon is enforcing (it may have been stopped
          # during manual testing).
          systemctl start --no-block battery-charge-hold.service >/dev/null 2>&1 || true
          cap=$(cat /sys/class/power_supply/BAT0/capacity 2>/dev/null || echo 0)
          if is_on_ac && [ "$cap" -ge 80 ]; then
            echo inhibit-charge > /sys/class/power_supply/BAT0/charge_behaviour 2>/dev/null || true
          fi
        else
          echo 100 > /var/lib/battery-charge-hold/limit
          chmod 644 /var/lib/battery-charge-hold/limit
          echo auto > /sys/class/power_supply/BAT0/charge_behaviour 2>/dev/null || true
        fi
        ;;
    esac

    echo "Successfully set battery limit to $val%"
  '';

  # User-facing script. Interacts with the write helper and formats Waybar JSON.
  cliScript = pkgs.writeShellScriptBin "battery-charge-control" ''
    set -euo pipefail

    ${findBatFn}

    detect_interface() {
      if [ -f "/sys/class/power_supply/BAT0/charge_control_limit_max" ]; then
        echo "sysfs_limit"
      elif [ -f "/sys/class/power_supply/macsmc-battery/charge_control_limit_max" ]; then
        echo "apple_limit"
      elif [ -f "/sys/class/power_supply/BAT0/charge_control_end_threshold" ]; then
        echo "thinkpad_limit"
      elif [ -f "/sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode" ]; then
        echo "ideapad_acpi"
      elif [ -f "/sys/bus/platform/drivers/ideapad_laptop/VPC2004:00/conservation_mode" ]; then
        echo "ideapad"
      elif [ -f "/sys/devices/platform/ideapad/conservation_mode" ]; then
        echo "ideapad_alt"
      elif [ -f "/sys/devices/platform/lg-laptop/battery_care_limit" ]; then
        echo "lg"
      elif [ -f "/sys/devices/platform/samsung/battery_life_extender" ]; then
        echo "samsung"
      elif [ -f "/sys/class/power_supply/BAT0/charge_behaviour" ]; then
        echo "hp_behaviour"
      else
        echo "none"
      fi
    }

    get_limit() {
      interface=$(detect_interface)
      case "$interface" in
        sysfs_limit)
          cat /sys/class/power_supply/BAT0/charge_control_limit_max
          ;;
        apple_limit)
          cat /sys/class/power_supply/macsmc-battery/charge_control_limit_max
          ;;
        thinkpad_limit)
          cat /sys/class/power_supply/BAT0/charge_control_end_threshold
          ;;
        ideapad_acpi)
          val=$(cat /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode)
          [ "$val" = "1" ] && echo "80" || echo "100"
          ;;
        ideapad)
          val=$(cat /sys/bus/platform/drivers/ideapad_laptop/VPC2004:00/conservation_mode)
          [ "$val" = "1" ] && echo "80" || echo "100"
          ;;
        ideapad_alt)
          val=$(cat /sys/devices/platform/ideapad/conservation_mode)
          [ "$val" = "1" ] && echo "80" || echo "100"
          ;;
        lg)
          val=$(cat /sys/devices/platform/lg-laptop/battery_care_limit)
          [ "$val" = "1" ] && echo "80" || echo "100"
          ;;
        samsung)
          val=$(cat /sys/devices/platform/samsung/battery_life_extender)
          [ "$val" = "1" ] && echo "80" || echo "100"
          ;;
        hp_behaviour)
          # The persisted limit is the truth; the firmware mode legitimately
          # flips to auto inside the hysteresis band or while unplugged,
          # which used to display as a reset limit (even charging "100").
          f=/var/lib/battery-charge-hold/limit
          if [ -r "$f" ]; then
            v=$(cat "$f" 2>/dev/null || echo 100)
            [ "$v" = "80" ] && echo "80" || echo "100"
          else
            cur=$(grep -o '\[[a-z-]*\]' /sys/class/power_supply/BAT0/charge_behaviour | tr -d '[]')
            [ "$cur" = "inhibit-charge" ] && echo "80" || echo "100"
          fi
          ;;
        none)
          echo "none"
          ;;
      esac
    }

    cmd="''${1:-status}"

    case "$cmd" in
      get)
        get_limit
        ;;
      set)
        if [ "$#" -ne 2 ]; then
          echo "Usage: $0 set <80|100>" >&2
          exit 1
        fi
        sudo /run/current-system/sw/bin/battery-charge-control-write "$2"
        ;;
      toggle)
        curr=$(get_limit)
        if [ "$curr" = "none" ]; then
          # For unsupported hardware, toggle our soft limit file
          limit_file="$HOME/.config/battery-soft-limit"
          if [ -f "$limit_file" ]; then
            rm -f "$limit_file"
            ${pkgs.libnotify}/bin/notify-send -t 3000 "Battery Manager" "Soft charge limit disabled. Charging to 100%."
          else
            echo "80" > "$limit_file"
            ${pkgs.libnotify}/bin/notify-send -t 3000 "Battery Manager" "Soft charge limit enabled at 80%."
          fi
        else
          if [ "$curr" = "100" ]; then
            sudo /run/current-system/sw/bin/battery-charge-control-write "80"
            ${pkgs.libnotify}/bin/notify-send -t 3000 "Battery Manager" "Hardware charge limit set to 80%."
          else
            sudo /run/current-system/sw/bin/battery-charge-control-write "100"
            ${pkgs.libnotify}/bin/notify-send -t 3000 "Battery Manager" "Hardware charge limit set to 100% (Full)."
          fi
        fi
        pkill -RTMIN+8 waybar || true
        ;;
      status)
        bat=$(find_bat) || exit 0
        cap=$(cat "$bat/capacity" 2>/dev/null || echo "0")
        status=$(cat "$bat/status" 2>/dev/null || echo "Unknown")
        
        limit=$(get_limit)
        is_soft=false
        if [ "$limit" = "none" ]; then
          if [ -f "$HOME/.config/battery-soft-limit" ]; then
            limit="80"
            is_soft=true
          fi
        fi

        # Choose battery icon
        icons=(󰂎 󰁺 󰁻 󰁼 󰁽 󰁾 󰁿 󰂀 󰂁 󰂂 󰁹)
        idx=$(( (cap + 5) / 10 ))
        [ "$idx" -gt 10 ] && idx=10
        icon="''${icons[$idx]}"

        # Charging symbols
        charge_icon=""
        if [ "$status" = "Charging" ]; then
          charge_icon="⚡"
        elif [ "$status" = "Full" ]; then
          charge_icon="🔌"
        fi

        # Format display text and class
        if [ "$limit" = "80" ]; then
          if [ "$is_soft" = "true" ]; then
            text="$cap% $icon$charge_icon (soft 80% cap)"
            tooltip="Battery: $cap%\nStatus: $status\nSoft Limit: 80%\nClick to toggle (charge to 100%)"
            class="soft-capped"
          else
            text="$cap% $icon$charge_icon (80% cap)"
            tooltip="Battery: $cap%\nStatus: $status\nHardware Limit: 80%\nClick to toggle (charge to 100%)"
            class="capped"
          fi
        else
          text="$cap% $icon$charge_icon"
          tooltip="Battery: $cap%\nStatus: $status\nLimit: None (100%)\nClick to toggle (limit to 80%)"
          class="normal"
        fi

        if [ "$cap" -le 10 ]; then
          class="critical"
        elif [ "$cap" -le 25 ]; then
          class="warning"
        fi
        [ "$status" = "Charging" ] && [ "$class" = "normal" ] && class="charging"

        # Escape quotes in tooltip
        tooltip=$(echo "$tooltip" | sed 's/"/\\"/g')
        printf '{"text":"%s","class":"%s","percentage":%s,"tooltip":"%s"}\n' "$text" "$class" "$cap" "$tooltip"
        ;;
      *)
        echo "Usage: $0 {get|set <80|100>|toggle|status}" >&2
        exit 1
        ;;
    esac
  '';
in
{
  options.custom.battery-manager = {
    enable = mkEnableOption "custom battery charge manager";
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [
      cliScript
      writeScript
    ];

    # Add passwordless sudo rule for the write helper script
    security.sudo.extraRules = [
      {
        users = [ "taranarmo" ];
        commands = [
          {
            command = "/run/current-system/sw/bin/battery-charge-control-write";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    # Re-arm or release battery charge hold immediately when an AC or USB-PD charger is plugged in, unplugged, or renegotiates.
    # Note: We write directly to sysfs rather than restarting the daemon service, preventing
    # rapid-fire udev bursts across multiple power supplies from tripping systemd's StartLimitBurst.
    services.udev.extraRules =
      let
        udevPowerSupplyScript = pkgs.writeShellScript "udev-battery-charge-hold" ''
          ${isOnAcFn}
          [ -e /run/battery-charge-hold.sleeping ] && exit 0
          cb=/sys/class/power_supply/BAT0/charge_behaviour
          [ -w "$cb" ] || exit 0
          if [ "$(${pkgs.coreutils}/bin/cat /var/lib/battery-charge-hold/limit 2>/dev/null)" = "80" ]; then
            if is_on_ac; then
              cap=$(${pkgs.coreutils}/bin/cat /sys/class/power_supply/BAT0/capacity 2>/dev/null || echo 0)
              if [ "$cap" -ge 80 ]; then
                echo inhibit-charge > "$cb" 2>/dev/null || true
              fi
            else
              cur=$(${pkgs.gnugrep}/bin/grep -o '\[[a-z-]*\]' "$cb" 2>/dev/null | ${pkgs.coreutils}/bin/tr -d '[]')
              if [ "$cur" != "auto" ]; then
                echo auto > "$cb" 2>/dev/null || true
              fi
            fi
          fi
        '';
      in
      ''
        SUBSYSTEM=="power_supply", ATTR{online}=="?*", RUN+="${udevPowerSupplyScript}"
      '';

    # Software limit notifier service (systemd user daemon)
    systemd.user.services.battery-soft-limit = {
      description = "Software battery charge limit notification daemon";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.writeShellScript "battery-soft-limit-daemon" ''
          set -eu
          notified=false

          ${findBatFn}

          # Hardware charge control (e.g. hp-wmi charge_behaviour or IdeaPad
          # conservation_mode) supersedes the soft-limit notifier.
          if [ -f /sys/class/power_supply/BAT0/charge_behaviour ] \
            || [ -f /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode ]; then
            exit 0
          fi

          while true; do
            bat=$(find_bat || true)
            if [ -f "$HOME/.config/battery-soft-limit" ] && [ -n "$bat" ]; then
              limit=$(cat "$HOME/.config/battery-soft-limit" 2>/dev/null || echo "80")
              limit=$(echo "$limit" | tr -cd '0-9')
              if [ -z "$limit" ]; then limit=80; fi
              
              cap=$(cat "$bat/capacity" 2>/dev/null || echo "0")
              status=$(cat "$bat/status" 2>/dev/null || echo "Unknown")
              
              if [ "$status" = "Charging" ] && [ "$cap" -ge "$limit" ]; then
                if [ "$notified" = "false" ]; then
                  ${pkgs.libnotify}/bin/notify-send \
                    -u critical \
                    -a "Battery Manager" \
                    "🔋 Battery at $cap%" \
                    "Reached soft charge threshold ($limit%). Please unplug charger to protect battery health."
                  notified=true
                fi
              elif [ "$status" != "Charging" ] || [ "$cap" -lt "$((limit - 2))" ]; then
                notified=false
              fi
            else
              notified=false
            fi
            sleep 15
          done
        ''}";
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };

    # Hardware charge-hold daemon for mode-based interfaces (HP
    # charge_behaviour): inhibits charging at 80% and resumes at 75% while
    # plugged in. Exits immediately on hardware with direct thresholds, where
    # the write helper alone is sufficient.
    systemd.services.battery-charge-hold = {
      description = "Battery charge hold daemon (mode-based charge_behaviour)";
      wantedBy = [ "multi-user.target" ];
      unitConfig = {
        # Never fail permanently from rate-limiting on rapid resume/udev triggers
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        Type = "simple";
        StateDirectory = "battery-charge-hold";
        StateDirectoryMode = "755";
        ExecStart = "${pkgs.writeShellScript "battery-charge-hold-daemon" ''
          # IdeaPad conservation_mode is enforced by EC firmware directly; no
          # software hold loop is needed.
          if [ -f /sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode ]; then
            exit 0
          fi

          bat=/sys/class/power_supply/BAT0
          cb="$bat/charge_behaviour"
          # The battery may register after multi-user (hp-wmi seeds the
          # power_supply extension after a firmware read), so wait briefly
          # instead of exiting 0 and leaving the limit unenforced until the
          # next boot.
          i=0
          while [ ! -f "$cb" ] && [ "$i" -lt 24 ]; do
            sleep 5
            i=$((i + 1))
          done
          [ -f "$cb" ] || exit 0

          ${isOnAcFn}

          limit_file=/var/lib/battery-charge-hold/limit
          # While the limit is disabled the daemon never touches
          # charge_behaviour (except the one-shot auto restore below), so
          # manual writes are not fought.
          first=1
          last_limit=""
          last_status=""
          last_ac=""
          exec 9>/run/battery-charge-hold.lock
          while :; do
            ${pkgs.util-linux}/bin/flock 9
            if [ -e /run/battery-charge-hold.sleeping ]; then
              ${pkgs.util-linux}/bin/flock -u 9
              sleep 5
              continue
            fi

            status=""
            limit=$(cat "$limit_file" 2>/dev/null || echo 100)
            if [ "$limit" = "80" ]; then
              cap=$(cat "$bat/capacity" 2>/dev/null || echo 0)
              status=$(cat "$bat/status" 2>/dev/null || echo Unknown)
              cur=$(grep -o '\[[a-z-]*\]' "$cb" 2>/dev/null | tr -d '[]')
              if [ -z "$cur" ]; then
                cur=auto
              fi
              if is_on_ac; then
                ac=1
              else
                ac=0
              fi

              # Only inhibit while on AC; on battery keep auto so HP firmware
              # reports Discharging instead of Not charging.
              target=""
              if [ "$ac" = 1 ]; then
                if [ "$cap" -ge 80 ]; then
                  target=inhibit-charge
                elif [ "$cap" -le 75 ]; then
                  target=auto
                elif [ "$status" = "Charging" ] && [ "$cur" = "inhibit-charge" ]; then
                  # The EC autonomously reset to active charging on charger plug; sync sysfs so it reflects auto charging up to 80%
                  target=auto
                fi
              else
                target=auto
              fi

              if [ -n "$target" ]; then
                # On the first iteration after every (re)start (boot,
                # nixos-rebuild switch, resume hook, udev charger event),
                # or if the mode changed, or if AC/charge status transitioned,
                # or if target is inhibit-charge but hardware is actively Charging
                # (stale sysfs cache bypassed by firmware/EC on charger swap),
                # write unconditionally.
                if [ "$first" = 1 ] || [ "$cur" != "$target" ] || [ "$status" != "$last_status" ] || [ "$ac" != "$last_ac" ] || { [ "$target" = "inhibit-charge" ] && [ "$status" = "Charging" ]; }; then
                  if err=$(echo "$target" > "$cb" 2>&1); then
                    echo "set charge_behaviour=$target (cap=$cap%, ac=$ac, status=$status, prev=$cur)"
                    cur=$target
                  else
                    echo "failed to set charge_behaviour=$target (cap=$cap%, ac=$ac, status=$status): $err" >&2
                  fi
                fi
              fi
              last_status=$status
              last_ac=$ac
            elif [ "$first" = 1 ] || [ "$last_limit" = "80" ]; then
              if err=$(echo auto > "$cb" 2>&1); then
                echo "set charge_behaviour=auto (limit=$limit)"
              else
                echo "failed to set charge_behaviour=auto (limit=$limit): $err" >&2
              fi
            fi
            first=0
            last_limit=$limit
            ${pkgs.util-linux}/bin/flock -u 9

            # Poll faster (5s) when actively charging near/above the limit to catch transitions quickly
            if [ "$limit" = "80" ] && [ "$status" = "Charging" ]; then
              sleep 5
            else
              sleep 30
            fi
          done
        ''}";
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };

    # Coordinate sleep/wake with battery-charge-hold.service using a shared
    # lockfile and sleep flag so the daemon cannot race and write "auto" right
    # before freeze. Before sleep while on AC, inhibit charging; on battery skip
    # inhibit-charge (and ensure auto) because HP firmware reports BAT0/status as
    # "Not charging" while inhibited, which masks discharging and confuses AC
    # detection. On wake (or aborted sleep), StopWhenUnneeded triggers ExecStop
    # to clear the flag, restore auto if unplugged while asleep, log post-sleep
    # battery state, and restart battery-charge-hold.service so it
    # unconditionally re-asserts the mode against any stale kernel cache.
    systemd.services.battery-charge-hold-sleep = {
      description = "Inhibit battery charging across system sleep";
      wantedBy = [ "sleep.target" ];
      before = [ "sleep.target" ];
      unitConfig = {
        StopWhenUnneeded = true;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.writeShellScript "battery-charge-hold-sleep-start" ''
          ${isOnAcFn}
          bat=/sys/class/power_supply/BAT0
          cb="$bat/charge_behaviour"
          [ -f "$cb" ] || exit 0

          touch /run/battery-charge-hold.sleeping
          exec 9>/run/battery-charge-hold.lock
          ${pkgs.util-linux}/bin/flock 9

          limit=$(cat /var/lib/battery-charge-hold/limit 2>/dev/null || echo 100)
          cap=$(cat "$bat/capacity" 2>/dev/null || echo 0)
          energy=$(cat "$bat/energy_now" 2>/dev/null || echo unknown)
          status_before=$(cat "$bat/status" 2>/dev/null || echo Unknown)
          cur_before=$(grep -o '\[[a-z-]*\]' "$cb" 2>/dev/null | tr -d '[]')
          [ -n "$cur_before" ] || cur_before=unknown
          if is_on_ac; then
            ac=1
          else
            ac=0
          fi

          if [ "$limit" = "80" ]; then
            if [ "$ac" = 1 ]; then
              if ! err=$(echo inhibit-charge > "$cb" 2>&1); then
                echo "pre-sleep: failed to set charge_behaviour=inhibit-charge (cap=$cap%, ac=$ac, energy_now=$energy, status=$status_before): $err" >&2
                exit 0
              fi

              status_after="$status_before"
              if [ "$status_before" = "Charging" ]; then
                i=0
                while [ "$i" -lt 8 ]; do
                  sleep 0.25
                  status_after=$(cat "$bat/status" 2>/dev/null || echo Unknown)
                  [ "$status_after" != "Charging" ] && break
                  i=$((i + 1))
                done
              fi

              cur_after=$(grep -o '\[[a-z-]*\]' "$cb" 2>/dev/null | tr -d '[]')
              [ -n "$cur_after" ] || cur_after=unknown
              echo "pre-sleep: limit=$limit ac=$ac cap=$cap% energy_now=$energy status=$status_before->$status_after behaviour=$cur_before->$cur_after"
            else
              cur_after="$cur_before"
              if [ "$cur_before" != "auto" ]; then
                if err=$(echo auto > "$cb" 2>&1); then
                  cur_after=auto
                else
                  echo "pre-sleep: failed to set charge_behaviour=auto (cap=$cap%, ac=$ac, energy_now=$energy, status=$status_before): $err" >&2
                fi
              fi
              echo "pre-sleep: limit=$limit ac=$ac (on battery, skipping inhibit) cap=$cap% energy_now=$energy status=$status_before behaviour=$cur_before->$cur_after"
            fi
          else
            echo "pre-sleep: limit=$limit (unrestricted) ac=$ac cap=$cap% energy_now=$energy status=$status_before behaviour=$cur_before"
          fi
        ''}";
        ExecStop = "${pkgs.writeShellScript "battery-charge-hold-sleep-stop" ''
          ${isOnAcFn}
          rm -f /run/battery-charge-hold.sleeping
          bat=/sys/class/power_supply/BAT0
          cb="$bat/charge_behaviour"
          if [ -f "$cb" ]; then
            cap=$(cat "$bat/capacity" 2>/dev/null || echo 0)
            energy=$(cat "$bat/energy_now" 2>/dev/null || echo unknown)
            status=$(cat "$bat/status" 2>/dev/null || echo Unknown)
            cur=$(grep -o '\[[a-z-]*\]' "$cb" 2>/dev/null | tr -d '[]')
            [ -n "$cur" ] || cur=unknown
            if is_on_ac; then
              ac=1
            else
              ac=0
            fi
            if [ "$ac" = 0 ] && [ "$cur" = "inhibit-charge" ]; then
              if err=$(echo auto > "$cb" 2>&1); then
                cur=auto
                status=$(cat "$bat/status" 2>/dev/null || echo Unknown)
              else
                echo "post-sleep: failed to restore charge_behaviour=auto (cap=$cap%, ac=$ac): $err" >&2
              fi
            fi
            echo "post-sleep: ac=$ac cap=$cap% energy_now=$energy status=$status behaviour=$cur"
            ${pkgs.systemd}/bin/systemctl --no-block restart battery-charge-hold.service
          fi
        ''}";
      };
    };
  };
}
