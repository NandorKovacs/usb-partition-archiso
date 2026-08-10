#!/usr/bin/env bash
#
# update-archiso-partition.sh
#
# Re-flash the bootable Arch ISO that lives on the SECOND partition of a USB
# stick (a file-copy / UEFI setup), while leaving the first partition and the
# partition table completely untouched.
#
# Your layout (detected 2026-08):
#   /dev/sda   28.7G  removable USB, MBR (dos) label, disk id 0x962fa445
#   ├─sda1     25.7G  vfat   -> your data partition (NEVER TOUCHED)
#   └─sda2      3.0G  vfat   -> extracted Arch ISO, boots via UEFI
#                             (EFI/BOOT/BOOTx64.EFI = systemd-boot)
#
# How it stays bootable:
#   - We only ever write INSIDE the sda2 filesystem. The MBR, the partition
#     table, and sda1 are never opened, so sda1 stays a usable USB partition
#     and the firmware keeps seeing sda2 as an EFI-bootable FAT volume.
#   - UEFI firmware boots sda2 by finding EFI/BOOT/BOOTx64.EFI on it. No active
#     "boot" flag is needed (your current stick has none) -- copying the new
#     ISO's EFI/BOOT/* reproduces it automatically.
#   - archiso's initramfs finds its root image (airootfs.sfs) via the kernel
#     cmdline. The stock ISO uses `archisosearchuuid=<iso9660-uuid>`, which does
#     NOT match a FAT partition and only works by a fragile fallback scan. Per
#     the Arch Wiki "manual formatting" method, we pin it to this partition with
#     `archisodevice=/dev/disk/by-uuid/<sda2 FAT UUID>`. The FAT UUID is stable
#     (we wipe files, never reformat), so this keeps working every release.
#
# Usage:
#   sudo ./update-archiso-partition.sh /path/to/archlinux-YYYY.MM.DD-x86_64.iso
#
# Options:
#   --partuuid <PARTUUID>  Target partition by PARTUUID (default: 962fa445-02)
#   --device <PARTITION>   Target partition explicitly, e.g. /dev/sda2
#                          (overrides --partuuid; still safety-checked)
#   --set-label            Also set sda2's FAT label to the ISO label (cosmetic)
#   --verify               Verify airootfs checksum on the ISO before copying
#   --yes                  Skip the interactive confirmation (for automation)
#   -h, --help             Show this help
#
set -euo pipefail

# ---- defaults -------------------------------------------------------------
DEFAULT_PARTUUID="962fa445-02"   # sda2 on your stick; stable across sdX renames
TARGET_PARTUUID="$DEFAULT_PARTUUID"
TARGET_DEVICE=""
ISO=""
DO_LABEL=0
DO_VERIFY=0
ASSUME_YES=0

# ---- pretty output --------------------------------------------------------
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_blu=$'\033[34m'; c_rst=$'\033[0m'
info()  { printf '%s==>%s %s\n'  "$c_blu" "$c_rst" "$*"; }
ok()    { printf '%s ok%s %s\n'  "$c_grn" "$c_rst" "$*"; }
warn()  { printf '%swarn%s %s\n' "$c_yel" "$c_rst" "$*" >&2; }
die()   { printf '%sERROR%s %s\n' "$c_red" "$c_rst" "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed 's/^#\{0,1\} \{0,1\}//; $d'; exit 0; }

# ---- arg parsing ----------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --partuuid) TARGET_PARTUUID="${2:?}"; shift 2 ;;
        --device)   TARGET_DEVICE="${2:?}";   shift 2 ;;
        --set-label) DO_LABEL=1; shift ;;
        --verify)    DO_VERIFY=1; shift ;;
        --yes|-y)    ASSUME_YES=1; shift ;;
        -h|--help)   usage ;;
        -*)          die "unknown option: $1" ;;
        *)           if [[ -z "$ISO" ]]; then ISO="$1"; else die "unexpected arg: $1"; fi; shift ;;
    esac
done

[[ -n "$ISO" ]] || die "no ISO given. Usage: sudo $0 /path/to/archlinux-*.iso"
[[ -f "$ISO" ]] || die "ISO not found: $ISO"

# ---- must be root ---------------------------------------------------------
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    info "re-running with sudo ..."
    reexec=(--partuuid "$TARGET_PARTUUID")
    [[ -n "$TARGET_DEVICE" ]] && reexec+=(--device "$TARGET_DEVICE")
    [[ $DO_LABEL   -eq 1 ]] && reexec+=(--set-label)
    [[ $DO_VERIFY  -eq 1 ]] && reexec+=(--verify)
    [[ $ASSUME_YES -eq 1 ]] && reexec+=(--yes)
    exec sudo -- "$0" "${reexec[@]}" "$ISO"
fi

