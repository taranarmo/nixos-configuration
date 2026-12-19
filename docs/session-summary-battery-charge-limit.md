# Session summary — battery charge limit on HP OmniBook 7 14-fr0xxx

Date: 2026-10-21/22
Machine: HP OmniBook 7 14-fr0xxx, DMI board `8E3B`, BIOS 94.19
Host: `hp-omnibook` (this repo), kernel `linuxPackages_latest` (7.2.10 → 7.3 mid-session)

## Goal

Cap battery charging at 80 % without wiping the existing system approach.
Research first showed upstream `hp-wmi` had **no** charge-limit support; work was
in flight (patches applied to Ilpo Järvinen's `platform-drivers-x86`
`review-ilpo-next` branch on 2026-10-15). So the feature was backported locally.

## Key finding: firmware exposes modes, not thresholds

HP BIOS exposes battery *modes* over WMI (command `0x2b`, GBCO/SBCO methods in
DSDT), not a percentage threshold:

- `0x00` auto (normal charging)
- `0x05` inhibit-charge (stop charging on AC)
- `0x02` force-discharge

"80 % limit" is therefore implemented as **userspace hysteresis** on top of the
standard kernel `power_supply` `charge_behaviour` property:

- battery ≥ 80 % on AC → write `inhibit-charge`
- battery ≤ 75 % on AC → write `auto`

## What was implemented

### 1. Kernel patches (`hosts/patches/`, wired via `boot.kernelPatches` in `hosts/hp-omnibook.nix`)

| File | Content |
|---|---|
| `hp-wmi-hwmon-keep-alive.patch` | Backport of upstream commit `574245e62cb0` (fixes hwmon keep-alive teardown; prerequisite of the feature backport) |
| `hp-wmi-charge-behaviour.patch` | Backport of upstream commit `929433336e0a` — charge_behaviour (auto/inhibit-charge/force-discharge) via power_supply extension; driver only registers it after a successful GBCO read, so boards without the interface are unaffected |
| `hp-wmi-charge-behaviour-omnibook-8e3b.patch` | Our quirk: adds OmniBook `8E3B` to the quirk table (16-line diff; the piece to submit upstream) |

- Regenerated once against the nixpkgs master bump (kernel 7.2.10 → 7.3): 7.3's
  include block gained `array_size.h`/`bits.h`, so only `bitfield.h` needs to be
  added. Verified clean sequential apply on pristine 7.3.
- All patches must be `git add`-ed: **untracked files are invisible to flakes**.

### 2. Userspace daemon (`modules/nixos/battery-manager.nix`, `custom.battery-manager.enable = true` in `hosts/hp-omnibook.nix`)

- `battery-charge-hold` systemd service running the hysteresis loop.
- State file `/var/lib/battery-charge-hold/limit` (default `100`).
- **Stand-down rule (added after a bug):** when limit is `100`, the daemon
  restores `auto` only **once** (at startup and on an 80→100 transition), then
  leaves `charge_behaviour` alone — previously it fought manual writes.
- Control CLI: `battery-charge-control` (get / set N / toggle); waybar toggle
  available.
- Module import lives in `configuration.nix` (the module was previously dead,
  uncommitted code).

## Troubleshooting history

