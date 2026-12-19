# Read-Only EC Firmware Inspection Plan — HP OmniBook 7 14-fr0xxx (`8E3B`)

Date: 2026-11-25  
Machine: `HP OmniBook 7 Laptop 14-fr0xxx`, DMI board `8E3B`, SKU `BN5P6EA#ABD`  
Firmware: AMI BIOS `F.13` (`15.13`, `08/24/2026`), EC `94.30` (previously BIOS `F.01` `04/02/2025`, EC `94.19`)  
Host config: `hp-omnibook` ([`hosts/hp-omnibook.nix`](../hosts/hp-omnibook.nix), [`modules/nixos/battery-manager.nix`](../modules/nixos/battery-manager.nix))

> **Security & safety boundary — STRICTLY READ-ONLY:**  
> This is a daily-driver work machine protected by **Intel Boot Guard** and **HP Sure Start** (`Sure_Start` exposed under `/sys/class/firmware-attributes/hp-bioscfg/attributes/`). **Never** modify, re-sign, or flash custom BIOS or EC images. All work in this plan is strictly read-only static analysis of stock HP firmware capsules to understand existing EC behavior and whether a safe Linux-side (`hp-wmi` / ACPI) call already exists.

---

## 1. Summary of Investigation Findings (2026-11-25)

1. **Dropped kernel patch (`d8cfeeb`) was unrelated:**  
   Commit `d8cfeeb` only dropped `hp-wmi-hwmon-keep-alive.patch` (already merged in Linux `7.3.6`). Both `hp-wmi-charge-behaviour.patch` and `hp-wmi-charge-behaviour-omnibook-8e3b.patch` remain active, and `charge_behaviour` (`SBCO 0x05`) works reliably while awake on both `7.3.5` and `7.3.6`.
2. **Pre-sleep userspace race fixed and ruled out:**  
   `battery-charge-hold-sleep.service` and `battery-charge-hold.service` now coordinate via `flock` (`/run/battery-charge-hold.lock`) and `/run/battery-charge-hold.sleeping`, with `RemainAfterExit = true` / `StopWhenUnneeded = true` and `pre-sleep` / `post-sleep` `energy_now` logging. Logs confirmed `pre-sleep` stops charging (`Charging -> Not charging`) before `s2idle` starts.
3. **EC `94.30` drops `SBCO 0x05` immediately on `s2idle` entry on AC:**  
   Controlled 90-second `s2idle` tests (via `sudo rtcwake -m no -s 90 && systemctl suspend`) proved charging resumed immediately during sleep on **both** USB-C ports (`port0` and `port1`), accompanied by `typec port{0,1}-partner: PM: parent port{0,1} should not be sleeping` in `dmesg` (~35 W charging rate, e.g., `+865 mWh` in 90 s).
4. **Ruled out alternatives:**
   - **S3 (`deep`) sleep:** `/sys/power/mem_sleep` lists `[s2idle] deep`, but `deep` fails to resume the display and requires a hard reboot.
   - **`SBCO 0x04` (`BDVO = 0x44 -> 0xC4`):** Tested via `acpi_call`; `GBCO` maps it back to `0x00` (`auto`) and charging continues (`power_now > 0`, `status=Charging`).
   - **`hp-bioscfg` Battery Health Manager:** Generic boilerplate exists in DSDT (`HPBM` / `EC0.EBHM`), but consumer BIOS `F.13` does not expose it under `/sys/class/firmware-attributes/hp-bioscfg/attributes/` (only `Sure_Start` is present).

---

## 2. ACPI & EC Register Map (from BIOS `F.13` DSDT)

Extracted from `/sys/firmware/acpi/tables/DSDT` (`F.13` / `8E3B`):

- **EC I/O interfaces:**
  - Standard ACPI EC: `0x62` (data) / `0x66` (`ECCM` / `CM66`)
  - ITE EC secondary interface: `0x68` (`ITED` / `DT68`) / `0x6C` (`ITEC` / `CM6C`)
- **ACPI `EC0.ERAM` offsets:**
  - `0x4C`: `STRM` (8-bit; returned by `GBCO` as `0x06` when `1`)
  - `0x51` bit 1: `EBHM` (1-bit; set by `\_SB.BAT0` `_BST` from `HPBM`)
  - `0x61`: `SHPM` (8-bit; set when `SBCO 0x05` is active; `GBCO` returns `0x05` when `1`, though live `GBCO` under `SBCO 0x05` read `{0x04, 0xff, 0x00, 0x00}`, meaning `SHPM == 0` and `BDVO == 0xC5`)
  - `0x76`: `BDVO` (8-bit; `SBCO` command/status byte)
  - `0x82`: `MBST` (8-bit; battery state)
  - `0x83`: `MCUR` (16-bit; battery current)
  - `0xA6`: `MBDC` (8-bit; used by WMI `0x1F` `GBCC`/`SBCC`)
  - `0xAA` bit 4: `SOIE` (1-bit; toggled by Intel PEP `_DSM` `Arg2 == 0x03/0x04`)
  - `0xCA`: `CSFG` (8-bit; Connected Standby Flag — set to `1` on `s2idle` entry via Intel Modern Standby `PNP0D80` `_DSM` `Arg2 == 0x05` / `GUAM(1)`, cleared to `0` on exit)
  - `0xD4`: `PSHD`, `0xD5`: `PSLD`, `0xD7`: `STSP` (returned in `GBCO` byte 2), `0xDA`: `PSIN` (Peak Shift EC mailbox)