# ---- tools present? -------------------------------------------------------
for t in blkid lsblk findmnt blockdev udevadm mount umount; do
    command -v "$t" >/dev/null || die "required tool missing: $t"
done
COPY="cp"; command -v rsync >/dev/null && COPY="rsync"

# ---- resolve the target partition -----------------------------------------
if [[ -n "$TARGET_DEVICE" ]]; then
    DEV="$TARGET_DEVICE"
    [[ -b "$DEV" ]] || die "not a block device: $DEV"
else
    info "resolving partition by PARTUUID=$TARGET_PARTUUID ..."
    DEV="$(blkid -t "PARTUUID=$TARGET_PARTUUID" -o device 2>/dev/null | head -n1 || true)"
    [[ -n "$DEV" && -b "$DEV" ]] || die "no partition with PARTUUID=$TARGET_PARTUUID found. \
Plug in the stick, or pass --device /dev/sdXN."
fi
DEV="$(readlink -f "$DEV")"
KDEV="$(basename "$DEV")"

# ---- SAFETY GATE ----------------------------------------------------------
# 1) must be a partition, not a whole disk
[[ -e "/sys/class/block/$KDEV/partition" ]] || die "$DEV is not a partition (refusing whole disk)."

# 2) find parent disk and require it to be REMOVABLE
PARENT="$(lsblk -no pkname "$DEV" | head -n1)"
[[ -n "$PARENT" ]] || die "cannot determine parent disk of $DEV"
REMOVABLE="$(cat "/sys/block/$PARENT/removable" 2>/dev/null || echo 0)"
[[ "$REMOVABLE" == "1" ]] || die "parent disk /dev/$PARENT is not removable. Refusing."

# 3) parent must NOT be the disk that holds the running system's root fs
ROOT_SRC="$(findmnt -no SOURCE / || true)"
ROOT_DISK="$(lsblk -no pkname "$ROOT_SRC" 2>/dev/null | head -n1 || true)"
[[ -n "$ROOT_DISK" && "$ROOT_DISK" == "$PARENT" ]] && die "$DEV is on your system disk. Refusing."

# 4) current fs type sanity (expect vfat; warn otherwise)
FSTYPE="$(blkid -s TYPE -o value "$DEV" || true)"
[[ "$FSTYPE" == "vfat" ]] || warn "target $DEV fstype is '${FSTYPE:-none}', expected 'vfat'."

# ---- show what we're about to overwrite & confirm -------------------------
echo
info "Target partition to be re-flashed:"
lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTUUID,MOUNTPOINT,RM,TRAN "/dev/$PARENT"
echo
printf '  ISO         : %s\n' "$ISO"
printf '  Write to    : %s  (PARTUUID=%s, parent /dev/%s, removable=%s)\n' \
       "$DEV" "$(blkid -s PARTUUID -o value "$DEV")" "$PARENT" "$REMOVABLE"
printf '  Untouched   : the partition table, the MBR, and every other partition on /dev/%s\n' "$PARENT"
echo
if [[ $ASSUME_YES -ne 1 ]]; then
    read -r -p "Type YES to wipe and re-flash $DEV: " ans
    [[ "$ans" == "YES" ]] || die "aborted by user."
fi

# ---- mount points & cleanup trap ------------------------------------------
ISO_MNT="$(mktemp -d /tmp/archiso-src.XXXXXX)"
USB_MNT="$(mktemp -d /tmp/archiso-usb.XXXXXX)"
cleanup() {
    set +e
    mountpoint -q "$USB_MNT" && { sync; umount "$USB_MNT"; }
    mountpoint -q "$ISO_MNT" && umount "$ISO_MNT"
    rmdir "$USB_MNT" "$ISO_MNT" 2>/dev/null
}
trap cleanup EXIT

# ---- mount & validate the ISO ---------------------------------------------
info "mounting ISO (read-only) ..."
mount -o ro,loop "$ISO" "$ISO_MNT" || die "could not mount ISO."

[[ -f "$ISO_MNT/EFI/BOOT/BOOTx64.EFI" ]] || die "ISO has no EFI/BOOT/BOOTx64.EFI -- not a UEFI archiso?"
SFS="$(find "$ISO_MNT/arch" -name airootfs.sfs -type f 2>/dev/null | head -n1 || true)"
[[ -n "$SFS" ]] || die "ISO has no arch/**/airootfs.sfs -- not an archiso?"
ISO_VER="$(cat "$ISO_MNT/arch/version" 2>/dev/null || echo unknown)"
ISO_LABEL="$(blkid -s LABEL -o value "$ISO" 2>/dev/null || true)"   # e.g. ARCH_202509
ok "ISO looks like archiso $ISO_VER (label='${ISO_LABEL:-?}')"

