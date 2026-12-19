{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.custom.hp-bios-updater;

  pythonEnv = pkgs.python3.withPackages (ps: [ ps.uefi-firmware ]);

  hpBiosUpdate = pkgs.writeTextFile {
    name = "hp-bios-update";
    destination = "/bin/hp-bios-update";
    executable = true;
    text = ''
      #!${pythonEnv}/bin/python3
      import argparse
      import hashlib
      import html
      import json
      import os
      import re
      import shutil
      import struct
      import subprocess
      import sys
      import tempfile
      import urllib.error
      import urllib.request
      from pathlib import Path

      from uefi_firmware import efi_compressor

      DEFAULT_PRODUCT_OID = ${toString cfg.productOid}
      DEFAULT_CC = "${cfg.countryCode}"
      DEFAULT_LC = "${cfg.languageCode}"
      DEFAULT_ESP = "${cfg.espMountPoint}"

      SEVENZ_BIN = "${pkgs.p7zip}/bin/7z"
      BOOTCTL_BIN = "${pkgs.systemd}/bin/bootctl"
      NOTIFY_SEND_BIN = "${pkgs.libnotify}/bin/notify-send"

      USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
      OS_VERSION_URL = "https://support.hp.com/wcc-services/swd-v2/osVersionData"
      DRIVER_DETAILS_URL = "https://support.hp.com/wcc-services/swd-v2/driverDetails"

      DMI_BOARD_PATH = Path("/sys/class/dmi/id/board_name")
      DMI_BIOS_VERSION_PATH = Path("/sys/class/dmi/id/bios_version")
      DMI_PRODUCT_NAME_PATH = Path("/sys/class/dmi/id/product_name")


      def read_sysfs(path: Path) -> str:
          try:
              return path.read_text(encoding="utf-8", errors="replace").strip()
          except OSError:
              return ""


      def normalize_board_id(raw: str) -> str:
          cleaned = raw.strip().upper()
          if cleaned.startswith("0X"):
              cleaned = cleaned[2:]
          if not cleaned:
              raise RuntimeError("Could not determine board ID from DMI or --board")
          return cleaned.zfill(5)


      def parse_version(ver: str):
          cleaned = re.sub(r"\s+Rev\..*$", "", ver.strip(), flags=re.IGNORECASE)
          m = re.match(r"^([A-Za-z]+)?\.?([0-9]+(?:\.[0-9]+)*)$", cleaned)
          if not m:
              return (cleaned.upper(), ())
          prefix = (m.group(1) or "").upper()
          nums = tuple(int(x) for x in m.group(2).split("."))
          return (prefix, nums)


      def is_newer_version(current: str, available: str) -> bool:
          if not current or not available:
              return False
          cur_p, cur_n = parse_version(current)
          avail_p, avail_n = parse_version(available)
          if cur_n and avail_n and cur_p == avail_p:
              return avail_n > cur_n
          return available.strip().lower() != current.strip().lower()


      def strip_html(raw: str) -> str:
          if not raw:
              return ""
          text = re.sub(r"<br\s*/?>", "\n", raw, flags=re.IGNORECASE)
          text = re.sub(r"<[^>]+>", "", text)
          text = html.unescape(text)
          lines = [line.strip() for line in text.splitlines() if line.strip()]
          return "\n".join(lines)


      def http_request(url: str, data: bytes = None, headers: dict = None, timeout: int = 30) -> bytes:
          req_headers = {"User-Agent": USER_AGENT}
          if headers:
              req_headers.update(headers)
          req = urllib.request.Request(url, data=data, headers=req_headers)
          with urllib.request.urlopen(req, timeout=timeout) as resp:
              return resp.read()


      def fetch_cva_metadata(cva_url: str) -> dict:
          raw = http_request(cva_url, timeout=30).decode("utf-8", errors="replace")
          section = ""
          sys_ids = []
          sha256 = ""
          md5 = ""
          softpaq_num = ""
          version = ""

          for raw_line in raw.splitlines():
              line = raw_line.strip()
              if not line or line.startswith(";") or line.startswith("#"):
                  continue
              if line.startswith("[") and line.endswith("]"):
                  section = line[1:-1].strip()
                  continue
              if "=" not in line:
                  continue
              k, v = line.split("=", 1)
              k = k.strip()
              v = v.strip()
              kl = k.lower()

              if section == "System Information" and kl.startswith("sysid"):
                  try:
                      sys_ids.append(normalize_board_id(v))
                  except RuntimeError:
                      pass
              elif section == "Devices" and "\\" in k:
                  dev_id = k.split("\\", 1)[1]
                  try:
                      sys_ids.append(normalize_board_id(dev_id))
                  except RuntimeError:
                      pass
              elif section == "Softpaq":
                  if kl == "softpaqsha256":
                      sha256 = v.lower()
                  elif kl == "softpaqmd5":
                      md5 = v.lower()
                  elif kl == "softpaqnumber":
                      softpaq_num = v
              elif section == "General" and kl == "version":
                  version = v

          return {
              "sha256": sha256,
              "md5": md5,
              "softpaqNumber": softpaq_num,
              "version": version,
              "sysIds": sorted(set(sys_ids)),
          }


      def query_hp_latest_bios(product_oid: int, cc: str, lc: str) -> dict:
          os_url = f"{OS_VERSION_URL}?cc={cc}&lc={lc}&productOid={product_oid}"
          os_data = json.loads(http_request(os_url).decode("utf-8"))
          platforms = os_data.get("data", {}).get("osAvailablePlatformsAnsOS", {}).get("osPlatforms", [])

          win_platform = None
          for p in platforms:
              if p.get("name") == "Windows":
                  win_platform = p
                  break
          if not win_platform and platforms:
              win_platform = platforms[0]
          if not win_platform:
              raise RuntimeError("No OS platforms returned by HP osVersionData API")

          os_versions = win_platform.get("osVersions", [])
          target_os = None
          for v in os_versions:
              if v.get("name") == "Windows 11":
                  target_os = v
                  break
          if not target_os:
              for v in os_versions:
                  if "Windows 11" in v.get("name", ""):
                      target_os = v
                      break
          if not target_os and os_versions:
              target_os = os_versions[0]
          if not target_os:
              raise RuntimeError("No OS versions returned by HP osVersionData API")

          payload = json.dumps({
              "lc": lc,
              "cc": cc,
              "osTMSId": target_os["id"],
              "osName": win_platform["name"],
              "osVersion": target_os["name"],
              "platformId": target_os["id"],
              "productSeriesOid": product_oid,
              "productNumberOid": product_oid,
          }).encode("utf-8")

          details_data = json.loads(
              http_request(
                  DRIVER_DETAILS_URL,
                  data=payload,
                  headers={"Content-Type": "application/json"},
              ).decode("utf-8")
          )
          software_types = details_data.get("data", {}).get("softwareTypes", [])
          bios_entries = []
          for st in software_types:
              if st.get("accordionNameEn") == "BIOS":
                  bios_entries.extend(st.get("softwareDriversList", []))
          if not bios_entries:
              raise RuntimeError("No BIOS entry found in HP driverDetails response")

          latest = bios_entries[0].get("latestVersionDriver") or {}
          detail_info = latest.get("detailInformation") or {}
          file_list = latest.get("productSoftwareFileList") or []
          md5 = ""
          if file_list:
              md5 = (file_list[0].get("checkSum") or "").strip().lower()

          file_url = (latest.get("fileUrl") or "").strip()
          cva_url = re.sub(r"\.exe$", ".cva", file_url, flags=re.IGNORECASE) if file_url else ""

          cva_meta = {}
          if cva_url and cva_url != file_url:
              try:
                  cva_meta = fetch_cva_metadata(cva_url)
              except Exception as exc:
                  cva_meta = {"error": str(exc)}

          return {
              "title": latest.get("title", ""),
              "version": latest.get("version", ""),
              "releaseDate": latest.get("releaseDateString", ""),
              "fileName": detail_info.get("fileName", ""),
              "fileSize": latest.get("fileSize", ""),
              "fileUrl": file_url,
              "cvaUrl": cva_url,
              "md5": md5,
              "enhancements": strip_html(detail_info.get("fixesAndEnhancements", "")),
              "cva": cva_meta,
          }


      def get_state_dir() -> Path:
          xdg = os.environ.get("XDG_STATE_HOME")
          base = Path(xdg) if xdg else Path.home() / ".local" / "state"
          return base / "hp-bios-update"


      def send_desktop_notification(title: str, body: str) -> None:
          if not os.path.exists(NOTIFY_SEND_BIN):
              return
          try:
              subprocess.run(
                  [NOTIFY_SEND_BIN, "-a", "HP BIOS Updater", title, body],
                  check=False,
              )
          except Exception:
              pass


      def cmd_check(args: argparse.Namespace) -> int:
          cur_ver = read_sysfs(DMI_BIOS_VERSION_PATH)
          raw_board = read_sysfs(DMI_BOARD_PATH)
          product_name = read_sysfs(DMI_PRODUCT_NAME_PATH)
          board_id = normalize_board_id(raw_board) if raw_board else ""

          info = query_hp_latest_bios(args.product_oid, args.cc, args.lc)
          avail_ver = info["version"]
          update_avail = is_newer_version(cur_ver, avail_ver)

          cva = info.get("cva") or {}
          sys_ids = cva.get("sysIds") or []
          board_match = (board_id in sys_ids) if (board_id and sys_ids) else None

          result = {
              "productName": product_name,
              "boardId": board_id,
              "currentVersion": cur_ver,
              "availableVersion": avail_ver,
              "updateAvailable": update_avail,
              "releaseDate": info["releaseDate"],
              "fileName": info["fileName"],
              "fileUrl": info["fileUrl"],
              "md5": info["md5"],
              "sha256": cva.get("sha256", ""),
              "boardMatch": board_match,
              "cvaSysIds": sys_ids,
              "enhancements": info["enhancements"],
          }

          if args.json:
              print(json.dumps(result, indent=2))
          else:
              print(f"Machine:   {product_name or 'unknown'} (board {board_id or 'unknown'})")
              print(f"Current:   {cur_ver or 'unknown'}")
              print(f"Available: {avail_ver or 'unknown'} ({info['releaseDate'] or 'unknown date'})")
              print(f"SoftPaq:   {info['fileName']} -> {info['fileUrl']}")
              if cva.get("sha256"):
                  print(f"SHA-256:   {cva['sha256']}")
              if board_match is True:
                  print(f"Board CVA: verified ({board_id} in {', '.join(sys_ids)})")
              elif board_match is False:
                  print(f"Board CVA: MISMATCH ({board_id} not in {', '.join(sys_ids)})", file=sys.stderr)
              if info["enhancements"]:
                  print("Notes:")
                  for line in info["enhancements"].splitlines():
                      print(f"  {line}")
              print(f"Status:    {'UPDATE AVAILABLE' if update_avail else 'Up to date'}")

          if args.notify and update_avail:
              state_dir = get_state_dir()
              state_file = state_dir / "last-notified"
              marker = f"{avail_ver}|{info['fileName']}"
              prev = ""
              if state_file.exists():
                  prev = state_file.read_text(encoding="utf-8", errors="replace").strip()
              if args.force_notify or prev != marker:
                  send_desktop_notification(
                      f"BIOS update available: {avail_ver} (current: {cur_ver})",
                      "Run: sudo hp-bios-update stage",
                  )
                  state_dir.mkdir(parents=True, exist_ok=True)
                  state_file.write_text(marker + "\n", encoding="utf-8")

          return 0


      def check_ac_power() -> bool:
          ps_dir = Path("/sys/class/power_supply")
          if not ps_dir.exists():
              return True
          saw_supply = False
          for entry in ps_dir.iterdir():
              if not entry.is_dir():
                  continue
              ptype = read_sysfs(entry / "type")
              if ptype in ("Mains", "USB"):
                  online_path = entry / "online"
                  if online_path.exists():
                      saw_supply = True
                      if read_sysfs(online_path) == "1":
                          return True
          return not saw_supply


      def find_hpu_offset(data: bytes) -> int:
          idx = 0
          while True:
              idx = data.find(b"@HPU", idx)
              if idx == -1:
                  return -1
              if idx + 16 <= len(data) and data[idx + 12 : idx + 16] == b"H_P_":
                  return idx
              idx += 4


      def decompress_hpu_entry(payload: bytes) -> bytes:
          if len(payload) < 8:
              raise RuntimeError("Truncated @HPU section payload")
          comp_sz, orig_sz = struct.unpack("<II", payload[:8])
          if comp_sz == orig_sz:
              if len(payload) < 8 + orig_sz:
                  raise RuntimeError(f"Truncated uncompressed @HPU entry: need {8 + orig_sz}, got {len(payload)}")
              return payload[8 : 8 + orig_sz]
          out = efi_compressor.EfiDecompress(payload + b"\x00" * 16, len(payload) + 16)
          if len(out) != orig_sz:
              raise RuntimeError(f"Decompressed size mismatch: expected {orig_sz}, got {len(out)}")
          return out


      def extract_hpu_container(exe_path: Path, out_dir: Path) -> dict:
          data = exe_path.read_bytes()
          hpu_off = find_hpu_offset(data)
          if hpu_off == -1:
              raise RuntimeError(f"Could not find @HPU container inside {exe_path.name}")

          magic, total_size, _, sig2 = struct.unpack("<4sII4s", data[hpu_off : hpu_off + 16])
          if magic != b"@HPU" or sig2 != b"H_P_":
              raise RuntimeError("Invalid @HPU header")

          end_off = min(len(data), hpu_off + total_size)
          sections = {}
          off = hpu_off + 16
          while off + 16 <= end_off:
              tag = data[off : off + 4].decode("latin1")
              sz, _, _ = struct.unpack("<III", data[off + 4 : off + 16])
              if sz < 16 or off + sz > end_off:
                  raise RuntimeError(f"Invalid @HPU section size {sz} at {off:#x}")
              sections[tag] = data[off + 16 : off + sz]
              off += sz

          if "@NAL" not in sections:
              raise RuntimeError("@NAL index missing from @HPU container")

          nal_text = decompress_hpu_entry(sections["@NAL"]).decode("utf-8", errors="replace")
          extracted = {}
          for line in nal_text.splitlines():
              line = line.strip()
              if not line or ":" not in line:
                  continue
              tag, filename = line.split(":", 1)
              tag = tag.strip()
              filename = Path(filename.strip()).name
              if tag not in sections:
                  raise RuntimeError(f"Missing @HPU section {tag} for {filename}")
              raw = decompress_hpu_entry(sections[tag])
              dest = out_dir / filename
              dest.write_bytes(raw)
              extracted[filename] = dest

          if "@CMD" in sections:
              cmd_text = decompress_hpu_entry(sections["@CMD"]).decode("utf-8", errors="replace").strip()
              extracted["_CMD"] = cmd_text

          return extracted


      def unpack_softpaq(softpaq_path: Path, work_dir: Path) -> tuple[dict, str]:
          extract_dir = work_dir / "7z"
          extract_dir.mkdir(parents=True, exist_ok=True)
          proc = subprocess.run(
              [SEVENZ_BIN, "x", "-y", f"-o{extract_dir}", str(softpaq_path)],
              capture_output=True,
              text=True,
          )
          if proc.returncode != 0:
              raise RuntimeError(f"7z extraction failed: {proc.stderr or proc.stdout}")

          hpu_dir = work_dir / "hpu"
          hpu_dir.mkdir(parents=True, exist_ok=True)

          for candidate in sorted(extract_dir.rglob("*.exe")):
              if find_hpu_offset(candidate.read_bytes()) != -1:
                  m = re.search(r"F\.?([0-9]+)", candidate.stem, re.IGNORECASE)
                  ver_hint = f"F.{m.group(1)}" if m else candidate.stem
                  return extract_hpu_container(candidate, hpu_dir), ver_hint

          raise RuntimeError(f"No @HPU BIOS payload found inside {softpaq_path.name}")


      def verify_file_hashes(path: Path, expected_sha256: str = "", expected_md5: str = "") -> None:
          h256 = hashlib.sha256()
          hmd5 = hashlib.md5()
          with path.open("rb") as f:
              while True:
                  chunk = f.read(1024 * 1024)
                  if not chunk:
                      break
                  h256.update(chunk)
                  hmd5.update(chunk)
          if expected_sha256 and h256.hexdigest().lower() != expected_sha256.lower():
              raise RuntimeError(
                  f"SHA-256 mismatch for {path.name}: expected {expected_sha256}, got {h256.hexdigest()}"
              )
          if expected_md5 and hmd5.hexdigest().lower() != expected_md5.lower():
              raise RuntimeError(
                  f"MD5 mismatch for {path.name}: expected {expected_md5}, got {hmd5.hexdigest()}"
              )


      def require_root_if_live_esp(esp: Path) -> None:
          esp_abs = os.path.realpath(esp)
          live_abs = os.path.realpath(DEFAULT_ESP)
          if esp_abs in ("/boot", live_abs) and os.geteuid() != 0:
              raise RuntimeError(f"Root privileges required to modify {esp}; re-run with sudo.")


      def cmd_stage(args: argparse.Namespace) -> int:
          esp = Path(args.esp)
          require_root_if_live_esp(esp)

          if not esp.exists():
              raise RuntimeError(f"ESP path does not exist: {esp}")

          free_bytes = shutil.disk_usage(esp).free
          min_free = 128 * 1024 * 1024
          if free_bytes < min_free:
              raise RuntimeError(
                  f"Insufficient free space on {esp}: {free_bytes // (1024 * 1024)} MiB available, need >= 128 MiB"
              )

          if not check_ac_power():
              print(
                  "WARNING: AC power does not appear to be connected. Plug in the charger before rebooting to flash.",
                  file=sys.stderr,
              )

          raw_board = args.board or read_sysfs(DMI_BOARD_PATH)
          board_id = normalize_board_id(raw_board)

          with tempfile.TemporaryDirectory(prefix="hp-bios-stage-") as tmp:
              work_dir = Path(tmp)
              version_label = ""

              if args.softpaq:
                  softpaq_path = Path(args.softpaq)
                  if not softpaq_path.is_file():
                      raise RuntimeError(f"SoftPaq file not found: {softpaq_path}")
              else:
                  print("Querying HP support catalog for latest BIOS...")
                  info = query_hp_latest_bios(args.product_oid, args.cc, args.lc)
                  if not info["fileUrl"]:
                      raise RuntimeError("HP API did not return a SoftPaq download URL")
                  cva = info.get("cva") or {}
                  sys_ids = cva.get("sysIds") or []
                  if sys_ids and board_id not in sys_ids and not args.force:
                      raise RuntimeError(
                          f"Board {board_id} is not listed in CVA SysIds ({', '.join(sys_ids)}); pass --force to override"
                      )
                  version_label = info["version"]
                  dl_name = info["fileName"] or Path(info["fileUrl"]).name
                  softpaq_path = work_dir / dl_name
                  print(f"Downloading {info['fileUrl']} ({info['version']})...")
                  softpaq_bytes = http_request(info["fileUrl"], timeout=120)
                  softpaq_path.write_bytes(softpaq_bytes)
                  verify_file_hashes(
                      softpaq_path,
                      expected_sha256=cva.get("sha256", ""),
                      expected_md5=info.get("md5", ""),
                  )
                  print("Verified SoftPaq checksums.")

              extracted, ver_hint = unpack_softpaq(softpaq_path, work_dir)
              if not version_label:
                  version_label = ver_hint

              bios_bin = f"{board_id}.bin"
              bios_sig = f"{board_id}.sig"
              if bios_bin not in extracted or bios_sig not in extracted:
                  available_bins = sorted(k for k in extracted if k.endswith(".bin"))
                  raise RuntimeError(
                      f"BIOS payload for board {board_id} ({bios_bin}/{bios_sig}) not found; "
                      f"found: {', '.join(available_bins)}"
                  )

              hp_dir = esp / "EFI" / "HP"
              bios_update_dir = hp_dir / "BIOSUpdate"
              bios_new_dir = hp_dir / "BIOS" / "New"
              bios_cur_dir = hp_dir / "BIOS" / "Current"
              bios_prev_dir = hp_dir / "BIOS" / "Previous"
              devfw_dir = hp_dir / "DEVFW"
              devfw_new_dir = devfw_dir / "New"

              for d in (bios_update_dir, bios_new_dir, bios_cur_dir, bios_prev_dir):
                  d.mkdir(parents=True, exist_ok=True)

              # Stage x64 UEFI updaters and signatures (skip amigendrv64.sys and 32-bit binaries)
              updater_exts = {".efi", ".s09", ".s12", ".s14", ".s23"}
              staged_updaters = []
              for fname, fpath in sorted(extracted.items()):
                  if fname.startswith("_"):
                      continue
                  p = Path(fname)
                  if p.suffix.lower() not in updater_exts:
                      continue
                  if "32" in p.stem:
                      continue
                  shutil.copy2(fpath, bios_update_dir / fname)
                  staged_updaters.append(fname)

              if "HpBiosUpdate.efi" not in staged_updaters:
                  raise RuntimeError("HpBiosUpdate.efi was not found in SoftPaq")

              # Stage BIOS image + signature for this board only
              shutil.copy2(extracted[bios_bin], bios_new_dir / bios_bin)
              shutil.copy2(extracted[bios_sig], bios_new_dir / bios_sig)

              # Stage device firmware (Intel ME, USB-C PD) for this board if present
              devfw_files = []
              for fname, fpath in sorted(extracted.items()):
                  if fname.startswith("_") or fname in (bios_bin, bios_sig):
                      continue
                  if fname.startswith(board_id) and Path(fname).suffix.lower() in (".bin", ".sig"):
                      devfw_files.append((fname, fpath))

              if devfw_files:
                  devfw_new_dir.mkdir(parents=True, exist_ok=True)
                  for helper in ("HpDevFwUpdate.efi", "HpDevFwUpdate.s12"):
                      if helper in extracted:
                          shutil.copy2(extracted[helper], devfw_dir / helper)
                  for fname, fpath in devfw_files:
                      shutil.copy2(fpath, devfw_new_dir / fname)

              # Write systemd-boot entries
              entries_dir = esp / "loader" / "entries"
              entries_dir.mkdir(parents=True, exist_ok=True)

              bios_entry = entries_dir / "hp-bios-update.conf"
              bios_entry.write_text(
                  f"title HP BIOS Update ({version_label})\n"
                  "efi /EFI/HP/BIOSUpdate/HpBiosUpdate.efi\n",
                  encoding="utf-8",
              )

              devfw_entry = entries_dir / "hp-devfw-update.conf"
              if devfw_files and (devfw_dir / "HpDevFwUpdate.efi").exists():
                  devfw_entry.write_text(
                      "title HP Device Firmware Update (ME/PD)\n"
                      "efi /EFI/HP/DEVFW/HpDevFwUpdate.efi\n",
                      encoding="utf-8",
                  )
              elif devfw_entry.exists():
                  devfw_entry.unlink()

              oneshot_set = False
              if not args.no_oneshot and os.path.realpath(esp) == os.path.realpath(DEFAULT_ESP):
                  subprocess.run([BOOTCTL_BIN, "set-oneshot", "hp-bios-update.conf"], check=True)
                  oneshot_set = True

              print(f"Staged BIOS {version_label} for board {board_id} onto {esp}:")
              print(f"  BIOS payload:    {bios_new_dir / bios_bin} ({extracted[bios_bin].stat().st_size} bytes)")
              print(f"  BIOS signature:  {bios_new_dir / bios_sig}")
              if devfw_files:
                  print(f"  Device firmware: {', '.join(fn for fn, _ in devfw_files)}")
              print(f"  Boot entry:      {bios_entry}")
              if oneshot_set:
                  print("  One-shot boot:   hp-bios-update.conf armed for next reboot")
              else:
                  print("  One-shot boot:   not armed (--no-oneshot or custom --esp)")
              print("")
              print("Next steps:")
              print("  1. Ensure AC power is plugged in, then run: reboot")
              print("  2. Fallback if one-shot entry is skipped: tap Esc -> F2 -> Firmware Management -> BIOS Update")
              if devfw_files:
                  print("  3. After BIOS boots back into Linux, optionally update ME/PD: sudo hp-bios-update devfw && reboot")
              print("  4. Clean up staged ESP files afterward: sudo hp-bios-update clean")

          return 0


      def cmd_devfw(args: argparse.Namespace) -> int:
          esp = Path(args.esp)
          require_root_if_live_esp(esp)
          entry = esp / "loader" / "entries" / "hp-devfw-update.conf"
          if not entry.is_file():
              raise RuntimeError(f"Device firmware boot entry not found: {entry}")
          subprocess.run([BOOTCTL_BIN, "set-oneshot", "hp-devfw-update.conf"], check=True)
          print("Armed one-shot boot entry hp-devfw-update.conf. Plug in AC power and run: reboot")
          return 0


      def cmd_clean(args: argparse.Namespace) -> int:
          esp = Path(args.esp)
          require_root_if_live_esp(esp)

          for conf in ("hp-bios-update.conf", "hp-devfw-update.conf"):
              p = esp / "loader" / "entries" / conf
              if p.exists():
                  p.unlink()
                  print(f"Removed {p}")

          if args.all:
              hp_dir = esp / "EFI" / "HP"
              if hp_dir.exists():
                  shutil.rmtree(hp_dir)
                  print(f"Removed {hp_dir}")
          else:
              for rel in ("EFI/HP/BIOS/New", "EFI/HP/DEVFW/New"):
                  p = esp / rel
                  if p.exists():
                      shutil.rmtree(p)
                      print(f"Removed {p}")

          return 0


      def main() -> int:
          parser = argparse.ArgumentParser(
              prog="hp-bios-update",
              description="Check and stage HP BIOS updates directly onto the EFI System Partition.",
          )
          sub = parser.add_subparsers(dest="command", required=True)

          p_check = sub.add_parser("check", help="Check HP support catalog for newer BIOS releases")
          p_check.add_argument("--product-oid", type=int, default=DEFAULT_PRODUCT_OID)
          p_check.add_argument("--cc", default=DEFAULT_CC)
          p_check.add_argument("--lc", default=DEFAULT_LC)
          p_check.add_argument("--notify", action="store_true", help="Send desktop notification if an update is available")
          p_check.add_argument("--force-notify", action="store_true", help="Send notification even if already notified for this version")
          p_check.add_argument("--json", action="store_true", help="Output JSON")

          for name in ("stage", "install"):
              p_stage = sub.add_parser(name, help="Download/extract SoftPaq and stage BIOS update onto ESP")
              p_stage.add_argument("softpaq", nargs="?", help="Optional local SoftPaq .exe path (downloads latest if omitted)")
              p_stage.add_argument("--esp", default=DEFAULT_ESP, help=f"ESP mount point (default: {DEFAULT_ESP})")
              p_stage.add_argument("--no-oneshot", action="store_true", help="Do not run bootctl set-oneshot")
              p_stage.add_argument("--board", help="Override DMI board ID (e.g. 8E3B)")
              p_stage.add_argument("--force", action="store_true", help="Bypass CVA SysId board check")
              p_stage.add_argument("--product-oid", type=int, default=DEFAULT_PRODUCT_OID)
              p_stage.add_argument("--cc", default=DEFAULT_CC)
              p_stage.add_argument("--lc", default=DEFAULT_LC)

          p_devfw = sub.add_parser("devfw", help="Arm one-shot boot into staged HP Device Firmware (ME/PD) updater")
          p_devfw.add_argument("--esp", default=DEFAULT_ESP)

          p_clean = sub.add_parser("clean", help="Remove staged HP BIOS update files and boot entries from ESP")
          p_clean.add_argument("--esp", default=DEFAULT_ESP)
          p_clean.add_argument("--all", action="store_true", help="Remove the entire EFI/HP directory")

          args = parser.parse_args()
          try:
              if args.command == "check":
                  return cmd_check(args)
              if args.command in ("stage", "install"):
                  return cmd_stage(args)
              if args.command == "devfw":
                  return cmd_devfw(args)
              if args.command == "clean":
                  return cmd_clean(args)
          except Exception as exc:
              print(f"Error: {exc}", file=sys.stderr)
              return 1
          return 0


      if __name__ == "__main__":
          sys.exit(main())
    '';
  };
in
{
  options.custom.hp-bios-updater = {
    enable = mkEnableOption "HP BIOS update checker and ESP staging tool";

    productOid = mkOption {
      type = types.int;
      description = "HP support product OID for querying BIOS releases (e.g. 2102843521).";
    };

    countryCode = mkOption {
      type = types.str;
      default = "gb";
      description = "HP support country code (cc) used when querying driverDetails.";
    };

    languageCode = mkOption {
      type = types.str;
      default = "en";
      description = "HP support language code (lc) used when querying driverDetails.";
    };

    espMountPoint = mkOption {
      type = types.str;
      default = "/boot";
      description = "Mount point of the FAT32 EFI System Partition (ESP).";
    };

    checkInterval = mkOption {
      type = types.str;
      default = "daily";
      description = "Systemd OnCalendar schedule for periodic BIOS update checks.";
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [ hpBiosUpdate ];

    systemd.user.services.hp-bios-update-check = {
      description = "Check for HP BIOS updates";
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${hpBiosUpdate}/bin/hp-bios-update check --notify";
      };
    };

    systemd.user.timers.hp-bios-update-check = {
      description = "Periodic HP BIOS update check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.checkInterval;
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
    };
  };
}