- **Key WMI / ACPI methods:**
  - `\_SB.WMID.SBCO(Arg0=0, Arg1, 0, 0)` (WMI `0x2B` write):
    - `Arg1 = 0x00..0x05`: writes `BDVO = 0x40..0x45` and polls `(BDVO & 0x80) == 0x80` (`0xC0..0xC5`).
    - `Arg1 = 0x06`: writes `CM6C = 0x9C`, then `BDVO = 0x46` (sets `STRM = 1`?).
    - `Arg1 = 0x07`: writes `CM6C = 0x9D`, then `BDVO = 0x47`.
  - `\_SB.WMID.GBCO()` (WMI `0x2B` read):
    - Maps `BDVO == 0xC5` → `0x04`, `STRM == 1` → `0x06`, `SHPM == 1` → `0x05`; byte 2 = `STSP`.
  - `\_SB.WMID.SBCC` (WMI `0x1F` write → `MBDC` `0xA6`):
    - **Caution:** when `Arg1 != 0`, loops `While ((MBDC & 0x10) != 0x10)`. Do **not** call blind via `acpi_call` without first verifying in EC firmware that `MBDC` sets bit `0x10`, or it will hang the ACPI evaluation thread.
  - Peak Shift (`0x36` `GPST`/`SPST`, `0x37` `GBCT`/`SBCT`, `0x38` `GBST`/`SBST` → `PSIN`/`PSLD`/`PSHD`):
    - Exposes a hardware battery threshold (`10%–99%`), but EC query `_Q33` syncs RTC via `CMS0` (`SystemCMOS`), which aborts on Linux (`AE_NOT_EXIST`).

---

## 3. Step-by-Step Read-Only Inspection Plan

### Step 1 — Acquire stock BIOS capsules (`F.13` / EC `94.30` and `F.01` / EC `94.19`)
1. Download the official HP BIOS SoftPaq `.exe` installers for **HP OmniBook 7 14-fr0xxx** (`8E3B`, SKU `BN5P6EA#ABD`) from HP Support — ideally both **`F.13`** (current) and **`F.01`** (previous, so we can binary-diff `94.19` vs `94.30`).
2. Also check LVFS (`fwupdmgr get-releases` or `fwupd.org`) in case `.cab` capsules are mirrored there.

### Step 2 — Extract the EC firmware binary from the capsule
1. Unpack the SoftPaq / `.cab` in a scratch directory using Nix tools:
   ```bash
   nix-shell -p p7zip cabextract binwalk uefitool
   ```
2. Extract the UEFI capsule (`*.bin` / `*.fd`) with `7z` or `cabextract`, then inspect with `UEFIExtract` / `binwalk` to locate the embedded ITE EC firmware image:
   - Scan for version strings (`94.30`, `94.19`), ITE EC header signatures (e.g., `A5 A5 A5 A5 A5 A5 A5 B4`, `85 12`, `IT557x`), or `ECFW` / `HPQ` capsule sections.

### Step 3 — Identify EC architecture and load into Ghidra
1. Identify the exact ITE EC MCU and ISA from the header, reset vectors, and strings (modern HP laptops commonly use an ITE `IT5570`/`IT5571` RISC-V `RV32IMC` core, or older Andes N8 / 8051).
2. Open both `94.30` (`F.13`) and `94.19` (`F.01`) in Ghidra (`nix run nixpkgs#ghidra`).
3. Map the EC RAM (`ERAM`) base address and label the known offsets from Section 2 (`STRM` `0x4C`, `EBHM` `0x51`, `SHPM` `0x61`, `BDVO` `0x76`, `MBDC` `0xA6`, `SOIE` `0xAA`, `CSFG` `0xCA`, `STSP` `0xD7`, `PSIN` `0xDA`) and `CM6C` (`0x6C`) handlers.

### Step 4 — Questions to answer via static analysis
1. **Why `BDVO = 0xC5` resets during `s2idle`:**  
   Find every writer to `ERAM[0x76]` (`BDVO`) and every reader of `ERAM[0xCA]` (`CSFG`) as well as the UCSI / USB-PD renegotiation handlers. Diff `94.19` vs `94.30` around those functions to see what changed in `F.13`.
2. **Exact behavior of `SBCO 0x06` / `0x07` (`CM6C = 0x9C` / `0x9D`, `BDVO = 0x46` / `0x47`, `STRM`, `STSP`):**  
   Verify whether `0x06` is a safe persistent charge-inhibit / storage mode (and whether `0x07` or `0x00` cleanly restores charging), or a ship-mode that disconnects battery power / forces discharge.
3. **Whether hardware threshold / BHM paths are wired in `94.30`:**  
   Inspect EC handlers for `EBHM` (`0x51` bit 1), `MBDC` (`0xA6`), `STSP` (`0xD7`), and Peak Shift (`PSIN` `0x1F` / `0xDA`) to see whether any native EC charge limit survives `s2idle` without RTC sync.
4. **Whether a safe Linux-side change exists:**  
   Determine whether a `hp-wmi` patch (e.g., an alternate WMI call or `SBCO` subcommand) or an ACPI/UCSI power tweak can keep charging inhibited across `s2idle` without ever touching EC firmware.

### Step 5 — Safe validation protocol (only if Ghidra proves a safe mode)
1. Re-enable `acpi_call` temporarily in `hosts/hp-omnibook.nix`.
2. Stop `battery-charge-hold.service` and set `battery-charge-control set 100` so nothing overwrites the manual call.
3. Verify the candidate call while **awake** first (`GBCO`, `BAT0/status`, `BAT0/power_now`), then run a 90 s `sudo rtcwake -m no -s 90 && systemctl suspend` test and inspect `battery-charge-hold-sleep`'s `energy_now` logs before changing `hosts/patches/`.
