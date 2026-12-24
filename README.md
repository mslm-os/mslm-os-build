# mslm-os-build

The ISO build for [MSLM OS](https://github.com/mslm-os/MSLM-OS), run in the open.

This repository is a copy of the project's build repository (`muslim-os`, private) so that the ISO build and the
QEMU test tours can run in public GitHub Actions, where the minutes are free. Nothing here is the source of the
system: the source is [`mslm-os/MSLM-OS`](https://github.com/mslm-os/MSLM-OS) (GPL-3.0), and `muslim-build.sh`
clones it at the pinned commit in `MSLM_COMMIT`.

## What is in here

| Path | What it is |
| --- | --- |
| `muslim-build.sh` | The whole build: archiso profile, packages, Calamares, the MSLM packages, the modules, the look. |
| `awwab/` | The Awwab module (manifest, page, icon), copied into the image as `/usr/share/mslm/modules/awwab`. |
| `legacy/rafiq/` | The retired Rafiq page, kept for reference only. It is **not** installed: no build step copies it. |
| `mslm-*.tar.xz`, `mslm-*.jpg` | Branding, the 12 themes, the wallpaper sources. |
| `scripts/ui_tour.py` | Boots an ISO under QEMU and captures real screenshots of the live session. |
| `.github/workflows/` | `build-iso` and the test workflows. |

## What a build produces

A ~2.0 GB live ISO, published as a **draft** release in this repository. A draft is not public: someone has to
review it and publish it by hand. The workflow refuses to upload an image over the 2 GiB release-asset cap.

## Secrets

`MSLM_REPO_TOKEN` is a read-only deploy key for `abdalhadymahmoud9-crypto/mslm-os`, which is private. A workflow's
own token cannot read another private repository, so the build needs its own credential. It reads nothing else.

## Licence

GPL-3.0, the same as MSLM OS. See the `LICENSE` in [`mslm-os/MSLM-OS`](https://github.com/mslm-os/MSLM-OS).
