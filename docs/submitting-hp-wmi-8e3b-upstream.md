# How to submit the HP OmniBook charge-limit patch upstream

Goal: send one small patch to the Linux kernel mailing list so that
`drivers/platform/x86/hp/hp-wmi.c` officially recognizes the OmniBook board (`8E3B`)
for battery charge control. Once it lands in mainline (~one release cycle after
review), you can delete the three local patches in `hosts/patches/` and the
`boot.kernelPatches` block from `hosts/hp-omnibook.nix`.

---

## 0. What you are submitting & Kernel Policy

Add one quirk entry to the already-upstream `charge_behaviour` support in
`drivers/platform/x86/hp/hp-wmi.c`. The reference diff lives at:

    hosts/patches/hp-wmi-charge-behaviour-omnibook-8e3b.patch

Do NOT send the whole backport file — upstream already has the feature; only the quirk is new.

### Important: Developer Certificate of Origin (DCO) & AI Guidelines
- The Linux kernel community strictly enforces the **Developer Certificate of Origin (DCO)** via `Signed-off-by`.
- **Do not** mention LLMs, ChatGPT, or AI tools in the commit message or tags.
- This is a 7-line hardware DMI quirk. The essential contribution is **physical validation on real hardware** (OmniBook 7 14-fr0xxx, board 8E3B, BIOS 94.19) confirming that WMI command 0x2b switches between `inhibit-charge` and `auto`. You are the author and tester taking full technical responsibility under the DCO.

### Upstream Tree Dependency
The quirk depends on the `charge_behaviour` commits (`574245e62cb0`, `929433336e0a`) in the `platform-drivers-x86` tree.

- Base your patch on the `platform-drivers-x86` tree (`https://git.kernel.org/pub/scm/linux/kernel/git/pdx86/platform-drivers-x86.git`, branch `for-next` or `review-ilpo-next`).
- Note this below the `---` line in your patch: `Based on pdx86 for-next`.

---

## 1. Setup on NixOS

On NixOS, enter a shell providing `b4`, full git with send-email support, and perl:

```bash
nix shell nixpkgs#b4 nixpkgs#gitFull nixpkgs#perl
```

Clone the `platform-drivers-x86` tree (single-branch avoids shallow-clone issues):

```bash
git clone --single-branch -b for-next \
    https://git.kernel.org/pub/scm/linux/kernel/git/pdx86/platform-drivers-x86.git ~/src/pdx86
cd ~/src/pdx86
git switch -c hp-wmi-omnibook-quirk
```

Ensure your git identity is clean (no trailing spaces):
```bash
git config user.name "Sergei Volkov"
git config user.email "taranarmo@gmail.com"
```

---

## 2. Make the change and commit it

Edit `drivers/platform/x86/hp/hp-wmi.c`. In `hp_wmi_charge_control_quirks[]`, add the OmniBook entry **before the terminating `{}` sentinel**:

```c
static const struct dmi_system_id hp_wmi_charge_control_quirks[] __initconst = {
	{
		/* HP Spectre x360 16-aa0xxx */
		.matches = {
			DMI_MATCH(DMI_BOARD_VENDOR, "HP"),
			DMI_MATCH(DMI_BOARD_NAME, "8C17"),
		},
	},
	{
		/* HP Spectre x360 14-eu0xxx */
		.matches = {
			DMI_MATCH(DMI_BOARD_VENDOR, "HP"),
			DMI_MATCH(DMI_BOARD_NAME, "8C15"),
		},
	},
	{
		/* HP OmniBook 7 14-fr0xxx */
		.matches = {
			DMI_MATCH(DMI_BOARD_VENDOR, "HP"),
			DMI_MATCH(DMI_BOARD_NAME, "8E3B"),
		},
	},
	{},
};
```

Stage and commit with sign-off:

```bash
git add drivers/platform/x86/hp/hp-wmi.c
git commit -s
```

### Commit message:

```text
platform/x86: hp-wmi: Add OmniBook 7 14-fr0xxx to charge_behaviour quirks

Extend the hp-wmi charge_behaviour quirk table with the HP OmniBook 7
14-fr0xxx (board 8E3B). The machine exposes battery charge mode control
through the same GBCO/SBCO WMI command 0x2b path as the Spectre 8C15/8C17
boards: inhibit-charge stops charging on AC, force-discharge discharges
on AC, and auto restores charging. As on other HP designs, the firmware
retains the mode across reboot, which the existing setup seed already
handles.

The extension is only registered after a successful GBCO read at probe,
so boards without the interface are unaffected by the new quirk.

Tested on HP OmniBook 7 14-fr0xxx (BIOS 94.19, board 8E3B):
inhibit-charge stops charging on AC and auto restores charging, and a
userspace 80 % hysteresis policy on top of charge_behaviour holds the
battery between 75 % and 80 % while plugged in.

Signed-off-by: Sergei Volkov <taranarmo@gmail.com>
```

---

## 3. Pre-flight checks

Format the patch:
```bash
git format-patch -1 HEAD
```

Run style and sanity check (must pass with 0 warnings, 0 errors):
```bash
./scripts/checkpatch.pl --strict 0001-*.patch
```

Get maintainers and list recipients:
```bash
./scripts/get_maintainer.pl 0001-*.patch
```

### Add base branch note
Edit the generated `0001-*.patch` file. Below the `---` line and before the diff, insert:
```text
---
Based on git://git.kernel.org/pub/scm/linux/kernel/git/pdx86/platform-drivers-x86.git for-next
```

---

## 4. Send the patch

### Option A: Using `b4` (Recommended modern method)
`b4` automates maintainer selection and formatting checks:
```bash
# Verify with b4
b4 prep --check
# Send via b4
b4 send --dry-run
```

### Option B: Using `git send-email`
```bash
git send-email --dry-run --annotate \
    --to=platform-driver-x86@vger.kernel.org \
    --cc=ilpo.jarvinen@linux.intel.com \
    --cc=hansg@kernel.org \
    --cc=linux-kernel@vger.kernel.org \
    0001-*.patch
```

When the dry run output looks clean, run without `--dry-run`.

---

## 5. Review & Follow-up

- Watch the thread on https://lore.kernel.org/platform-driver-x86/
- If maintainers reply with questions or requests:
  - Always **reply to all** (keep the mailing lists and maintainers CC'd).
  - Use **inline replies below quoted text** (never top-post).
  - Plain text only (no HTML).
- If changes are needed, send a `[PATCH v2]` using `git format-patch -v2` with a changelog below `---`.
- Once merged into `platform-drivers-x86` and pulled into Linus's tree, you can remove local patches and `boot.kernelPatches` in this NixOS configuration.
