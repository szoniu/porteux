# CLAUDE.md — Project context for Claude Code

> Testing notes (shared `lib/dialog.sh` conventions across the 6 sibling installers, gum/TERM quirks, real-hardware test loop) → **[docs/TESTING-NOTES.md](docs/TESTING-NOTES.md)**.

## What this is

Interactive TUI installer for PorteuX Linux written in Bash. Goal: boot any live Linux ISO with networking, clone the repo, run `./install.sh` and be guided through the entire process from disk partitioning to a working PorteuX system. After a crash: `./install.sh --resume` scans disks and resumes from the last checkpoint.

## Architecture

### Single-process model

Unlike the Void/Gentoo installers (which use a two-process model with chroot), the PorteuX installer is **single-process** — no chroot needed. PorteuX is a modular live system where the "installation" is essentially extracting ISO contents to a partition and configuring the bootloader.

Flow: `TUI wizard → partition disk → download ISO → extract → configure bootloader → set persistence → optional modules → done`

### What makes PorteuX different

PorteuX is **NOT** a traditional Linux installation:
- **Slackware-based** — uses Slackware current (rolling) packages
- **Modular squashfs** — system is composed of `.xzm` modules (squashfs + zstd compression, AUFS overlay)
- **No package manager post-install** — the base system comes as pre-built modules
- **Init system**: sysvinit (traditional Slackware init)
- **Persistence via AUFS** — changes are stored in a separate overlay directory (`/porteux/changes/`)
- **8 desktop variants** — each is a separate ISO: cinnamon, cosmic, gnome, kde, lxde, lxqt, mate, xfce
- **No chroot** — no need to enter the installed system to configure it

### File structure

```
install.sh              — Entry point, argument parsing, phase orchestration
configure.sh            — Wrapper: exec install.sh --configure

lib/                    — Library modules (NEVER execute directly)
├── protection.sh       — Guard: checks $_PORTEUX_INSTALLER
├── constants.sh        — Global constants, paths, CONFIG_VARS[], CHECKPOINTS[]
├── logging.sh          — elog/einfo/ewarn/eerror/die/die_trace, colors, log to file
├── utils.sh            — try (interactive recovery), checkpoint_set/reached/validate, is_root/is_efi/has_network/ensure_dns, generate_password_hash, device names (whole_disk_of, same_device)
├── resume.sh           — --resume: disk scan, partition names of this boot, disk choice in its wizard
├── dialog.sh           — Wrapper gum/dialog/whiptail, primitives (msgbox/yesno/menu/radiolist/checklist/gauge/infobox/inputbox/passwordbox), wizard runner (register_wizard_screens + run_wizard), bundled gum extraction
├── config.sh           — config_save/load/set/get/dump/diff (${VAR@Q} quoting), validate_config()
├── hardware.sh         — detect_cpu/gpu(multi-GPU/hybrid)/disks/esp/installed_oses, detect_asus_rog, detect_surface, detect_bluetooth/fingerprint/thunderbolt/sensors/webcam/wwan, get_hardware_summary
├── disk.sh             — Two-phase: disk_plan_add/add_stdin/show/auto/dualboot → cleanup_target_disk + disk_execute_plan (sfdisk), mount/unmount_filesystems, get_uuid/get_partuuid, shrink helpers
├── network.sh          — check_network, sync_clock (best effort, never through try)
├── iso.sh              — porteux_resolve_asset_url (GitHub release asset lookup), iso_get_url/download/verify/extract (_iso_ensure_file: where the ISO is after --resume)
├── modules.sh          — modules_list_installed, modules_download_optional, modules_ensure_locale_support (auto-load 08-multilanguage for non-base locales), modules_verify, _download_optional_module, _download_nvidia_module
├── bootloader.sh       — bootloader_install (_bootloader_install_efi uses the loader from the ISO: GRUB since 3.0, syslinux before; _bootloader_install_bios puts the loader from the ISO into the MBR), _apply_boot_config → _rewrite_boot_config (awk rewriter for grub.cfg and porteux.cfg: default entry + persistence + UMPC, idempotent)
├── persistence.sh      — persistence_setup (_setup_persistent_changes; on FAT32 _make_changes_file: a filesystem in /porteux/changes.dat, mounted at changes/), persistence_get_boot_param, persistence_clean
├── system.sh           — system_configure (hostname/timezone/locale/keymap), system_create_users (first-boot script via rc.local), system_finalize
├── hooks.sh            — maybe_exec 'before_X' / 'after_X'
├── umpc.sh             — UMPC quirks (GPD Pocket/Win, Chuwi MiniBook X): panel
│                         rotation cmdline, ALC287 unmute, SDDM greeter rotation,
│                         GPD fan note; _umpc_config_root picks changes/ vs root
└── preset.sh           — preset_export/import (hardware overlay)

tui/                    — TUI screens
├── welcome.sh          — screen_welcome: branding + prereq check
├── preset_load.sh      — screen_preset_load: skip/file/browse
├── hw_detect.sh        — screen_hw_detect: detect_all_hardware + summary
├── disk_select.sh      — screen_disk_select: disk + scheme (auto/dual-boot/manual) + _shrink_wizard()
├── filesystem_select.sh — screen_filesystem_select: ext4/fat32/btrfs/xfs
├── swap_config.sh      — screen_swap_config: none/partition/file (no partition with dual-boot, no file on FAT32)
├── desktop_select.sh   — screen_desktop_select: 8 desktop variants (kde/xfce/lxqt/cinnamon/mate/gnome/lxde/cosmic)
├── gpu_config.sh       — screen_gpu_config: nvidia module yes/no, AMD/Intel info
├── display_server.sh   — screen_display_server: auto/wayland/x11 (COSMIC is
│                         Wayland-only; XFCE/MATE/Cinnamon/LXDE are X11-only)
├── persistence_config.sh — screen_persistence_config: changes (persistent) / none (immutable), size of changes.dat on FAT32
├── boot_mode_config.sh — screen_boot_mode_config: normal/copy2ram/fresh/text
├── module_select.sh    — screen_module_select: 05-devel, 08-multilanguage, 0050-multilib-lite
├── network_config.sh   — screen_network_config: hostname
├── locale_config.sh    — screen_locale_config: timezone + locale + keymap
├── user_config.sh      — screen_user_config: root pwd, user, groups
├── preset_save.sh      — screen_preset_save: optional export
├── summary.sh          — screen_summary: validate_config + full summary + "YES" + countdown
└── progress.sh         — screen_progress: resume detection + phase execution

data/                   — Static databases + bundled assets
├── gpu_database.sh     — nvidia_generation(), get_gpu_recommendation()
├── mirrors.sh          — PORTEUX_MIRRORS[], download source info
├── dialogrc            — Dark TUI theme
├── efibootmgr.tar.gz   — efibootmgr 18 with its libraries, for media that have none
└── gum.tar.gz          — Bundled gum v0.17.0 binary (static ELF x86-64)

scripts/                — Post-install tooling shipped onto the target
└── porteux-update-modules.sh — optional-module updates (--download), full base
                          upgrade from a new ISO (--upgrade-base), and boot-label
                          persistence repair (--fix-persistence). Installed by
                          system_finalize into BOTH the overlay (/usr/local/bin)
                          and the media root (/porteux/porteux-update-modules).

presets/                — Example configurations
tests/                  — Tests (bash, standalone)
hooks/                  — *.sh.example
docs/                   — TESTING-NOTES.md (shared dialog.sh conventions, gum/TERM
                          quirks, real-hardware test loop)
```

