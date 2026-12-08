{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Helper to run `systemctl --user` for an active user session from a root
  # system service without needing systemd-machined.
  systemctlUserFn = ''
    systemctl_user() {
      local uid="$1"
      shift
      local rdir="/run/user/$uid"
      [ -S "$rdir/bus" ] || return 1
      local gid
      gid=$(${pkgs.coreutils}/bin/id -g "$uid" 2>/dev/null || true)
      [ -n "$gid" ] || return 1
      ${pkgs.util-linux}/bin/setpriv --reuid="$uid" --regid="$gid" --clear-groups \
        ${pkgs.coreutils}/bin/env \
        XDG_RUNTIME_DIR="$rdir" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=$rdir/bus" \
        ${pkgs.systemd}/bin/systemctl --user "$@"
    }
  '';
in
{
  environment.systemPackages = [ pkgs.rclone ];

  # Mount managed remotes outside $HOME so shell/editor scans do not traverse
  # cloud storage unintentionally.
  systemd.tmpfiles.rules = [
    "d /mnt/rclone 0755 taranarmo users -"
  ];

  # Declarative per-remote user FUSE mount template:
  #   systemctl --user start rclone-mount@<remote>
  systemd.user.services."rclone-mount@" = {
    description = "Rclone FUSE mount for %i";
    # Include /run/wrappers so rclone finds the setuid fusermount3 wrapper.
    path = [
      "/run/wrappers"
      pkgs.rclone
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "notify";
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /mnt/rclone/%i";
      ExecStart = "${pkgs.rclone}/bin/rclone mount %i: /mnt/rclone/%i --vfs-cache-mode full --vfs-cache-max-age 24h --dir-cache-time 30m --timeout 15s --contimeout 10s --low-level-retries 1 --retries 1";
      ExecStop = "-/run/wrappers/bin/fusermount3 -uz /mnt/rclone/%i";
      TimeoutStopSec = "5s";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  # Ensure no rclone FUSE mount or process holds D-state requests across sleep,
  # which would otherwise block the kernel task freezer and drain the battery.
  systemd.services.rclone-sleep-guard = {
    description = "Stop and unmount rclone FUSE mounts before system sleep";
    wantedBy = [ "sleep.target" ];
    before = [ "sleep.target" ];
    unitConfig = {
      StopWhenUnneeded = true;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.writeShellScript "rclone-sleep-guard-start" ''
        ${systemctlUserFn}

        state_file=/run/rclone-sleep-guard.units
        ${pkgs.coreutils}/bin/rm -f "$state_file"

        # 1. Cleanly stop any managed rclone-mount@*.service user units and
        # record them so they can be restarted on wake.
        for rdir in /run/user/[0-9]*; do
          [ -S "$rdir/bus" ] || continue
          uid="''${rdir#/run/user/}"
          units=$(systemctl_user "$uid" list-units --state=active,activating --plain --no-legend 'rclone-mount@*.service' 2>/dev/null \
            | ${pkgs.gawk}/bin/awk '{print $1}' || true)
          for unit in $units; do
            [ -n "$unit" ] || continue
            echo "$uid $unit" >> "$state_file"
            systemctl_user "$uid" stop "$unit" 2>/dev/null || true
            echo "stopped user unit $unit (uid=$uid)"
          done
        done

        # 2. Catch any remaining ad-hoc fuse.rclone mounts before freeze.
        list_rclone_mounts() {
          ${pkgs.gawk}/bin/awk '
            {
              sep = 0
              for (i = 1; i <= NF; i++) {
                if ($i == "-") { sep = i; break }
              }
              if (sep > 0 && $(sep + 1) == "fuse.rclone") {
                split($3, dev, ":")
                print dev[2], $5
              }
            }
          ' /proc/self/mountinfo
        }

        find_rclone_fuse_pids() {
          local p cmdline comm base fd target
          for p in /proc/[0-9]*; do
            [ -d "$p" ] || continue
            [ -r "$p/cmdline" ] || continue
            mapfile -d "" -t cmdline < "$p/cmdline" 2>/dev/null || continue
            comm="''${cmdline[0]:-}"
            base="''${comm##*/}"
            if [ "$base" = "rclone" ] || [ "$base" = ".rclone-wrapped" ]; then
              for fd in "$p"/fd/*; do
                [ -L "$fd" ] || continue
                target=$(${pkgs.coreutils}/bin/readlink "$fd" 2>/dev/null || true)
                if [ "$target" = "/dev/fuse" ]; then
                  echo "''${p#/proc/}"
                  break
                fi
              done
            fi
          done
        }

        mounts=$(list_rclone_mounts)
        if [ -n "$mounts" ]; then
          pids=$(find_rclone_fuse_pids)
          if [ -n "$pids" ]; then
            echo "sending SIGTERM to remaining rclone FUSE pids: $pids"
            kill -TERM $pids 2>/dev/null || true
          fi
          while read -r _conn_id raw_mp; do
            [ -n "$raw_mp" ] || continue
            mp=$(printf '%b' "$raw_mp")
            ${pkgs.util-linux}/bin/umount -l "$mp" 2>/dev/null || true
          done <<< "$mounts"

          i=0
          while [ "$i" -lt 12 ]; do
            mounts=$(list_rclone_mounts)
            pids=$(find_rclone_fuse_pids)
            if [ -z "$mounts" ] && [ -z "$pids" ]; then
              break
            fi
            ${pkgs.coreutils}/bin/sleep 0.25
            i=$((i + 1))
          done

          # Force-abort stuck FUSE connections so any D-state callers (e.g.
          # find) receive ENOTCONN immediately before the kernel freezer runs.
          mounts=$(list_rclone_mounts)
          if [ -n "$mounts" ]; then
            while read -r conn_id raw_mp; do
              [ -n "$conn_id" ] || continue
              if [ -w "/sys/fs/fuse/connections/$conn_id/abort" ]; then
                echo "aborting FUSE connection $conn_id ($raw_mp)"
                echo 1 > "/sys/fs/fuse/connections/$conn_id/abort" 2>/dev/null || true
              fi
            done <<< "$mounts"
          fi

          pids=$(find_rclone_fuse_pids)
          if [ -n "$pids" ]; then
            echo "sending SIGKILL to remaining rclone FUSE pids: $pids"
            kill -KILL $pids 2>/dev/null || true
          fi

          mounts=$(list_rclone_mounts)
          if [ -n "$mounts" ]; then
            while read -r _conn_id raw_mp; do
              [ -n "$raw_mp" ] || continue
              mp=$(printf '%b' "$raw_mp")
              ${pkgs.util-linux}/bin/umount -l "$mp" 2>/dev/null || true
            done <<< "$mounts"
          fi
        fi
      ''}";
      ExecStop = "${pkgs.writeShellScript "rclone-sleep-guard-stop" ''
        ${systemctlUserFn}

        state_file=/run/rclone-sleep-guard.units
        [ -f "$state_file" ] || exit 0
        while read -r uid unit; do
          [ -n "$uid" ] && [ -n "$unit" ] || continue
          systemctl_user "$uid" start --no-block "$unit" 2>/dev/null || true
          echo "restarted user unit $unit (uid=$uid)"
        done < "$state_file"
        ${pkgs.coreutils}/bin/rm -f "$state_file"
      ''}";
    };
  };
}
