# HP OmniBook 7 14-fr0xxx (`8E3B`) BIOS & Firmware Updates

Machine: `HP OmniBook 7 Laptop 14-fr0xxx`, DMI board `8E3B`, AMI BIOS, HP Product OID `2102843521`.

Because HP does not publish `8E3B` consumer BIOS updates to LVFS (`fwupdmgr`) and Microsoft Update Catalog lags behind HP's support portal, `custom.hp-bios-updater` checks HP directly and stages SoftPaq payloads onto `/boot` (the internal FAT32 EFI System Partition) with a one-shot `systemd-boot` entry — no USB stick required.

---

## Quick Workflow

### 1. Check for updates
A user systemd timer (`hp-bios-update-check.timer`, `OnCalendar = "daily"`, `Persistent = true`) runs `hp-bios-update check --notify` automatically and sends a desktop notification (`notify-send` / `swaync`) once per newly detected BIOS version.

You can also check manually at any time:
```bash
hp-bios-update check
```

### 2. Stage the update onto `/boot`
- **Auto-download latest from HP** (verifies SHA-256 against the `.cva`, MD5 against HP's API, and `SysId` against DMI `board_name`):
  ```bash
  sudo hp-bios-update stage
  ```
- **Or use a locally downloaded SoftPaq `.exe`**:
  ```bash
  sudo hp-bios-update stage ./spXXXXXX.exe
  ```

Staging checks that `/boot` has at least 128 MiB free, unpacks the SoftPaq, stages only `08E3B` files + HP's x64 UEFI updaters onto `/boot/EFI/HP/...`, writes `/boot/loader/entries/hp-bios-update.conf` (and `hp-devfw-update.conf` when Intel ME / USB-C PD firmware is included), and runs `bootctl set-oneshot hp-bios-update.conf`.

### 3. Flash the BIOS
Plug in AC power, then reboot:
```bash
reboot
```
`systemd-boot` boots directly into `/EFI/HP/BIOSUpdate/HpBiosUpdate.efi`, verifies HP's cryptographic signatures, flashes the BIOS, and reboots back into NixOS.

### 4. (Optional) Flash Device Firmware (Intel ME / USB-C PD)
If the SoftPaq included device firmware (`08E3BME0.*`, `08E3BPD0.*`), `stage` also created `hp-devfw-update.conf`. After booting back into NixOS:
```bash
sudo hp-bios-update devfw && reboot
```

### 5. Clean up `/boot`
Remove the staged boot entries and `New/` payloads (or pass `--all` to remove all of `/boot/EFI/HP`):
```bash
sudo hp-bios-update clean
# or:
sudo hp-bios-update clean --all
```

---

## Fallbacks & Recovery

- **One-shot boot entry skipped or doesn't launch `HpBiosUpdate.efi`:**
  Tap **`Esc`** at power-on -> **`F2`** (*HP PC Hardware Diagnostics UEFI*) -> *Firmware Management* -> *BIOS Update*. HP's built-in diagnostic menu reads the exact same staged `/boot/EFI/HP/...` directory tree.
- **AMI BIOS flash cleared UEFI NVRAM boot entries (`systemd-boot` missing after reboot):**
  Tap **`F9`** at power-on, choose **`\EFI\systemd\systemd-bootx64.efi`** from the EFI boot browser, and once in NixOS re-register it:
  ```bash
  sudo bootctl install
  ```
- **Free space & power:**
  Check `df -h /boot` if staging complains about `< 128 MiB` free (e.g. prune old NixOS generations with `sudo nix-collect-garbage -d` / `sudo nixos-rebuild switch` if needed). Always keep AC power connected during flashing.

---

## How It Works Under the Hood

- **NixOS module:** [`modules/nixos/hp-bios-updater.nix`](../modules/nixos/hp-bios-updater.nix) (imported in [`configuration.nix`](../configuration.nix), enabled in [`hosts/hp-omnibook.nix`](../hosts/hp-omnibook.nix) with `productOid = 2102843521`).
- **HP support API:**
  1. `GET https://support.hp.com/wcc-services/swd-v2/osVersionData?cc=gb&lc=en&productOid=2102843521` (with a browser `User-Agent` header) resolves the `Windows 11` `osTMSId`.
  2. `POST https://support.hp.com/wcc-services/swd-v2/driverDetails` returns the `BIOS` accordion entry with `version`, `fileUrl` (`https://ftp.hp.com/pub/softpaq/.../spXXXXXX.exe`), release notes, and MD5.
  3. Fetching the matching `.cva` URL (`s/\.exe$/.cva/`) provides `SoftPaqSHA256` and `SysId` (`08E3B`).
- **SoftPaq extraction:**
  1. `7z x` unpacks `spXXXXXX.exe` to extract the inner `HPWINGUIx64.exe` (e.g. `08E3BF14.exe`).
  2. The `@HPU` (`AMI UCORE2` / `H_P_`) container appended to `HPWINGUIx64.exe` is parsed via its `@NAL` index.
  3. Compressed entries are unpacked with `uefi_firmware.efi_compressor.EfiDecompress` (and uncompressed 256-byte signatures where `comp_sz == orig_sz` are sliced directly).
  - **Insyde support (`hp-gaming`, board `8741`, OID `32885566`):** When HP's API returns `"BIOS-System Firmware"` or a SoftPaq contains an Insyde 7zS SFX (`Protect="yes"` with a 1-bit-left-rotated inner 7z archive), the updater un-rotates the payload, extracts `CrisisFolder/` x64 EFI tools, and unpacks HP's 64-byte-header `.fd`/`.fd01` transition packages into `EFI/HP/BIOS/New/` using the header-embedded filenames (e.g. `08740.bin`/`.sig` and `08740.b01`/`.s01`). Enabling `wmiTrigger = true` adds `acpi_call` and triggers HP's Insyde UEFI updater (`BiosMgmt.efi /U`) directly via `\_SB_.WMID.WMAA` (`cmd=0x02, cmdtype=0x1e`) instead of a `systemd-boot` entry; use `sudo hp-bios-update wmi-check` to test WMI capability read-only.
- **ESP layout staged on `/boot`:**
  - `/boot/EFI/HP/BIOSUpdate/` — x64 `.efi` updaters (`HpBiosUpdate.efi`, `CryptRSA.efi`, `HpBiosMgmt.efi`, `BiosMgmt.efi`, `HpDevFwUpdate.efi`, `HpCapsuleDecompressApp.efi`) and their `.s*` signatures.
  - `/boot/EFI/HP/BIOS/New/` — `08E3B.bin` and `08E3B.sig` (plus empty `Current/` and `Previous/` directories).
  - `/boot/EFI/HP/DEVFW/` & `/boot/EFI/HP/DEVFW/New/` — `HpDevFwUpdate.{efi,s12}`, `08E3BME0.{bin,sig}`, and `08E3BPD0.{bin,sig}` when present.
  - `/boot/loader/entries/hp-bios-update.conf` & `hp-devfw-update.conf` — `systemd-boot` Type #1 EFI entries.

---

## NVMe SSD Firmware Updates (`hp-gaming`: Samsung SSD 980)

`custom.hp-bios-updater` only handles HP BIOS/ME/PD SoftPaqs, and Samsung does not distribute consumer 980 NVMe firmware via LVFS (`fwupdmgr`).

1. **Check current drive model and firmware revision:**
   ```bash
   cat /sys/class/nvme/nvme0/model /sys/class/nvme/nvme0/firmware_rev
   ```
   (On `hp-gaming`, upgrading `1B4QFXO7` → `3B4QFXO7` mainly resolves false S.M.A.R.T. critical temperature warnings on Linux and improves stability.)

2. **Back up important data first**, then download Samsung's official bootable firmware ISO from `https://semiconductor.samsung.com/consumer-storage/support/tools/` (*NVMe SSD 980 Firmware*, `3B4QFXO7`).

3. **Put the ISO on a Ventoy USB stick (or flash it directly to a USB drive), boot from USB, and follow the `fumagician` prompts.**

4. **Power-cycle and verify the new revision:**
   ```bash
   cat /sys/class/nvme/nvme0/firmware_rev
   ```

5. **Check LVFS for any remaining supported firmware (e.g. UEFI `dbx`):**
   ```bash
   fwupdmgr refresh --force && fwupdmgr get-updates
   ```
