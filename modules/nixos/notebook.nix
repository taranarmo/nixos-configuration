{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.custom.notebook;

  autoProfileScript = pkgs.writeShellScriptBin "auto-power-profile" ''
    set -euo pipefail

    detect_power() {
      # If any battery exists, check Mains/USB online state first; only fall back
      # to battery status when no Mains/USB supply exposes an online attribute
      # (HP firmware reports "Not charging" on battery when charge_behaviour is
      # inhibited).
      if ls /sys/class/power_supply/BAT* >/dev/null 2>&1; then
        local saw_ac_supply=0
        for ps in /sys/class/power_supply/*; do
          [ -d "$ps" ] || continue
          type=$(cat "$ps/type" 2>/dev/null || true)
          if [ "$type" = "Mains" ] || [ "$type" = "USB" ]; then
            if [ -r "$ps/online" ]; then
              saw_ac_supply=1
              online=$(cat "$ps/online" 2>/dev/null || echo 0)
              if [ "$online" = "1" ]; then
                echo "ac"
                return
              fi
            fi
          fi
        done

        if [ "$saw_ac_supply" = "1" ]; then
          echo "battery"
          return
        fi

        # Fallback check on battery status
        for bat in /sys/class/power_supply/BAT*; do
          [ -d "$bat" ] || continue
          status=$(cat "$bat/status" 2>/dev/null || echo "Unknown")
          if [ "$status" = "Charging" ] || [ "$status" = "Full" ]; then
            echo "ac"
            return
          fi
        done
        echo "battery"
      else
        # No battery present, treat as AC
        echo "ac"
      fi
    }

    apply_profile() {
      local profile="$1"
      local epp="$2"
      local ppd_profile="$profile"

      case "$profile" in
        cool) ppd_profile="balanced" ;;
        quiet) ppd_profile="power-saver" ;;
      esac

      # 1. Update TuneD / PowerProfiles daemon via D-Bus if available
      if [ -S /run/dbus/system_bus_socket ]; then
        ${pkgs.systemd}/bin/busctl set-property net.hadess.PowerProfiles /net/hadess/PowerProfiles net.hadess.PowerProfiles ActiveProfile s "$ppd_profile" >/dev/null 2>&1 || true
      fi

      # 2. Write directly to sysfs platform_profile if writable (e.g. called from udev/root)
      if [ -w /sys/firmware/acpi/platform_profile ]; then
        choices=$(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null || true)
        if echo "$choices" | grep -qw "$profile"; then
          echo "$profile" > /sys/firmware/acpi/platform_profile 2>/dev/null || true
        fi
      fi

      # 3. Write CPU energy performance preference if writable
      if [ -n "$epp" ]; then
        for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
          if [ -w "$f" ]; then
            echo "$epp" > "$f" 2>/dev/null || true
          fi
        done
      fi
    }

    cmd="''${1:-apply}"

    case "$cmd" in
      apply)
        power=$(detect_power)
        if [ "$power" = "ac" ]; then
          apply_profile "${cfg.autoPowerProfile.acProfile}" "${cfg.autoPowerProfile.acEpp}"
          echo "Applied AC power profile: ${cfg.autoPowerProfile.acProfile} (EPP: ${cfg.autoPowerProfile.acEpp})"
        else
          apply_profile "${cfg.autoPowerProfile.batteryProfile}" "${cfg.autoPowerProfile.batteryEpp}"
          echo "Applied Battery power profile: ${cfg.autoPowerProfile.batteryProfile} (EPP: ${cfg.autoPowerProfile.batteryEpp})"
        fi
        ;;
      set)
        if [ "$#" -ne 2 ]; then
          echo "Usage: auto-power-profile set <profile>" >&2
          exit 1
        fi
        target="$2"
        epp=""
        if [ "$target" = "performance" ]; then
          epp="performance"
        elif [ "$target" = "power-saver" ] || [ "$target" = "quiet" ]; then
          epp="power"
        else
          epp="balance_performance"
        fi
        apply_profile "$target" "$epp"
        echo "Set power profile to $target (EPP: $epp)"
        ;;
      status)
        power=$(detect_power)
        echo "Power source: $([ "$power" = "ac" ] && echo "AC Power" || echo "Battery")"
        if [ -f /sys/firmware/acpi/platform_profile ]; then
          echo "Platform profile: $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo "unknown")"
          echo "Available profiles: $(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null || echo "none")"
        fi
        if [ -f /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference ]; then
          echo "CPU EPP: $(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo "unknown")"
        fi
        if [ -S /run/dbus/system_bus_socket ]; then
          ppd_active=$(${pkgs.systemd}/bin/busctl get-property net.hadess.PowerProfiles /net/hadess/PowerProfiles net.hadess.PowerProfiles ActiveProfile 2>/dev/null | awk '{print $2}' | tr -d '"' || echo "unknown")
          echo "PowerProfiles daemon: $ppd_active"
        fi
        ;;
      *)
        echo "Usage: auto-power-profile [apply|status|set <profile>]" >&2
        exit 1
        ;;
    esac
  '';

  acFanBoostScript = pkgs.writeShellScript "ac-fan-boost" ''
    set -euo pipefail
    shopt -s nullglob

    high_temp=${toString cfg.acFanBoost.highTempC}
    low_temp=${toString cfg.acFanBoost.lowTempC}
    poll_interval=${toString cfg.acFanBoost.pollIntervalSec}
    reassert_interval=${toString cfg.acFanBoost.reassertIntervalSec}
    needed_samples=${toString cfg.acFanBoost.consecutiveHighSamples}

    sleep_pid=""
    interruptible_sleep() {
      sleep "$1" &
      sleep_pid=$!
      wait "$sleep_pid" 2>/dev/null || true
      sleep_pid=""
    }

    find_hp_pwm() {
      local d name
      for d in /sys/class/hwmon/hwmon*; do
        [ -d "$d" ] || continue
        read -r name < "$d/name" 2>/dev/null || continue
        if [ "$name" = "hp" ] && [ -e "$d/pwm1_enable" ] && [ -w "$d/pwm1_enable" ]; then
          printf '%s\n' "$d/pwm1_enable"
          return 0
        fi
      done
      return 1
    }

    read_max_temp() {
      local z ztype d name f lbl raw raw_val temp_c
      max_temp_c=""
      max_sensor=""

      for z in /sys/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        read -r raw < "$z/temp" 2>/dev/null || continue
        [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
        if [[ "$raw" == -* ]]; then
          raw_val=$(( -10#''${raw#-} ))
        else
          raw_val=$(( 10#$raw ))
        fi
        if [ "$raw_val" -lt -40000 ] || [ "$raw_val" -gt 150000 ]; then
          continue
        fi
        temp_c=$(( raw_val / 1000 ))
        if [ -z "$max_temp_c" ] || [ "$temp_c" -gt "$max_temp_c" ]; then
          read -r ztype < "$z/type" 2>/dev/null || ztype="''${z##*/}"
          max_temp_c=$temp_c
          max_sensor="tz:$ztype"
        fi
      done

      for d in /sys/class/hwmon/hwmon*; do
        [ -d "$d" ] || continue
        read -r name < "$d/name" 2>/dev/null || name="''${d##*/}"
        for f in "$d"/temp*_input; do
          [ -r "$f" ] || continue
          read -r raw < "$f" 2>/dev/null || continue
          [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
          if [[ "$raw" == -* ]]; then
            raw_val=$(( -10#''${raw#-} ))
          else
            raw_val=$(( 10#$raw ))
          fi
          if [ "$raw_val" -lt -40000 ] || [ "$raw_val" -gt 150000 ]; then
            continue
          fi
          temp_c=$(( raw_val / 1000 ))
          if [ -z "$max_temp_c" ] || [ "$temp_c" -gt "$max_temp_c" ]; then
            if ! read -r lbl < "''${f%_input}_label" 2>/dev/null; then
              lbl="''${f##*/}"
            fi
            max_temp_c=$temp_c
            max_sensor="$name/$lbl"
          fi
        done
      done

      [ -n "$max_temp_c" ]
    }

    is_on_ac() {
      local bats=(/sys/class/power_supply/BAT*)
      if [ "''${#bats[@]}" -eq 0 ]; then
        return 0
      fi

      local ps ptype online saw_ac_supply=0
      for ps in /sys/class/power_supply/*; do
        [ -d "$ps" ] || continue
        read -r ptype < "$ps/type" 2>/dev/null || continue
        if [ "$ptype" = "Mains" ] || [ "$ptype" = "USB" ]; then
          if [ -r "$ps/online" ]; then
            saw_ac_supply=1
            read -r online < "$ps/online" 2>/dev/null || online=0
            if [ "$online" = "1" ]; then
              return 0
            fi
          fi
        fi
      done

      if [ "$saw_ac_supply" = "1" ]; then
        return 1
      fi

      local bat status
      for bat in "''${bats[@]}"; do
        [ -d "$bat" ] || continue
        read -r status < "$bat/status" 2>/dev/null || status="Unknown"
        if [ "$status" = "Charging" ] || [ "$status" = "Full" ]; then
          return 0
        fi
      done
      return 1
    }

    pwm_file=""
    attempt=0
    while [ "$attempt" -lt 30 ]; do
      if pwm_file=$(find_hp_pwm); then
        break
      fi
      attempt=$((attempt + 1))
      if [ "$attempt" -lt 30 ]; then
        interruptible_sleep 2
      fi
    done

    if [ -z "$pwm_file" ]; then
      echo "ac-fan-boost: no writable hp hwmon pwm1_enable found after waiting; exiting cleanly"
      exit 0
    fi

    write_max_fan() {
      [ -w "$pwm_file" ] && printf '0\n' > "$pwm_file" 2>/dev/null
    }

    restore_auto() {
      [ -w "$pwm_file" ] && printf '2\n' > "$pwm_file" 2>/dev/null
    }

    cleanup() {
      trap - EXIT INT TERM
      if [ -n "$sleep_pid" ]; then
        kill "$sleep_pid" 2>/dev/null || true
      fi
      restore_auto || true
    }

    trap cleanup EXIT
    trap 'cleanup; exit 0' INT TERM

    echo "ac-fan-boost: monitoring all thermal/hwmon sensors -> $pwm_file (high=''${high_temp}C x''${needed_samples}, low=''${low_temp}C, poll=''${poll_interval}s, reassert=''${reassert_interval}s)"

    boosted=0
    high_count=0
    since_reassert=0
    write_failed=0
    max_temp_c=""
    max_sensor=""

    while true; do
      if ! read_max_temp; then
        interruptible_sleep "$poll_interval"
        continue
      fi

      if is_on_ac; then
        if [ "$boosted" -eq 0 ]; then
          if [ "$max_temp_c" -ge "$high_temp" ]; then
            high_count=$((high_count + 1))
            if [ "$high_count" -ge "$needed_samples" ]; then
              if write_max_fan; then
                boosted=1
                since_reassert=0
                write_failed=0
                echo "engaged max fan at ''${max_temp_c}C (sensor ''${max_sensor}, threshold ''${high_temp}C)"
              else
                if [ "$write_failed" -eq 0 ]; then
                  echo "ac-fan-boost: failed to write 0 to $pwm_file at ''${max_temp_c}C (sensor ''${max_sensor})" >&2
                  write_failed=1
                fi
                interruptible_sleep 15
                continue
              fi
            fi
          else
            high_count=0
          fi
        else
          if [ "$max_temp_c" -le "$low_temp" ]; then
            if restore_auto; then
              boosted=0
              high_count=0
              since_reassert=0
              write_failed=0
              echo "restored auto fan at ''${max_temp_c}C (max sensor ''${max_sensor}, threshold ''${low_temp}C)"
            elif [ "$write_failed" -eq 0 ]; then
              echo "ac-fan-boost: failed to restore auto fan on $pwm_file at ''${max_temp_c}C" >&2
              write_failed=1
            fi
          else
            since_reassert=$((since_reassert + poll_interval))
            read -r cur_mode < "$pwm_file" 2>/dev/null || cur_mode=""
            if [ "$cur_mode" != "0" ] || [ "$since_reassert" -ge "$reassert_interval" ]; then
              if write_max_fan; then
                since_reassert=0
                write_failed=0
              elif [ "$write_failed" -eq 0 ]; then
                echo "ac-fan-boost: failed to re-assert 0 on $pwm_file at ''${max_temp_c}C (sensor ''${max_sensor})" >&2
                write_failed=1
              fi
            fi
          fi
        fi
      else
        high_count=0
        read -r cur_mode < "$pwm_file" 2>/dev/null || cur_mode=""
        if [ "$boosted" -eq 1 ] || [ "$cur_mode" = "0" ]; then
          if restore_auto; then
            boosted=0
            since_reassert=0
            write_failed=0
            echo "on battery (''${max_temp_c}C, max sensor ''${max_sensor}), restored auto fan"
          elif [ "$write_failed" -eq 0 ]; then
            echo "ac-fan-boost: failed to restore auto fan on battery" >&2
            write_failed=1
          fi
        fi
      fi

      interruptible_sleep "$poll_interval"
    done
  '';
in
{
  options.custom.notebook = {
    enable = mkEnableOption "notebook power-saving stack (TLP, thermald)";

    autoPowerProfile = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Automatically switch power and thermal profile on AC (performance) and battery (balanced)";
      };

      acProfile = mkOption {
        type = types.str;
        default = "performance";
        description = "ACPI/PPD power profile to use when connected to AC power";
      };

      batteryProfile = mkOption {
        type = types.str;
        default = "balanced";
        description = "ACPI/PPD power profile to use when running on battery";
      };

      acEpp = mkOption {
        type = types.str;
        default = "performance";
        description = "CPU Energy Performance Preference (EPP) when connected to AC power";
      };

      batteryEpp = mkOption {
        type = types.str;
        default = "balance_performance";
        description = "CPU Energy Performance Preference (EPP) when running on battery";
      };
    };

    acFanBoost = {
      enable = mkEnableOption "proactively engaging HP WMI max fan speed (pwm1_enable=0) on AC when any temperature sensor runs hot";

      highTempC = mkOption {
        type = types.int;
        default = 75;
        description = "Maximum temperature (°C) across all readable temperature sensors on AC at which to engage max fan speed.";
      };

      lowTempC = mkOption {
        type = types.int;
        default = 63;
        description = "Maximum temperature (°C) across all readable temperature sensors on AC at which to restore automatic EC fan control (hysteresis).";
      };

      pollIntervalSec = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "Temperature polling interval in seconds.";
      };

      reassertIntervalSec = mkOption {
        type = types.ints.positive;
        default = 30;
        description = "Interval in seconds to re-assert max fan speed while active, in case EC firmware auto-resets.";
      };

      consecutiveHighSamples = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Consecutive samples >= highTempC required before engaging max fan speed.";
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.acFanBoost.enable || cfg.acFanBoost.highTempC > cfg.acFanBoost.lowTempC;
        message = "custom.notebook.acFanBoost.highTempC must be greater than lowTempC";
      }
    ];
    services.tuned.enable = true;
    services.thermald.enable = true;

    environment.systemPackages = mkIf cfg.autoPowerProfile.enable [
      autoProfileScript
    ];

    # Udev rule: switch profile immediately on power supply online state change
    services.udev.extraRules = mkIf cfg.autoPowerProfile.enable ''
      SUBSYSTEM=="power_supply", ATTR{online}=="?*", RUN+="${autoProfileScript}/bin/auto-power-profile apply"
    '';

    # Systemd oneshot: apply profile on boot once daemons are up
    systemd.services.auto-power-profile = mkIf cfg.autoPowerProfile.enable {
      description = "Apply automatic power and thermal profile (AC vs Battery)";
      wantedBy = [ "multi-user.target" ];
      after = [
        "tuned.service"
        "tuned-ppd.service"
      ];
      wants = [ "tuned.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${autoProfileScript}/bin/auto-power-profile apply";
      };
    };

    # Re-assert profile on resume from suspend/hibernate
    systemd.services.auto-power-profile-resume = mkIf cfg.autoPowerProfile.enable {
      description = "Re-apply power profile after sleep";
      wantedBy = [
        "suspend.target"
        "hibernate.target"
        "hybrid-sleep.target"
        "suspend-then-hibernate.target"
      ];
      after = [
        "suspend.target"
        "hibernate.target"
        "hybrid-sleep.target"
        "suspend-then-hibernate.target"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${autoProfileScript}/bin/auto-power-profile apply";
      };
    };

    systemd.services.ac-fan-boost = mkIf cfg.acFanBoost.enable {
      description = "Engage HP WMI max fan speed earlier on AC power";
      wantedBy = [ "multi-user.target" ];
      after = [ "auto-power-profile.service" ];
      path = [ pkgs.coreutils ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${acFanBoostScript}";
        Restart = "on-failure";
        RestartSec = 10;
      };
    };

    systemd.services.ac-fan-boost-sleep = mkIf cfg.acFanBoost.enable {
      description = "Restore automatic fan control before sleep and restart ac-fan-boost on wake";
      wantedBy = [ "sleep.target" ];
      before = [ "sleep.target" ];
      unitConfig = {
        StopWhenUnneeded = true;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.writeShellScript "ac-fan-boost-sleep-start" ''
          set -euo pipefail
          shopt -s nullglob
          ${pkgs.systemd}/bin/systemctl stop ac-fan-boost.service || true
          for d in /sys/class/hwmon/hwmon*; do
            [ -d "$d" ] || continue
            read -r name < "$d/name" 2>/dev/null || continue
            if [ "$name" = "hp" ] && [ -w "$d/pwm1_enable" ]; then
              printf '2\n' > "$d/pwm1_enable" 2>/dev/null || true
            fi
          done
        ''}";
        ExecStop = "${pkgs.writeShellScript "ac-fan-boost-sleep-stop" ''
          ${pkgs.systemd}/bin/systemctl --no-block start ac-fan-boost.service
        ''}";
      };
    };
  };
}
