#!/bin/sh
# TEST ONLY, UNTESTED. Scripted Calamares install for a throwaway VM, so install tests need not drive the GUI.
#
#   sudo TEST_DISK_ERASE=yes ./run.sh /dev/vdb [bios|efi] [ext4|btrfs]
#   sudo ./run.sh --restore        put the ISO's own /etc/calamares back
#
# DESTROYS everything on the given disk. Refuses unless TEST_DISK_ERASE=yes, the disk is not the live medium and not
# mounted, and the disk is a virtual one (vd*, sd* with a QEMU/VirtIO model, or loop*). Run it inside the live session of
# a test VM, never on real hardware. Does not touch the GUI install path: it swaps /etc/calamares for a test config and
# puts the original back at the end.
set -eu
CAL=/etc/calamares; BAK=/etc/calamares.orig
HERE=$(cd "$(dirname "$0")" && pwd)
restore() { [ -d "$BAK" ] && { rm -rf "$CAL"; mv "$BAK" "$CAL"; echo "restored $CAL"; } || true; }
if [ "${1:-}" = "--restore" ]; then restore; exit 0; fi
DISK=${1:?usage: run.sh /dev/DISK [bios|efi] [ext4|btrfs]}; FW=${2:-bios}; FS=${3:-ext4}
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ "${TEST_DISK_ERASE:-}" = yes ] || { echo "refusing: set TEST_DISK_ERASE=yes to confirm that $DISK may be erased" >&2; exit 1; }
[ -b "$DISK" ] || { echo "$DISK is not a block device" >&2; exit 1; }
case "$FW" in bios|efi) ;; *) echo "firmware must be bios or efi" >&2; exit 1;; esac
case "$FS" in ext4|btrfs) ;; *) echo "fs must be ext4 or btrfs" >&2; exit 1;; esac
case "$(basename "$DISK")" in vd*|loop*|sd*) ;; *) echo "refusing $DISK: not a virtual-looking disk name" >&2; exit 1;; esac
if lsblk -no MOUNTPOINTS "$DISK" | grep -q .; then echo "refusing: $DISK or a partition on it is mounted" >&2; exit 1; fi
LIVE=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
case "$LIVE" in "$DISK"*) echo "refusing: $DISK holds the live medium" >&2; exit 1;; esac
if [ "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" != "QEMU" ] && [ "${TEST_NOT_QEMU_OK:-}" != yes ]; then
  echo "refusing: this does not look like a QEMU VM (set TEST_NOT_QEMU_OK=yes only for another throwaway VM)" >&2; exit 1; fi
[ "$FW" = efi ] && [ ! -d /sys/firmware/efi ] && { echo "efi requested but the live system booted in BIOS mode" >&2; exit 1; } || true

echo "== partitioning $DISK ($FW, $FS)"
wipefs -a "$DISK" >/dev/null
if [ "$FW" = efi ]; then
  sgdisk -Z "$DISK" >/dev/null; sgdisk -n1:0:+512M -t1:ef00 -n2:0:0 -t2:8300 "$DISK" >/dev/null
else
  parted -s "$DISK" mklabel msdos mkpart primary 1MiB 100% set 1 boot on
fi
partprobe "$DISK"; sleep 2; udevadm settle
P=$DISK; case "$DISK" in *[0-9]) P="${DISK}p";; esac
if [ "$FW" = efi ]; then EFIP=${P}1; ROOTP=${P}2; mkfs.fat -F32 -n EFI "$EFIP" >/dev/null; else ROOTP=${P}1; fi
if [ "$FS" = btrfs ]; then mkfs.btrfs -f "$ROOTP" >/dev/null; else mkfs.ext4 -F -q "$ROOTP"; fi
uuid() { blkid -s UUID -o value "$1"; }

# the partitions list Calamares' mount, fstab and bootloader modules read from globalstorage
python3 - "$DISK" "$FW" "$FS" "$ROOTP" "${EFIP:-}" "$(uuid "$ROOTP")" "$( [ -n "${EFIP:-}" ] && uuid "$EFIP" || true)" <<'PY'
import json, sys
disk, fw, fs, root, efi, ruuid, euuid = sys.argv[1:8]
parts = [{"device": root, "mountPoint": "/", "fs": fs, "uuid": ruuid, "claimed": True, "features": {}}]
if efi: parts.append({"device": efi, "mountPoint": "/boot/efi", "fs": "fat32", "uuid": euuid, "claimed": True, "features": {}})
json.dump({"disk": disk, "firmware": fw, "partitions": parts}, open("/tmp/mslm-unattended.json", "w"), indent=1)
PY

echo "== swapping in the test config (original kept at $BAK)"
[ -d "$BAK" ] || cp -a "$CAL" "$BAK"
trap 'restore' EXIT
cp "$HERE/settings.conf" "$CAL/settings.conf"
cp "$HERE"/modules/*.conf "$CAL/modules/"
mkdir -p "$CAL/modules/mslmpreset"; cp "$HERE"/modules/mslmpreset/* "$CAL/modules/mslmpreset/"

echo "== running calamares (log: /tmp/mslm-unattended.log)"
rc=0
QT_QPA_PLATFORM=${QT_QPA_PLATFORM:-offscreen} calamares -d >/tmp/mslm-unattended.log 2>&1 || rc=$?
echo "calamares exit code: $rc"
tail -n 25 /tmp/mslm-unattended.log
[ "$rc" = 0 ] && echo "MSLM-TEST: install finished, check the log for job errors" || echo "MSLM-TEST: install FAILED"
exit "$rc"
