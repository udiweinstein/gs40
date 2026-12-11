#!/bin/sh
# Runs after the root filesystem is assembled, before it is packed.
set -u
set -e

# Mount point for the KEGS data partition (3rd partition, FAT)
mkdir -p "${TARGET_DIR}/kegs"
grep -q '[[:space:]]/kegs[[:space:]]' "${TARGET_DIR}/etc/fstab" || \
	echo '/dev/mmcblk0p3	/kegs	vfat	rw,noatime,flush,umask=000,nofail	0	0' \
		>> "${TARGET_DIR}/etc/fstab"

# The program was called sdlkegs before GS40: an older build of this
#  work folder may still have it in the target
rm -f "${TARGET_DIR}/usr/bin/sdlkegs"

# Start KEGS on the HDMI screen (tty1) instead of a login prompt, and
# restart it if it ever quits.  The serial port keeps its login prompt
# for debugging.
sed -i '/^tty1::/d' "${TARGET_DIR}/etc/inittab"
sed -i '/GENERIC_SERIAL/a\
tty1::respawn:/usr/bin/kegs-start' "${TARGET_DIR}/etc/inittab"

# Which generation of image this is (buildroot/IMAGE_GEN).  A gs40 from a
#  GitHub release says which generation it needs; F4 > Software Update
#  only installs it when this one is new enough (see README.md)
cp "$(dirname "$0")/../../IMAGE_GEN" "${TARGET_DIR}/etc/gs40-image-gen"

# The Pi has no battery clock: F4 > Software Update never sets the clock
#  earlier than this (HTTPS certificates need a plausible date)
date -u '+%Y-%m-%d %H:%M:%S' > "${TARGET_DIR}/etc/gs40-build-date"

# Mount point for the USB drive (F4 > Disk Configuration > USB drive)
mkdir -p "${TARGET_DIR}/media/usb"