# ---- capacity & FAT32 limit checks ----------------------------------------
ISO_BYTES="$(du -sb "$ISO_MNT" | cut -f1)"
PART_BYTES="$(blockdev --getsize64 "$DEV")"
info "content $((ISO_BYTES/1024/1024)) MiB  ->  partition $((PART_BYTES/1024/1024)) MiB"
(( ISO_BYTES < PART_BYTES * 98 / 100 )) || die "ISO content does not fit in the partition (with margin)."

BIG="$(find "$ISO_MNT" -type f -printf '%s %p\n' | awk '$1>=4294967296 {print $2}' | head -n1 || true)"
[[ -z "$BIG" ]] || die "FAT32 cannot store files >=4GiB; offending file: $BIG"

# ---- optional: verify airootfs checksum on the ISO ------------------------
if [[ $DO_VERIFY -eq 1 ]]; then
    SUM="$(dirname "$SFS")/airootfs.sha512"
    if [[ -f "$SUM" ]]; then
        info "verifying airootfs.sfs (sha512) ..."
        ( cd "$(dirname "$SFS")" && sha512sum -c "$(basename "$SUM")" ) || die "ISO checksum FAILED."
        ok "ISO checksum verified."
    else
        warn "no airootfs.sha512 in ISO; skipping verification."
    fi
fi

# ---- unmount the target partition if it's mounted anywhere ----------------
info "ensuring $DEV is not mounted ..."
while read -r mp; do
    [[ -n "$mp" ]] && { info "  unmounting $mp"; umount "$mp"; }
done < <(findmnt -rno TARGET -S "$DEV" || true)

# ---- mount target & wipe its contents (UUID preserved, no reformat) -------
info "mounting target $DEV ..."
mount "$DEV" "$USB_MNT" || die "could not mount $DEV"

# read the LIVE FAT UUID now that it's mounted/known
USB_UUID="$(blkid -s UUID -o value "$DEV")"
[[ -n "$USB_UUID" ]] || die "could not read FAT UUID of $DEV"

info "wiping old contents of $DEV (filesystem & UUID $USB_UUID kept) ..."
find "$USB_MNT" -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# ---- copy the new ISO tree onto the partition -----------------------------
info "copying ISO -> $DEV (this takes a while) ..."
if [[ "$COPY" == "rsync" ]]; then
    rsync -rt --no-owner --no-group --no-perms --info=progress2 "$ISO_MNT"/ "$USB_MNT"/
else
    cp -r "$ISO_MNT"/. "$USB_MNT"/
fi
sync
ok "files copied."

# ---- pin archiso discovery to THIS partition (Arch Wiki manual method) ----
# Replace fragile `archisosearchuuid=` / `archisosearchfilename=` / stock
# `archisodevice=` with a deterministic device pin by FAT UUID.
PIN="archisodevice=/dev/disk/by-uuid/${USB_UUID}"
info "pinning boot config -> ${PIN}"
patched=0
while IFS= read -r -d '' cfg; do
    sed -Ei \
        -e "s#archisosearchuuid=[^[:space:]\"']+#${PIN}#g" \
        -e "s#archisosearchfilename=[^[:space:]\"']+#${PIN}#g" \
        -e "s#archisodevice=(UUID=)?[^[:space:]\"']+#${PIN}#g" \
        "$cfg"
    # collapse an accidental double pin on the same line, if any
    sed -Ei "s#(${PIN}) +${PIN}#\1#g" "$cfg"
    patched=$((patched+1))
done < <(find "$USB_MNT/loader/entries" -name '*.conf' -print0 2>/dev/null; \
         find "$USB_MNT" -name 'grub.cfg' -print0 2>/dev/null)
ok "patched $patched boot config file(s)."

# show the resulting UEFI boot options so you can eyeball them
if compgen -G "$USB_MNT/loader/entries/*.conf" >/dev/null; then
    echo "----- loader/entries options -----"
    grep -h -E '^\s*options' "$USB_MNT"/loader/entries/*.conf || true
    echo "----------------------------------"
fi

# ---- optional cosmetic FAT label -----------------------------------------
if [[ $DO_LABEL -eq 1 && -n "$ISO_LABEL" ]]; then
    if command -v fatlabel >/dev/null; then
        info "setting FAT label -> ${ISO_LABEL}"
        sync; umount "$USB_MNT"
        fatlabel "$DEV" "$ISO_LABEL" || warn "fatlabel failed (non-fatal)."
        mount "$DEV" "$USB_MNT"
    else
        warn "fatlabel not installed; skipping --set-label."
    fi
fi

# ---- done -----------------------------------------------------------------
sync
info "flushing ..."
# cleanup trap will umount both
echo
ok "Done. $DEV now holds Arch $ISO_VER and boots via UEFI (EFI/BOOT/BOOTx64.EFI)."
ok "Root image is pinned via ${PIN}."
info "sda1 and the partition table were not touched. Safe to remove the stick."
