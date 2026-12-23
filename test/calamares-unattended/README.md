# Scripted Calamares install (TEST ONLY, UNTESTED)

**DRAFT. NOT TESTED.** Never run on an ISO or in a VM. Not shipped, not used by the build, not used by `install.yml` (that workflow is untouched). For a throwaway QEMU VM only.

Goal: an install test that does not drive the Calamares GUI (the Dec 4 install test failed in the harness, on the Location page, not in the installer).

## Use (inside the live session of a test VM, as root)
```
sudo TEST_DISK_ERASE=yes ./run.sh /dev/vdb bios ext4     # or: efi btrfs
sudo ./run.sh --restore                                   # put the ISO's own /etc/calamares back
```
`run.sh` erases the disk you name. It refuses unless `TEST_DISK_ERASE=yes`, the disk is not mounted and not the live medium, the name looks virtual, and DMI says QEMU (`TEST_NOT_QEMU_OK=yes` overrides that last check for another throwaway VM). It partitions and formats the disk, writes `/tmp/mslm-unattended.json`, swaps in this test config (original saved as `/etc/calamares.orig`, put back when it exits), runs `calamares -d` with `QT_QPA_PLATFORM=offscreen`, and prints the log tail. Log: `/tmp/mslm-unattended.log`.

## What it replaces, and what it does not test
Calamares' own `partition`, `users`, `locale`, `keyboard` and `summary` pages cannot be fed from a config file: their jobs are built by the GUI pages. So this config skips them and does their work another way:

| GUI page | Replaced by |
| --- | --- |
| partition | `run.sh` (sgdisk or parted, mkfs) and `mslmpreset`, which fills `partitions`, `bootLoader` or `efiSystemPartition` and `localeConf` in globalstorage; the real `mount` module then mounts |
| users | `shellprocess-testuser.conf`: throwaway user `mslmtest`, password `mslmtest` (public on purpose, test VMs only) |
| locale, keyboard | `shellprocess-testbase.conf`: hostname `mslm-test`, Africa/Cairo, en_US and ar_EG locales, keymap us |

Everything else is the ISO's own exec sequence: unpackfs, the mslm fix and security steps, fstab, localecfg, snapshots, displaymanager, networkcfg, hwclock, services-systemd, mkinit, initcpio, bootloader, umount. So it exercises unpack, the mslm shell steps, fstab, initramfs and the bootloader. It does **not** test the real partition page, the users page, the locale/keyboard pages or any GUI.

## Assumptions not checked against the Calamares in the ISO
- The globalstorage key names and partition fields (`device`, `mountPoint`, `fs`, `uuid`, `claimed`, `features`; `bootLoader.installPath`; `efiSystemPartition`; `localeConf`) come from reading the Calamares fstab, bootloader and mount module sources on GitHub (master), not from the version in the ISO.
- That an exec-only sequence starts at once with no GUI page, and that `QT_QPA_PLATFORM=offscreen` runs without a display.
- That the `mount` module accepts the partition list as written (`fat32` for the EFI partition).
- That swapping `/etc/calamares` is how this Calamares build finds its config.
- The ISO's btrfs subvolume layout (`mount.conf` in mslm-os) is not used: btrfs here is a plain filesystem, no `@` subvolumes.
Any of these can fail on the first run. Treat the first run as debugging the test config, not as an install result.