0. **"Resets" after reboot/switch (Oct 22/23 investigation):** the stored limit
   file was never reset (sudo log shows only `set 80` runs); two real bugs
   found and fixed:
   - **Charge to 100% despite limit=80 (after suspend/resume):** the kernel
     driver caches `charge_behaviour` (GBCO read only at probe), so after the
     firmware silently reverts to `auto` on resume, the sysfs value reports a
     stale mode; the daemon's `cur != target` comparison saw no discrepancy
     and never re-wrote. Fixes: daemon now writes **unconditionally on its
     first iteration after any (re)start**; new
     `battery-charge-hold-resume.service` restarts the daemon after
     suspend/hibernate targets; daemon waits up to 120 s for BAT0 at boot
     instead of `exit 0`; `StateDirectory` added.
   - **Charge to 100% while asleep then plugged:** during sleep the daemon
     is not running, so firmware in `auto` charges once AC arrives. Fixed
     with `battery-charge-hold-sleep.service` (WantedBy/Before=sleep.target):
     writes `inhibit-charge` at sleep entry when the limit is 80 — harmless
     while on battery — so plugging in during sleep is a no-op. Remaining
     hole: plugged in while fully powered *off* (firmware charges; OS cannot
     intervene; a shutdown-time inhibit write could mitigate).
   - **Charge to 100% after charger swap / USB-PD reconnect (Oct 31 fix):**
     When swapping USB-C chargers or reconnecting AC while awake, the EC resets
     its charge state machine to active charging, but `hp-wmi` caches
     `charge_behaviour` in kernel RAM. The daemon saw `cur=inhibit-charge` and
     `target=inhibit-charge`, skipped writing, and let the battery charge to
     100%. Fixes: (1) Added udev rule on `SUBSYSTEM=="power_supply", ATTR{online}=="1"`
     to restart the service and force-write on any charger connect/negotiation;
     (2) Daemon loop now unconditionally forces write if `target == "inhibit-charge"`
     and `status == "Charging"` or if status transitioned; (3) Polls faster (10s)
     while actively charging.
   - **Waybar never showed the cap:** `custom/battery` in `waybar.nix` has its
     own script that ignored the limit state; it now appends ` (80)` and class
     `capped` (green) when the limit file holds 80. `battery-charge-control
     get` also now reads the persisted limit file instead of the live
     firmware mode (band/unplug transitions used to display as a reset).
1. **Daemon fighting manual tests** — daemon at limit 100 rewrote
   `charge_behaviour` during testing; fixed with the one-shot `auto` restore.
2. **`nixos-rebuild` SIGKILLs = OOM.** 30 GB RAM, **no swap**, 16 cores; the
   nixpkgs master bump triggered a world-rebuild (kernel + chromium + julia)
   running in parallel and got OOM-killed. Fixed by serializing:
   `nix build .#nixosConfigurations.hp-omnibook.config.system.build.toplevel
   --max-jobs 1 --cores 6`. Open suggestion: add swap/zram.
3. **Kernel 7.3 patch rebase** — include-block hunk failed after the nixpkgs
   update; regenerated all three patches against pristine 7.3 and verified.
4. **patch + snapshots footgun (hit twice):** `patch -d <tree>` always edits the
   file **in place**; copies/snapshots of the file are irrelevant to it. All
   differential patch generation must use in-place reset → apply → diff cycles.
5. **Silent patch-fuzz corruption (7.3 rebase):** the old charge-behaviour patch
   applied on 7.3 with fuzz/offset, leaving an orphan `{` at the end of the
   quirk table; the diff-based regeneration faithfully captured the broken text
   and "patches apply cleanly" checks passed while the kernel failed to compile
   (`hp-wmi.c:616: expected '}' before ';'`). Lesson: after regenerating,
   verify the *result* of the chain (brace/paren balance, compile), not just
   that the patches apply. Fixed by repairing the tail and regenerating all
   three diffs from clean in-place states.

## Verified working end-to-end (Oct 21, on 7.2.10)

`inhibit-charge` stopped charging on AC; `auto` restored it.

## Current state / next steps

- Kernel 7.3 build in progress (user driving
  `nixos-rebuild build --flake .`).
- After build: `sudo nixos-rebuild switch --flake .` + **reboot** (kernel
  version changed).
- Post-reboot verification:
  `cat /sys/class/power_supply/BAT0/charge_behaviour` must list
  `auto inhibit-charge force-discharge`, then re-enable the limit:
  `battery-charge-control set 80` (the state file defaults back to 100).
- Upstream submission pending (guide:
  `docs/submitting-hp-wmi-8e3b-upstream.md`); base the quirk patch on pdx86
  `review-ilpo-next` or mainline once the two commits land there. Any git
  identity / `Tested-by` used must come from the user.
- When upstream lands (≈ one release cycle): drop `hosts/patches/` +
  `boot.kernelPatches` from `hosts/hp-omnibook.nix`; keep the battery manager.

## Uncommitted changes in this repo

Staged: `hosts/patches/*`, `modules/nixos/battery-manager.nix`.
Modified: `hosts/hp-omnibook.nix`, `configuration.nix`, `flake.lock` (user's
nixpkgs bump), plus unrelated user WIP that must **not** be committed together:
`home/home.nix`, `modules/home-manager/agents/opencode/default.nix`,
`modules/nixos/users.nix`, catppuccin/noise-suppression bits.