### CLI

| Flag | Effect |
|---|---|
| (none) | full run: wizard → install |
| `--configure` | wizard only, write the config file, do not install |
| `--install` | install from an existing config, no wizard |
| `--resume` | scan disks, resume from the last reached checkpoint |
| `--config FILE` | use FILE instead of the default config path |
| `--dry-run` | no destructive operation is executed |
| `--force` | skip confirmations |
| `--non-interactive` | never prompt (implies decisions come from the config) |
| `--help` / `-h` | usage |

### TUI screen conventions

The wizard has **17 screens** (order defined by `register_wizard_screens` in
`install.sh`), with `screen_display_server` as the 9th.

Each screen is a `screen_*()` function that returns:
- `0` (`TUI_NEXT`) — proceed forward
- `1` (`TUI_BACK`) — go back
- `2` (`TUI_ABORT`) — abort

`run_wizard()` in `lib/dialog.sh` manages the screen index based on return code. Cancel in any dialog is treated as `TUI_BACK`.

### Configuration variables

All config variables are defined in `CONFIG_VARS[]` in `lib/constants.sh`:

| Variable | Values | Description |
|---|---|---|
| `TARGET_DISK` | /dev/sda, /dev/nvme0n1 | Target disk device |
| `PARTITION_SCHEME` | auto/dual-boot/manual | Partitioning strategy |
| `FILESYSTEM` | ext4/fat32/btrfs/xfs | Root filesystem type |
| `SWAP_TYPE` | none/partition/file | Swap configuration |
| `SWAP_SIZE_MIB` | integer | Swap size |
| `DESKTOP_VARIANT` | kde/xfce/lxqt/cinnamon/mate/gnome/lxde/cosmic | PorteuX desktop ISO variant |
| `ISO_URL` | URL | ISO download URL (auto-resolved or custom) |
| `BOOT_MODE` | normal/fresh/copy2ram/text | Default boot mode |
| `PERSISTENCE_MODE` | changes/none | Persistence mode (AUFS overlay) |
| `PERSISTENCE_SIZE_MIB` | 512-4095 | Size of `changes.dat`, FAT32 only (empty: a quarter of the partition) |
| `NVIDIA_MODULE` | yes/no | Download NVIDIA driver .xzm module |
| `ENABLE_DEVEL_MODULE` | yes/no | Download 05-devel module |
| `ENABLE_MULTILANG_MODULE` | yes/no | Download 08-multilanguage module |
| `ENABLE_MULTILIB_MODULE` | yes/no | Download 0050-multilib-lite module |
| `HOSTNAME` | string | System hostname (RFC 1123) |
| `TIMEZONE` | Region/City | e.g. `Europe/Warsaw` |
| `LOCALE` | locale string | e.g. `en_US.UTF-8` |
| `KEYMAP` | keymap name | e.g. `us`, `pl` |
| `ROOT_PASSWORD_HASH` | SHA-512 hash | Root password (never plaintext) |
| `USERNAME` | string | Regular user login |
| `USER_PASSWORD_HASH` | SHA-512 hash | User password |
| `USER_GROUPS` | comma-separated | e.g. `wheel,audio,video` |
| `DISPLAY_SERVER` | auto/wayland/x11 | Session type (COSMIC is Wayland-only; XFCE/MATE/Cinnamon/LXDE are X11-only) |
| `GPU_VENDOR` | nvidia/amd/intel/none/unknown | Detected GPU |
| `ESP_PARTITION` | /dev/sdX1 | EFI System Partition |
| `ESP_REUSE` | yes/no | Reuse an existing ESP (dual-boot) instead of creating one |
| `ROOT_PARTITION` | /dev/sdX2 | Root partition |
| `SWAP_PARTITION` | /dev/sdX3 | Swap partition (when `SWAP_TYPE=partition`) |

`CONFIG_VARS[]` holds **58** names in total — the table above lists the ones a
human sets. The rest are detection results persisted for resume/preset, grouped in
`lib/constants.sh` exactly as below; read that file rather than duplicating them
here:

| Group | Variables |
|---|---|
| GPU detail | `GPU_DEVICE_ID`, `GPU_DEVICE_NAME`, `GPU_DRIVER`, `HYBRID_GPU`, `IGPU_VENDOR`, `IGPU_DEVICE_NAME`, `DGPU_VENDOR`, `DGPU_DEVICE_NAME` |
| Hardware detection | `ASUS_ROG_DETECTED`, `WINDOWS_DETECTED`, `LINUX_DETECTED`, `DETECTED_OSES_SERIALIZED`, `BLUETOOTH_DETECTED`, `FINGERPRINT_DETECTED`, `THUNDERBOLT_DETECTED`, `SENSORS_DETECTED`, `WEBCAM_DETECTED`, `WWAN_DETECTED`, `SURFACE_DETECTED`, `SURFACE_MODEL` |
| UMPC | `UMPC_DETECTED`, `UMPC_VENDOR`, `UMPC_MODEL`, `UMPC_PANEL_ORIENTATION`, `UMPC_VIDEO_CONNECTOR`, `UMPC_FBCON_ROTATE`, `UMPC_ALC287_QUIRK`, `UMPC_GPD_FAN` |
| Dual-boot | `SHRINK_PARTITION`, `SHRINK_PARTITION_FSTYPE`, `SHRINK_NEW_SIZE_MIB` |

### PorteuX-specific patterns

#### Modular system (no package manager)

