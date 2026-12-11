# KEGS for Raspberry Pi 4 – boots straight into the emulator

This directory is a [Buildroot](https://buildroot.org) external tree.  It
builds a small Linux system for the Raspberry Pi 4 that does one thing:
start KEGS full screen on HDMI a few seconds after power-on.  No desktop,
no X11, no PulseAudio, no login.

* **Display:** SDL2 on KMS/DRM (Mesa v3d driver).
* **Sound:** SDL2 → ALSA, HDMI by default, the 3.5 mm jack optionally.
* **Keyboard/mouse:** any USB keyboard and mouse.
* **Root filesystem is read-only**, so cutting the power can't damage the
  system.  Only the KEGS partition is ever written.

## SD card layout

| # | Label | Type | Contents |
|---|-------|------|----------|
| 1 | BOOT  | FAT  | Pi firmware, kernel, `config.txt` |
| 2 | –     | ext4 | the system (read-only) |
| 3 | KEGS  | FAT  | your ROM, `config.kegs`, `disks/` – edit it from your Mac |

## Getting the image

**From GitHub (easiest):** push a tag named `pi-v…`:

    git tag pi-v2 && git push origin pi-v2

After about 1½ hours the image appears under *Releases*.

**Building it yourself** needs Linux (on a Mac use a Debian/Ubuntu VM or
Docker container) and about 15 GB of disk:

    git clone -b 2026.02.3 https://github.com/buildroot/buildroot.git br
    make -C br O=$PWD/out BR2_EXTERNAL=$PWD/kegs/buildroot kegs_rpi4_defconfig
    make -C out
    # result: out/images/sdcard.img

## Using it

1. Write the image to a micro-SD card (Raspberry Pi Imager → *Use custom*,
   or balenaEtcher).
2. Put the card back in the Mac.  On the **KEGS** volume copy your IIgs ROM
   file as `ROM` (or `ROM.01` / `ROM.03`) and your disk images into
   `disks/`.
3. Boot the Pi.  Use **F4** for the KEGS menu (insert disks, settings) and
   **F10** for a quick disk swap.

Optional `kegs.env` on the KEGS volume (one `KEY=value` per line):

    AUDIO=Headphones        # 3.5 mm jack (default auto: HDMI if the screen takes sound)
    KEGS_ARGS=-audio 0      # extra command line options for KEGS
    SDL_VIDEO_KMSDRM_DEVICE_INDEX=1   # any SDL_* variable is passed on

If KEGS quits it is restarted automatically.  Nothing is shown on the
screen while it starts, except a message when there is no ROM file.
KEGS saves its IIgs start-up screen to `.kegs-splash` on the KEGS
partition; from the next power-on it is shown as soon as Linux starts
(`kegs-splash`, run by `/etc/init.d/S00kegs-splash`).  The wired network
gets its address in the background, so start-up never waits for it.  Its output goes to
`kegs.log` on the KEGS partition, and `boot-log.txt` there has the kernel
messages and display status of the last start.  For debugging there is a root login (no password) on
the serial port (GPIO 14/15, 115200 baud).

## USB drive

Plug a USB stick or disk into the Pi, then **F4 > Disk Configuration >
USB drive** and press Enter: its first partition (FAT, exFAT, NTFS or
ext4) is mounted on `/media/usb`.  Press Enter again before unplugging.
To copy files with a program like YANC: in Disk Config pick a free slot,
go to `/media/usb` (TAB edits the path) and press Cmd-Enter, which mounts
the folder as a ProDOS volume (DynaPro, up to 32 MB).  Files copied to
that volume appear on the USB drive as normal files.

## Updating from the F4 menu

**F4 > Software Update** looks at the newest GitHub release of this
repository (`.../releases/latest/download/gs40-update.txt`):

* **Check for updates** compares its `VERSION` with the running one.
* **Install update** downloads `gs40-pi4-aarch64`, checks its SHA-256 and
  saves it as `update/gs40` on the KEGS partition.  `kegs-start` runs that
  one instead of `/usr/bin/gs40`; if it fails right away it is renamed
  `gs40.bad` and the one in the image is used again.
* **Restart GS40** quits and lets init start it again (settings not saved
  to `config.kegs` are lost).  **Use SD image version** deletes the
  downloaded gs40 (then restart).

Only the emulator is updated this way.  When the new gs40 needs something
that is in the image itself (libraries, `kegs-start`, `kegs-net`, kernel,
the curl/TLS setup), raise the number in `buildroot/IMAGE_GEN` **before**
tagging the release.  Cards with an older number then show "needs a NEW SD
IMAGE" and must be re-written; cards with the same number just download
the emulator.  The release assets are made by `.github/workflows/pi-image.yml`
(tag `pi-v*`); `releases/latest` must be a release made by it.

## Files

* `configs/kegs_rpi4_defconfig` – the Buildroot configuration
* `package/kegs/` – builds `gs40` from this repository's `src/`
* `board/rpi4/` – `config.txt`, kernel command line, partition layout,
  start-up script (`rootfs-overlay/usr/bin/kegs-start`)

## Building on a Mac (fast rebuilds)

Install [OrbStack](https://orbstack.dev) (or Docker Desktop) once and turn
off its "Start at login".  Then, from the repository folder:

    ./buildroot/build-on-mac.sh

The first build takes about 30-45 minutes; after a KEGS change only KEGS
is rebuilt (1-2 minutes).  The image is written to
`sdcard/gs40-pi4-sdcard.img`.  The script starts OrbStack if needed and
quits it again at the end.  `./buildroot/build-on-mac.sh clean` deletes
the build files (~15-20 GB).