PorteuX does NOT use a traditional package manager for system installation. The system is composed of squashfs modules:
- `000-kernel.xzm` — Linux kernel + firmware
- `001-core.xzm` — Core system (glibc, coreutils, etc.)
- `002-gui.xzm` — GUI base (X11/Wayland, mesa, etc.)
- `003-<desktop>.xzm` — Desktop environment module

These are pre-built and included in the ISO. The installer simply extracts them to disk.

#### AUFS persistence

PorteuX uses AUFS (Another Union File System) to layer squashfs modules. Changes go to a writable overlay:
- `changes=/porteux` — boot parameter the installer writes: plain folder mode,
  continuous save, survives a crash. The param points at the BASE dir `/porteux`;
  PorteuX itself creates a `changes/` subdirectory inside it for the AUFS overlay.
  The installer therefore pre-seeds config into `/porteux/changes`
  (= `PORTEUX_CHANGES_DIR`) while the boot param uses `/porteux`
  (= `PORTEUX_PERSISTENCE_DIR`). These two MUST stay distinct.
- `changes=EXIT:/porteux` — upstream's LIVE-USB default: RAM buffer flushed to
  disk only at a clean shutdown. Wrong for a permanent install; the installer
  rewrites it.
- `baseonly norootcopy` — immutable mode (no persistence); upstream's `fresh` and
  `text-fresh` labels. The installer deliberately leaves these stateless.
- `copy2ram` — load all modules to RAM. **Orthogonal to persistence**: it must be
  combined with `changes=`, otherwise the session boots with no overlay at all
  (no user accounts, no /usr/local/bin helper — the stock "Copy To RAM" menu entry
  is exactly that trap).

#### Sysvinit (not systemd, runit, or dinit)

PorteuX uses traditional sysvinit with `/etc/rc.d/` scripts:
- Services controlled by `chmod +x /etc/rc.d/rc.<service>` (executable = enabled)
- Init scripts: `rc.S` (single-user), `rc.M` (multi-user), `rc.local` (custom)
- No `systemctl`, no `sv`, no `dinitctl`

#### User setup via first-boot script

Since PorteuX's `/etc/passwd` lives inside a read-only squashfs module, the installer creates a first-boot script (`/etc/rc.d/rc.porteux-setup`) that runs via `rc.local` and sets up user accounts in the writable AUFS layer.

The password hashes are not in it but in `/etc/.porteux-installer-accounts` (0600, `name:hash` lines). The script takes a name out once its password is set and deletes the file at the end; what failed is tried again at the next start, what is done is not (porteux#4). Without saved changes nothing of this is written: PorteuX would never read it. A new secret for the first start goes the same way, never into the script.

#### Slackware conventions

- Hostname: `/etc/HOSTNAME` (Slackware) + `/etc/hostname` (standard)
- Locale: `/etc/profile.d/lang.sh` (not `/etc/locale.conf`)
- Keymap: `/etc/rc.d/rc.keymap` (not `/etc/vconsole.conf`)
- Timezone: `/etc/localtime` symlink + `/etc/localtime-copied-from/.tz`
- Package management: `installpkg`, `removepkg`, `upgradepkg` (Slackware tools, NOT used during installation)

#### ISO download and extraction

The installer resolves the official PorteuX ISO for the selected desktop variant from the `porteux/porteux` GitHub release assets (matching `porteux-*-<variant>-*-x86_64.iso`), downloads it, mounts it, and copies all contents to the target partition. This is fundamentally different from other installers that download a base system and build upon it.

#### Boot directory structure on target

```
/boot/syslinux/vmlinuz      — Linux kernel
/boot/syslinux/initrd.zst   — Initial ramdisk (zstd compressed)
/boot/syslinux/porteux.cfg  — Syslinux configuration (single source for BIOS+EFI)
/EFI/BOOT/bootx64.efi       — EFI bootloader (syslinux; lowercase filename)
/porteux/base/              — RELEASE base modules from the ISO: 000-kernel,
                              001-core, 002-gui, 002-xtra, 003-<desktop>.
                              Auto-loaded. Only a new ISO replaces these.
/porteux/modules/           — Extra modules (installer drops 08-multilanguage and
                              wizard-selected optional modules here). ALSO
                              auto-loaded at every boot, in every persistence mode.
/porteux/optional/          — Parked modules: NOT auto-loaded, need `activate`
                              or the `load=` cheatcode.
/porteux/changes/           — Persistence overlay directory
/porteux/changes.dat        — the same on FAT32: ext4 (xfs for PorteuX 2.x) in a file
/porteux/porteux-update-modules — overlay-independent copy of the update helper
/porteux/porteux.cfg        — upstream global cheatcode file (applies to ALL boot
                              profiles; must not be deleted or the system won't boot)
```

The three module directories are documented in upstream `boot/docs/cheatcodes.txt`
(`baseonly` = "only the default modules found in /porteux/base"; `noload` "affects
all modules ... including /porteux/base and /porteux/modules"; `load=` reads
/porteux/optional). `PORTEUX_BASE_MODULES_DIR`, `PORTEUX_MODULES_DIR` and
`PORTEUX_OPTIONAL_DIR` in `lib/constants.sh` map 1:1 onto them — conflating base/
with modules/ is what made `--upgrade-base` fail with "is this a PorteuX install?".

### Checkpoints

`checkpoint_set "name"` creates a file in `$CHECKPOINT_DIR`. `checkpoint_reached "name"` checks for it. After mounting the target disk, checkpoints migrate to `${MOUNTPOINT}/tmp/porteux-installer-checkpoints/`.

Phases (12, `CHECKPOINTS[]` in `lib/constants.sh` == `INSTALL_PHASES[]` in
`tui/progress.sh`): preflight → disks → iso_download → iso_verify → iso_extract →
bootloader → persistence → optional_modules → system_config → users → umpc_quirks
→ finalize

### Two-phase disk operations

Identical to Void installer: `disk_plan_auto()` / `disk_plan_dualboot()` → `disk_execute_plan()` using sfdisk stdin scripts.

### Function `try`

`try "description" command args...` — on failure displays Retry/Shell/Continue/Log/Abort menu. Every command that can fail MUST go through `try`.

### gum TUI backend

Bundled in `data/gum.tar.gz`. Priority: gum > dialog > whiptail. Static binary, zero dependencies.

- `_extract_bundled_gum()` extracts to a new `mktemp -d` directory of this run, `remove_bundled_gum` deletes it on exit. Never a fixed path under `/tmp`: root would run what another user put there (void#47)
- It is called by the shell function `gum()`, `PATH` stays as it was: anybody can read the name of the directory, and in the chroot or once it is deleted that name is free, so a directory made under it would come first for every command

## Post-install updates (`scripts/porteux-update-modules.sh`)

PorteuX has no package manager for the system itself, so updates are module
swaps. The helper covers three scopes:

| Mode | Scope | Where it writes |
|---|---|---|
| default / `--download` | optional, date-stamped release assets (`05-devel`, `08-multilanguage`, `0050-multilib-lite`) | scans `/porteux/modules` AND `/porteux/optional`, replaces each module in place |
| `--upgrade-base` | full release bump (2.7 → 2.8): `000`–`003` + kernel/initrd + `EFI/BOOT` from a fresh ISO | `/porteux/base`, keeping `changes/`, `modules/`, `optional/` and the local `porteux.cfg`; old base backed up to `/porteux/.upgrade-backup-<stamp>` |
| `--fix-persistence` | rescue: re-adds `changes=`/`login=` to every non-`fresh` boot label in every `porteux.cfg` it finds; on FAT32 `changes=` names `/porteux/changes.dat` | rewrites the cfg files, `.bak-<stamp>` next to each (never installs an empty/label-less result) |

Base modules are NOT published as standalone release assets — they exist only
inside the ISO, which is why a version bump needs `--upgrade-base` and a ~1 GB
download (or `--iso` pointing at an already-mounted ISO/USB).

`--upgrade-base` refuses to run while the target base is loop-mounted (checked via
`losetup`), and while it cannot find the ESP that holds the second copy of the
kernel (`--esp <path>` names it, `--no-esp` says that there is only one copy). The two safe routes are (a) boot the installed system with `copy2ram`
**appended to the label that already carries `changes=/porteux`** — not the stock
"Copy To RAM" entry — or (b) boot another medium and point at the disk with
`--base-dir /mnt/<dev>/porteux/base`.

## Testing plan

### Unit tests (offline, no root, no hardware)

```bash
bash tests/test_config.sh        # Config save/load round-trip + validation
bash tests/test_upgrade_base.sh  # --upgrade-base: both copies of the kernel, rollback, nothing on other disks
bash tests/test_dualboot_partition.sh # Dual-boot: only the partition sfdisk created gets formatted (image file)
bash tests/test_preset_wizard.sh # Preset skip, way back, btrfs root, wait after sfdisk, gum commas
bash tests/test_resume.sh        # --resume: scan, finished and foreign systems, names after the disks have moved
bash tests/test_untouched.sh     # Looking at partitions of others writes nothing
bash tests/test_void47.sh        # From the list of void#47: disk labels, a lost terminal, no ping, ESP write errors, a root mounted before
bash tests/test_modules.sh       # An extra package that cannot be had is left out and said, it does not end the installation
bash tests/test_secrets.sh       # Presets: no password hashes unless asked for, readable for the owner only
bash tests/test_first_boot.sh    # The account made at the first start, also when the power goes out during it
bash tests/test_hibernation.sh   # Where the kernel looks for a hibernated session: our swap partition, or nowhere
bash tests/test_swap_file.sh     # Swap chosen in the wizard is on after the start: the file, and the partition next to another system
bash tests/e2e/accounts.sh       # The same account with the real useradd and chpasswd (Docker)
bash tests/e2e/look.sh           # ONLY in a test machine, as root: checksums of real filesystems after a look
bash tests/test_fat32.sh         # FAT32: changes in a file, mount options, --resume, partition type
bash tests/test_progress.sh      # When the disk may be partitioned, and when never
bash tests/test_resume_flow.sh   # --resume from the command line to the wizard
bash tests/test_second_run.sh    # A second installer next to a running one: refused, --help and --dry-run change nothing
bash tests/test_bootloader.sh    # The wizard's choices reach grub.cfg / porteux.cfg; --fix-persistence; checksum of the ISO
bash tests/test_efi_entry.sh     # An entry of PorteuX in the firmware, also when the medium has no efibootmgr
bash tests/test_bios.sh          # BIOS mode: MS-DOS table, the loader at the start of the disk, only the whole disk
bash tests/test_live_system.sh   # The disk the live system runs from is not written over
bash tests/test_gum_keys.sh      # Enter pressed before a gum window is there; terminal restored
bash tests/test_bundled_gum.sh   # Where gum is run from: a new directory in every run, PATH as it was, nothing left behind
bash tests/test_hardware.sh      # GPU database lookups (TODO)
bash tests/test_disk.sh          # Disk planning dry-run with sfdisk scripts (TODO)
bash tests/test_checkpoint.sh    # Checkpoint set/reached/clear/validate (TODO)
```

All unit tests use `DRY_RUN=1` and `NON_INTERACTIVE=1`. They must:
- Export `_PORTEUX_INSTALLER=1`
- Never require root or hardware
- Stub commands (`lsblk`, `mount`, `findmnt`, `blkid`), not installer functions

### Integration tests (VM, requires root)

These tests should be run in a QEMU/KVM or VirtualBox VM with networking:

#### Test 1: Full dry-run wizard
```bash
./install.sh --dry-run
# Verify: all 17 TUI screens render, config file is generated, no disk operations
```

#### Test 2: Config round-trip
```bash
./install.sh --configure                              # Generate config
cat /tmp/porteux-installer.conf                       # Verify all variables saved
./install.sh --install --config /tmp/porteux-installer.conf --dry-run  # Verify load
```

#### Test 3: Full installation on empty disk (QEMU)
```bash
# Host: create test VM
qemu-img create -f qcow2 test-porteux.qcow2 20G
qemu-system-x86_64 -m 4096 -smp 4 \
    -drive file=test-porteux.qcow2,format=qcow2 \
    -cdrom <any-live-iso>.iso \
    -bios /usr/share/ovmf/OVMF.fd \
    -enable-kvm -nic user

# Inside VM:
git clone https://github.com/szoniu/porteux.git && cd porteux
./install.sh
# Select: auto partition → /dev/vda → ext4 → kde → persistent → normal boot
# Verify: ISO downloads, extracts, bootloader installs, reboot works
```

#### Test 4: Installation on empty disk (BIOS mode)
```bash
# Same as Test 3 but without -bios OVMF (legacy BIOS)
# Verify: MS-DOS table, loader in the MBR, boots correctly (tests/test_bios.sh does it on an image file)
```

#### Test 5: Dual-boot with existing Linux
```bash
# Pre-install another Linux on /dev/vda1-vda2
# Run PorteuX installer with dual-boot scheme
# Verify: ESP reused, separate UEFI boot entry for PorteuX (no GRUB), both boot via firmware boot menu
```

#### Test 6: Resume after interruption
```bash
./install.sh
# Let it run through disk partitioning + ISO download
# Kill with Ctrl+C during ISO extraction
./install.sh --resume
# Verify: resumes from iso_extract, doesn't re-partition or re-download
```

#### Test 7: Persistence verification
```bash
# After full install, boot into PorteuX
# Create a file: touch /root/test-persistence
# Reboot
# Verify: /root/test-persistence still exists (persistence mode)
```

#### Test 8: Immutable mode verification
```bash
# Install with PERSISTENCE_MODE=none
# Boot, create file, reboot
# Verify: file is gone (immutable mode)
```

#### Test 9: Copy to RAM mode
```bash
# Install with BOOT_MODE=copy2ram
# Boot, verify system loads into RAM
# Remove boot media (or unmount)
# Verify: system still works
```

#### Test 10: Optional modules
```bash
# Install with ENABLE_DEVEL_MODULE=yes
# Verify: 05-devel.xzm present in /porteux/modules/ (auto-loading dir, no activate)
# Verify after reboot: gcc --version works out of the box
```

#### Test 11: NVIDIA module download
```bash
# Install on VM with NVIDIA GPU passthrough (or just test download)
# Select NVIDIA_MODULE=yes
# Verify: NVIDIA driver module downloaded to /porteux/modules/ (upstream ships it as nvidia-driver-current.zip → extracted to .xzm)
```

#### Test 12: User setup on first boot
```bash
# After install, boot into PorteuX
# Verify: root password changed from default "toor"
# Verify: user account exists with correct groups
# Verify: /etc/.porteux-setup-done marker exists
```

#### Test 13: SSH remote installation
```bash
# Boot Live ISO on target machine
# Configure SSH (see README)
# From remote machine: ssh root@<IP> and run installer
# Verify: entire wizard works over SSH, installation completes
```

#### Test 14: Preset save/load across machines
```bash
# Machine A: ./install.sh --configure → save preset
# Machine B: ./install.sh --config preset.conf --dry-run
# Verify: portable values loaded, hardware values re-detected
```

#### Test 15: All 8 desktop variants
```bash
# For each variant in {kde,xfce,lxqt,cinnamon,mate,gnome,lxde,cosmic}:
#   - Install with DESKTOP_VARIANT=<variant>
#   - Verify: correct ISO downloaded, boots to correct desktop
```

#### Test 16: FAT32 filesystem (USB portability)
```bash
# Install with FILESYSTEM=fat32 on a USB drive
# Boot from USB on different machines
# Verify: PorteuX boots, modules load correctly
```

### Edge cases to test

- Installer run without network → should fail at preflight with clear message
- Installer run as non-root → should fail at preflight
- Disk with existing partitions → cleanup_target_disk should handle
- Very small disk (< 4 GiB) → should reject at disk_select
- GitHub release asset redirect (302 → objects.githubusercontent.com) → curl -L should follow
- Interrupted ISO download → resume should re-download
- Invalid ISO (truncated) → iso_verify should catch (size check)
- gum binary missing → should fall back to dialog/whiptail/text

## SSH remote installation

PorteuX (Slackware-based) uses sysvinit, not runit. SSH setup differs from Void:

```bash
# On target machine (booted from PorteuX Live or any Live ISO):

# 1. Set root password
passwd root

# 2. Start sshd (PorteuX Live may have it pre-installed)
# If sshd is available:
chmod +x /etc/rc.d/rc.sshd    # Slackware: make executable = enable
/etc/rc.d/rc.sshd start

# If sshd is NOT available (e.g. running from another Live ISO):
# Install openssh for that distro, then start sshd

# 3. Allow root login (if not already)
sed -i 's/^#PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
/etc/rc.d/rc.sshd restart

# 4. Check IP
ip -4 addr show | grep inet

# 5. Verify
ss -tlnp | grep 22    # should show LISTEN
```

From remote machine:
```bash
ssh root@<IP>
git clone https://github.com/szoniu/porteux.git
cd porteux

# IMPORTANT: Always use tmux/screen to protect against SSH disconnection
tmux new -s install
./install.sh
```

If SSH connection drops:
```bash
ssh root@<IP>
tmux attach -t install
# Installation continues in background — nothing lost
```

Monitoring from second terminal:
```bash
ssh root@<IP>
tail -f /tmp/porteux-installer.log
```

## Known patterns and pitfalls

- **`mount` asks udev what is on a partition** (util-linux 2.42): right after `mkfs` on one that udev knew as empty it ended with "wrong fs type",
  12 times out of 12 on the medium of NixOS (02.01.2027, ext4 and xfs). So `disk_execute_plan` ends with `udevadm settle`.
- **The entry in the partition table is cut only after the filesystem has really become smaller** (void#47): `disk_plan_shrink` reads its size back after every resize, a failed action of the shrinking cannot be skipped (`DISK_CRITICAL`, `TRY_NO_CONTINUE=1` in `try`), and btrfs is told which device (`<devid>:<size>`), because a size alone is for its first one, which can be on another disk.
- **Only a partition of the chosen disk is shrunk** (`_partition_number`): `/dev/md2` and `vg-root2` end in a digit too, and partition 2 would be cut.
- **PorteuX 3.0 boots with GRUB, not syslinux**, and that GRUB reads only fat, ext2 and iso9660. The kernel, initrd and
  `grub.cfg` are copied to the ESP, otherwise a btrfs or xfs root ends at `grub>` (tested in a VM, 28.12.2026).
- **btrfs root has NO subvolumes, on purpose.** PorteuX's initrd (`find_data` in `finit`) mounts every partition without
  `subvol=` and looks for `/porteux/porteux.cfg` at its top level. Data inside `@` would install fine and never boot.
- **Preset skip stops at `screen_user_config`** when anything in `ACCOUNT_VARS` (`lib/constants.sh`) is empty, then goes
  to the summary. Going back from that screen ends the skip.
- **Back never lands on `screen_preset_save`** (`run_wizard`): "No" there returned to the summary and its errors. ESC alone
  is not enough — whiptail 0.52.24 ignores it. `dialog_yesno`: "No" is 1, ESC is 128 (gum) or 255 (dialog).
- **gum splits `--selected` on commas** — escape them as `\,`.
- **The wait for device nodes sits inside the `disk_execute_plan` loop, right after `sfdisk`**: `mkfs` is the next entry of
  the same list.
- `(( var++ ))` at var=0 returns exit 1 under `set -e` — always add `|| true`
- `lib/constants.sh` uses `: "${VAR:=default}"` instead of `readonly` so tests can override
- `lib/protection.sh` checks `$_PORTEUX_INSTALLER` — tests must export this
- **`dialog_text`, never `echo -e`**: `lsblk` writes the control characters of a label as `\x1b`, and `echo -e` made real ones of them. A disk could clear the screen above the question about ERASE
- **A failed `read` from `/dev/tty` is no answer**: the terminal is gone. A list was asked for ever, and a field took its default
- **`has_network` is a ping or port 443 of the server**, without curl and TLS: the clock is set later
- **A write error on the ESP stops the installation** (`_sync_esp`). It went on to the end and wrote `finalize`, after which `--resume` refuses, and the system did not start. musl says "I/O error", glibc "Input/output error"
- **`before_disks` runs after the questions about a finished system, right before `disk_execute_plan`**, never with `--resume` or in a dry run. A hook that wipes the disk did so before anybody had typed `ERASE`
- **A root mounted before the start:** the ESP is unmounted first, then `--make-rprivate`. Cut off with the ESP mounted, services of the live medium keep a copy of it for ever (measured with two namespaces)
- `config_save` uses `${VAR@Q}` (bash 4.4+), creates files with `umask 077`
- `config_load` sources only what `_config_plain_lines` lets through: known CONFIG_VARS whose VALUE is plain text as well
  (`'…'`, `$'…'`, `"…"` with nothing to expand, a plain word). One other line and nothing of the file is loaded. Checking
  the name alone ran `HOSTNAME=x$(…)` from a file anybody could have put in `/tmp` (porteux#8)
- **Plain text can still run later**, so `_config_values_fit` looks at the values too: bash works out `a[$(…)]` in
  `[[ x -le 0 ]]`, and `rc.porteux-setup`, `lang.sh` and `rc.keymap` are shell scripts root runs in the installed system. A new
  numeric variable goes on its list of sizes, one written into a script or on the kernel command line without quotes on the
  list of plain words, a new free-text one on the list of exceptions. `validate_config` asks the same function
- `--install` without `--config` takes `/tmp/porteux-installer.conf` only when it belongs to root or to whoever ran `sudo` or `doas`, and nobody
  else may write to it (`require_own_config`, decided 30.12.2026). One that is not there stops it, too. After `su` nobody knows who asked: `--config`
- **A preset has no password hashes unless asked for** (`preset_export <file> with-passwords`, decided 31.12.2026), and importing one without them drops those of the session: they belong to another user. `--install` with such a file asks for the account before the disk is touched (`require_account`)
- Files in lib/ are NEVER executed directly — always sourced
- **No chroot**: Unlike Void/Gentoo/Chimera installers, PorteuX never enters the installed system
- **ISO extraction, not package installation**: The system is pre-built; we just copy it
- **AUFS changes directory**: Must exist before first boot for persistence to work
- **First-boot user setup**: Users are created at first boot, not during installation, because `/etc/passwd` is read-only in the squashfs module
- **rc.local for automation**: PorteuX uses `/etc/rc.d/rc.local` for first-boot scripts (sysvinit)
- **GitHub release downloads**: ISO + module URLs are RESOLVED from the `porteux/porteux` GitHub release assets (`porteux_resolve_asset_url` in `iso.sh`), never hand-constructed — filenames embed per-variant app versions and date stamps (e.g. `porteux-2.6-current-lxqt-2.3.0-x86_64.iso`, `08-multilanguage-current-20260228.xzm`). Asset URLs redirect, so curl needs `-L`.
- **Persistence dir is split**: boot param uses `PORTEUX_PERSISTENCE_DIR` (`/porteux`); config is written to `PORTEUX_CHANGES_DIR` (`/porteux/changes`). Don't conflate them.
- **A PorteuX medium starts the PorteuX it finds on a disk, not itself** (the boot script searches all devices). Reinstalling then writes to the disk the live system runs from: the partition table was replaced, mkfs failed, nothing was left. `require_disk_not_live` stops before that; from `Copy To RAM` it works.
- **EFI is syslinux up to 2.9, GRUB since 3.0**: the 2.x ISO ships `EFI/BOOT/bootx64.efi` whose `syslinux.cfg` does `INCLUDE ../../boot/syslinux/porteux.cfg`; the ESP needs BOTH `/EFI/BOOT` and `/boot/syslinux`. All boot config lives in `porteux.cfg` (single source for BIOS + EFI). In 3.0 the GRUB inside `bootx64.efi` reads `boot/porteux/porteux.cfg` next to the kernel (`syslinux_source`), and `boot/grub/grub.cfg` is there for Ventoy; on a shared ESP it can belong to another system. `_apply_boot_config` writes to whichever of the three is there. Until 29.12.2026 the settings of the wizard reached neither: the system ran with upstream's `changes=EXIT:`, and a power cut lost everything since the start.
- **BIOS mode: the same partitions in an MS-DOS table, and the loader from the ISO in the MBR** (porteux#5). GRUB of 3.0
  (`boot/grub/core.img`) goes into the sectors after the first one, where GPT has its table; syslinux of 2.x sits only inside
  `boot/porteux-installer-for-linux.run`. The FAT partition holds the kernel as in UEFI mode, so `core.img` finds it whatever
  the root is, and the same disk also starts in UEFI mode. Only `auto`: the MBR of another system would be replaced
  (`bios_problem`, asked in preflight and by the wizard).
- **Non-base locales need a module**: base glibc only has `C`/`en_US`. Selecting any other locale (pl_PL, de_DE, en_GB...) auto-downloads `08-multilanguage` (glibc-i18n) into the auto-loading `/porteux/modules/` (see `modules_ensure_locale_support`).
- **Dual-boot root partition**: never guess the partition number after `sfdisk --append` (GPT gaps make `count+1` point at an existing partition) — detect the new device by diffing the partition table before/after (`sfdisk --dump`, not `lsblk`), then format. Anything other than exactly one new partition aborts (`_disk_resolve_appended_root`); there is no fallback to "the last one".
- **The table of that disk can be MS-DOS, also in UEFI mode**: `sfdisk` takes a GPT type there without an error and writes 0, "Empty", which is
  free space to Windows and to other installers. `disk_plan_dualboot` asks `_partition_table_of` first.
- **FAT32: the changes are in `/porteux/changes.dat`** (porteux#5), because `finit` refuses a folder there (`is_posix_filesystem`) and silently keeps everything in RAM. The file is mounted at `/porteux/changes` during the installation, so the later phases need not know. ext4 for 3.0, **xfs for 2.x**: aufs in the kernel of 2.9 refuses the top directory of an ext4 ("on a remote filesystem") and the start ends in a rescue shell.
- **FAT32 keeps no owners:** `cp -a` of the ISO fails (uid 1000), chmod is ignored without an error. The target is mounted with `umask=077`, and never on top of the mount of a PorteuX medium (uid 1000, open to all): a second mount gets the options of the first. In the installed system PorteuX itself mounts it `umask=0`, so any local user can change `changes.dat`; nothing can be done about that from here, the wizard says so.
- **FAT32 and `--resume`:** nothing says who has written a file there, so it asks, and refuses with `--non-interactive`. `changes.dat` is always made anew: a planted one could have links into the live system. `fsck.fat -a`, where there is one, runs before that mount: after a power cut the FAT really is damaged (measured).
- **What has to be known before the disk is erased belongs into `changes_file_problem`** (preflight): `--install` and a loaded preset never show the screen with the size.
- **`changes=` must land on EVERY persistent boot label, not just DEFAULT**: the
  overlay holds the entire installed configuration (accounts, sudoers/polkit,
  autologin, `/usr/local/bin/porteux-update-modules`). Upstream ships `changes=`
  on `graphical` only — `copy2ram` and `text` are bare. `_rewrite_boot_config`
  therefore strips unconditionally and re-adds `changes=`/`login=` on every label
  whose name does not match `/fresh/`. Booting a label without `changes=` looks
  like a broken install: root back at the stock `toor`, helper "command not
  found". `scripts/porteux-update-modules.sh --fix-persistence` repairs an
  install made by an older version of this installer.
- **The update helper is installed twice, on purpose**: `system_finalize` writes
  it to `${config_root}/usr/local/bin` (inside the overlay → only visible when the
  overlay is mounted) AND to `${target}/porteux/porteux-update-modules` (plain
  file on the media → reachable from any session, including a rescue live ISO).
  Anything the installer seeds into `config_root` shares the first limitation.
- **EFI mode has TWO copies of `porteux.cfg`**: the ESP one (what the firmware
  reads, via `INCLUDE ../../boot/syslinux/porteux.cfg`) and the one left on the
  data partition. `_bootloader_install_efi` updates both — a stale second copy
  reads like the install lost its persistence.
- **The medium of PorteuX 3.0 has no `efibootmgr`** (porteux#11, seen in a machine on 02.01.2027): without an entry of its own PorteuX
  next to another system was installed and never started. `data/efibootmgr.tar.gz` holds it with its libraries: files of the
  Slackware packages efibootmgr-18-x86_64-2 and efivar-20201015_cff88dd-x86_64-2, whose signatures were checked
  with the key `EC56 49DA 401E 22AB FA67 36EF 6A44 63C0 4010 2233`. Not downloaded during the installation: it would run as root unchecked.
  A missing entry goes to the list shown at the end, it is not an error: the loader of removable media is there.
- **An install has TWO copies of the kernel**: the installer copies the boot files (kernel, initrd, `porteux.cfg`) onto the
  ESP, and the computer boots THAT copy — the data partition's copy is only a fallback. Any tool that swaps the base must
  refresh both, or the machine boots an old kernel against a new base (no matching `/lib/modules`, i.e. dead).
  `--upgrade-base` therefore collects every medium **on the disk of that installation** (plus `--esp`) with a `vmlinuz` in
  `boot/porteux` or `boot/syslinux`, and refuses to run when it finds only one and there is an ESP to be expected. It used to
  take any `/mnt/*` with an `EFI/BOOT/bootx64.efi`: PorteuX mounts all disks, so that was the loader of another system too.
- **2.x upgraded to 3.0 keeps its syslinux** (`--upgrade-base`): the new kernel goes into `boot/syslinux`, and `EFI/BOOT` is
  replaced only when the ISO keeps its kernel in the same directory. The GRUB of 3.0 looks for `boot/porteux`.
- **`grep -oP` is GNU-only**: on a BSD/busybox grep it fails and yields an empty
  list, which reads as "the release has no assets". Post-install tooling that may
  run from a foreign live ISO uses `sed`-based extraction instead.
- **`[[ ... ]] && { ... }` as a function's last statement returns 1**: under
  `set -e` that aborts the caller. It bit `_ub_cleanup`, which runs right before
  the base-upgrade success banner — the base was swapped but the rollback
  instructions never printed. Always close such functions with `return 0`.

### Resume (`lib/resume.sh`, porteux#7)

- **`--resume` never partitions or formats** (`_KEEP_DISK` in `tui/progress.sh`): it mounts or stops with a message. A missing `disks` checkpoint, a failed mount and "nothing found" are reasons to stop, not to install anew.
- **A finished system is never overwritten silently.** `--install` looks at what it is about to erase (`_finished_systems`, also when nothing is mounted: at the end of an installation the target is unmounted before the last window) and wants ERASE typed; with `--non-interactive` it stops. A closed encrypted partition, LVM that is not active, a root that cannot be mounted and a disk that cannot be looked at count as "cannot be ruled out". A dual boot into free space asks only about a finished system. The wizard has asked already. The manual scheme formats nothing, so it does not touch a root that holds any file (`_refuse_used_root`, asked again once the partition is mounted). The mark of a finished system is a checkpoint in /tmp: a system used for a while may have lost it.
- **Partition names in the saved config are out of date after a reboot.** `rebase_on_found_partition` recomputes them from the partition the data was found on. On the same disk the number is the identity; an ESP or swap on another disk only by UUID (`ESP_UUID`/`SWAP_UUID` in the config, PorteuX has no fstab), otherwise stop.
- **The root partition is never guessed.** It used to be the first partition with the chosen filesystem, which can be somebody else's Linux. `_derive_esp_partition` looks for the ESP only.
- **Checkpoints in `/tmp` on a disk do not make an interrupted installation:** finished ones (`finalize`) are skipped, and only files owned by root count. The config is data, not code: `_is_plain_config` lets through `NAME='value'` lines only.
- **Another disk chosen in the wizard of `--resume` is a new installation** (`resume_abandon`); the old one stays as it is.
- **"Nothing found" may be said only after really looking everywhere:** no root, no `lsblk` or `blkid`, and a partition that cannot be mounted have messages of their own (`RESUME_PROBLEM`, code 3), because that one points to a new installation.
- **Looking at a partition of somebody else goes through `mount_untouched` … `release_untouched`, never `mount -o ro`** (void#56): a read-only mount replays the journal of ext4, xfs and btrfs, so it writes, and under a hibernated system that destroys its files. The device is read-only until it is unmounted; after Ctrl+C `cleanup` gives it back (`UNTOUCHED_LIST`). Only our own unfinished installation (`_is_resumable`) is mounted with its journal; `checkpoint_settle` puts the checkpoints in their place, because xfs keeps them in the journal for up to half a minute.
- **Without the journal one sees less than there is,** so "nothing is here" takes an empty journal as well (`journal_knows_more`): `--resume` asks about a partition that was not shut down properly before it says that nothing was found, and the manual scheme stops before mounting it.
- **xfs without its journal can be unreadable** (void#57): the directory with the checkpoints ends with an error in the middle of a change, which is not "there is none". So `checkpoint_set` calls `checkpoint_settle` every time, and when it cannot be opened all the same (`_is_half_written`), `--resume` asks whose partition it is and replays the journal only after a "yes".
- **`dialog_yesno` has three answers:** 0 yes, 1 no, anything above is Esc and means "back". Questions that destroy data stand on "No".
- **A swap partition takes a "yes"**, unless there is nothing on the disk but our root, ESP and swap (`_disk_is_ours`), and one known from the disk is not changed by a preset. "none" is never guessed: nothing in the system says it.
- **The power can go out during the first start, too:** `rc.porteux-setup` completes a half-made account (group, home, settings) and removes what `chpasswd` has left, a copy of `/etc/shadow` with the hashes and a lock. With the real tools: `tests/e2e/accounts.sh` (Docker).
- **PorteuX mounts every partition for writing at every start**, the live system and the installed one (`fstab()` in `finit` of the initrd; it asks for `nohd` and not for the documented `noauto`). Next to another system, or something nobody can look into, the installer puts `nohd from=UUID:<root>` into EVERY boot entry (`_leave_disks_alone_params`), only for releases with `boot/porteux/initrd.zst`. Then PorteuX lies under `/mnt/live/mnt/<dev>`, with a link to it in `/mnt` that it makes by itself, and `porteux-own-disks` in rc.local mounts the ESP where scripts look for it. Whoever looks for `/mnt/*` has to look there as well.
- **No swap file on FAT32, none without room for it** (`SWAP_FILE_RESERVE_MIB`), and sizes are plain numbers of MiB: `dd count=4G` fills the disk.
- **The swap file** is `/swapfile` on the partition of PorteuX; `/usr/local/sbin/porteux-swapfile` turns it on from rc.local, found by the UUID of the partition. Only with persistence.
- **Dual-boot makes no swap partition**, only the root. So the wizard does not offer one there and `validate_config` stops a preset that has it (`swap_partition_is_made`); an installation continued by `--resume` can have one already.
- **Hibernation:** `_hibernation_param` puts `resume=PARTUUID=` of our own swap partition into EVERY boot entry, or `noresume`. Without either elogind said `CanHibernate: yes`, the computer went off, started from zero and left the swap unusable (measured 01.01.2027, PorteuX 3.0, elogind 257). `finit` has no resume, the kernel itself reads the session before it starts, so only disks it waits for count (`TRAN` nvme, sata, ata, virtio); USB, cards and eMMC get `noresume`, which elogind reads. So does a swap partition that another system can be using (`_swap_is_only_ours`: auto scheme, nothing else on the disk): told to look there, the kernel wipes out a session it cannot use. `tests/test_hibernation.sh`
- **The swap partition** is turned on by PorteuX itself, from the list of disks that `nohd` leaves empty. Next to another system `/usr/local/sbin/porteux-swap-partition` does it from rc.local, only when `nohd` is in the boot line, and never when `blkid` calls it anything but `swap`: `swapon` writes over a hibernated session.
- **A temporary file that root writes under a name derived from another one (`$tmp.new`) needs a directory of its own** (`mktemp -d`): everybody sees the names in `/tmp` and can put a link there first.
- **The kernel of PorteuX has a driver called `ntfs`, and mount(8) asks only for `ntfs3`:** `mount_untouched` tries both, or Windows would be "unreadable".
- **No system found on a partition means there is none.** Every subvolume of a btrfs is searched (`_os_releases`). What cannot be read is in `UNREADABLE_PARTITIONS` and takes `ERASE`, like LUKS.
- The ISO is removed only after the `iso_extract` checkpoint is on the disk (`iso_cleanup`).
- Mounting is idempotent and stops when `MOUNTPOINT` holds the root of another disk. The exit trap unmounts only what this process has mounted (`_TARGET_MOUNTED`).
- **One installer at a time** (`take_lock` in `install.sh`, gentoo#28): `/run/porteux-installer.pid` holds the process number and is taken before the log or anything else is touched. A number left by `kill -9` stops nobody: only a living `install.sh` counts. The file is emptied, not removed: `flock` on it decides between two started in the same moment. `--help` and `--dry-run` need no lock; a dry run has a log of its own, `…-dry-run.log`.
- **`_gum_ask` is the only place that starts gum to ask something** (void#54): it switches off the translation of Enter into a line feed (`stty -icrnl`) and restores the terminal on every way out. A key is read in the main shell only by `_gum_read_key`, in a subshell: `read -s` interrupted by Ctrl-C puts back the terminal without echo, after the exit trap.

## How to add a new TUI screen

1. Create `tui/new_screen.sh` with a `screen_new_screen()` function
2. Add `source "${TUI_DIR}/new_screen.sh"` in `install.sh`
3. Add `screen_new_screen` to `register_wizard_screens` in `run_configuration_wizard()`
4. The screen must return `TUI_NEXT`/`TUI_BACK`/`TUI_ABORT`

## How to add a new configuration variable

1. Add the name to `CONFIG_VARS[]` in `lib/constants.sh`
2. Set the value in the appropriate TUI screen + `export`
3. Use it in the appropriate `lib/` module

## How to add a new installation phase

1. Add the checkpoint name to `CHECKPOINTS[]` in `lib/constants.sh`
2. Add an entry to `INSTALL_PHASES[]` in `tui/progress.sh`
3. Add logic to `_execute_phase()` in `tui/progress.sh`
4. The phase will automatically be skipped on resume if its checkpoint exists
