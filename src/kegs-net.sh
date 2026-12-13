#!/bin/sh
# kegs-net: network helper for KEGS on Linux (Raspberry Pi).
#
# KEGS's F4 "Network Configuration" menu runs this in the background and
# reads the results from files in /tmp/kegs-net, so the emulator never
# waits for the network.  It works on:
#   - Raspberry Pi OS (NetworkManager / nmcli manages Wi-Fi)
#   - the Buildroot SD image (wpa_supplicant + udhcpc)
# File sharing uses ksmbd, the small SMB server built into the kernel.
#
# Usage:
#   kegs-net status                  write /tmp/kegs-net/status
#   kegs-net scan                    write /tmp/kegs-net/scan (SSIDs)
#   kegs-net connect SSID [PASSWORD] join a Wi-Fi network
#   kegs-net smb on DIR | off        start/stop sharing DIR as "disks"
#   kegs-net splash 1|0              Raspberry Pi 4: hide (1) or show (0)
#   kegs-net splash-sync 1|0         same, only if the board does not match yet
#                                    the bootloader screen (EEPROM setting
#                                    DISABLE_HDMI); result in $STATE/eeprom
#   kegs-net update-check VERSION    SD-card image only: ask GitHub for the
#                                    latest release; result in $STATE/update
#   kegs-net update-install VERSION  download the new gs40 into /kegs/update
#   kegs-net update-remove           go back to the gs40 inside the image
#   kegs-net usb-status              write $STATE/usb (is a USB drive there?)
#   kegs-net usb-mount               mount its first partition on /media/usb
#   kegs-net usb-umount              sync and unmount it (safe to unplug)
#   kegs-net boot SSID PASSWORD SMB DIR
#                                    at KEGS start-up: join Wi-Fi (only
#                                    without NetworkManager) and start
#                                    sharing if SMB is 1

STATE=/tmp/kegs-net
SMB_USER=kegs
SMB_PASS=apple2
mkdir -p "$STATE" 2>/dev/null
chmod 777 "$STATE" 2>/dev/null
# Errors go to a log (KEGS runs this with no terminal)
echo "--- $(date +%T) kegs-net $1" >> "$STATE/kegs-net.err" 2>/dev/null
exec 2>>"$STATE/kegs-net.err"

have() { command -v "$1" >/dev/null 2>&1; }

as_root() {
	if [ "$(id -u)" = 0 ]; then
		"$@"
	else
		sudo -n "$@"
	fi
}

# Write stdin to $STATE/$1 in one step, so KEGS never reads half a file
put() {
	cat > "$STATE/$1.tmp.$$" && mv -f "$STATE/$1.tmp.$$" "$STATE/$1"
}

wifi_if() {
	for d in /sys/class/net/*; do
		if [ -d "$d/wireless" ]; then
			basename "$d"
			return
		fi
	done
}

use_nm() {
	have nmcli && nmcli -t -f RUNNING general 2>/dev/null | grep -q running
}

WPA_CONF=$STATE/wpa.conf
WPA_CTRL=$STATE/wpa

wpa() { wpa_cli -p "$WPA_CTRL" -i "$IF" "$@"; }

# Start wpa_supplicant on $IF if it isn't running (no network configured)
wpa_start() {
	if [ ! -S "$WPA_CTRL/$IF" ]; then
		if [ ! -f "$WPA_CONF" ]; then
			printf 'ctrl_interface=%s\nupdate_config=0\n' \
				"$WPA_CTRL" > "$WPA_CONF"
		fi
		ip link set "$IF" up 2>/dev/null
		wpa_supplicant -B -i "$IF" -c "$WPA_CONF" \
					-P "$STATE/wpa.pid" >/dev/null 2>&1
		sleep 1
	fi
}

status() {
	IF=$(wifi_if)
	WIFI=none
	SSID=
	if [ -n "$IF" ]; then
		WIFI=disconnected
		if use_nm; then
			line=$(nmcli -t -f DEVICE,STATE,CONNECTION device status \
				2>/dev/null | grep "^$IF:")
			st=$(echo "$line" | cut -d: -f2)
			case "$st" in
			connected) WIFI=connected
				SSID=$(nmcli -t -f ACTIVE,SSID device wifi list \
					--rescan no 2>/dev/null |
					sed -n 's/^yes://p' | head -1) ;;
			connecting*) WIFI=connecting ;;
			esac
		elif [ -S "$WPA_CTRL/$IF" ]; then
			st=$(wpa status | sed -n 's/^wpa_state=//p')
			case "$st" in
			COMPLETED) WIFI=connected
				SSID=$(wpa status | sed -n 's/^ssid=//p') ;;
			ASSOCIAT*|AUTHENT*|*HANDSHAKE*|SCANNING)
				WIFI=connecting ;;
			esac
		fi
	fi
	IPS=$(ip -4 addr show 2>/dev/null | awk '
		/^[0-9]+:/ { dev = $2; sub(":", "", dev); sub("@.*", "", dev) }
		/ inet / && dev != "lo" { split($2, a, "/");
			printf "%s%s %s", sep, a[1], dev; sep = ";" }')
	SMB=off
	if [ -f "$STATE/smb.on" ]; then
		SMB=on
	elif [ -f "$STATE/smb.err" ]; then
		SMB="error: $(head -1 "$STATE/smb.err")"
	fi
	{
		echo "WIFI=$WIFI"
		echo "SSID=$SSID"
		echo "IP=$IPS"
		echo "SMB=$SMB"
	} | put status
}

scan() {
	IF=$(wifi_if)
	if [ -z "$IF" ]; then
		echo "No Wi-Fi hardware" | put scan
		return
	fi
	echo "Scanning..." | put scan
	if use_nm; then
		# SSID:SIGNAL, ':' inside an SSID is written as '\:'
		nmcli -t -f SIGNAL,SSID device wifi list --rescan yes \
				2>/dev/null |
			sed 's/\\:/:/g' | sort -t: -k1,1 -nr |
			cut -d: -f2- | grep -v '^$' | awk '!seen[$0]++' |
			head -6 | put scan
	else
		wpa_start
		wpa scan >/dev/null 2>&1
		sleep 5
		# bssid freq signal flags ssid (tab separated), strongest first
		wpa scan_results 2>/dev/null | tail -n +2 |
			sort -t "$(printf '\t')" -k3,3 -nr |
			cut -f5 | grep -v '^$' | awk '!seen[$0]++' |
			head -6 | put scan
	fi
}

connect() {
	SSID=$1
	PASS=$2
	IF=$(wifi_if)
	[ -n "$IF" ] && [ -n "$SSID" ] || return 1
	if use_nm; then
		if [ -n "$PASS" ]; then
			nmcli device wifi connect "$SSID" password "$PASS" \
				ifname "$IF" >/dev/null 2>&1 ||
			as_root nmcli device wifi connect "$SSID" \
				password "$PASS" ifname "$IF" >/dev/null 2>&1
		else
			nmcli device wifi connect "$SSID" ifname "$IF" \
				>/dev/null 2>&1 ||
			as_root nmcli device wifi connect "$SSID" \
				ifname "$IF" >/dev/null 2>&1
		fi
	else
		{
			printf 'ctrl_interface=%s\nupdate_config=0\n' "$WPA_CTRL"
			if [ -n "$PASS" ]; then
				wpa_passphrase "$SSID" "$PASS" | grep -v '#psk='
			else
				printf 'network={\n\tssid="%s"\n\tkey_mgmt=NONE\n}\n' \
					"$SSID"
			fi
		} > "$WPA_CONF.new" && mv -f "$WPA_CONF.new" "$WPA_CONF"
		chmod 600 "$WPA_CONF"
		if [ -S "$WPA_CTRL/$IF" ]; then
			wpa reconfigure >/dev/null 2>&1
		else
			wpa_start
		fi
		# DHCP client in the background; it keeps the lease renewed
		if [ -f "$STATE/udhcpc.pid" ]; then
			kill "$(cat "$STATE/udhcpc.pid")" 2>/dev/null
		fi
		udhcpc -b -S -i "$IF" -p "$STATE/udhcpc.pid" >/dev/null 2>&1
	fi
	status
}

smb_on() {
	DIR=$1
	rm -f "$STATE/smb.err"
	if [ ! -d "$DIR" ]; then
		echo "folder not found" | put smb.err
		return 1
	fi
	if ! have ksmbd.mountd; then
		echo "ksmbd-tools not installed" | put smb.err
		return 1
	fi
	if [ "$(id -u)" != 0 ]; then
		# Needs root: re-run this script with sudo (see
		#  pi-network-setup.sh, which allows that without a password)
		if ! sudo -n "$0" smb on "$DIR" 2>/dev/null; then
			[ -f "$STATE/smb.err" ] ||
				echo "needs root (run pi-network-setup.sh)" |
								put smb.err
			return 1
		fi
		return 0
	fi
	OWNER=$(ls -ld "$DIR" | awk '{print $3}')
	GROUP=$(ls -ld "$DIR" | awk '{print $4}')
	CONF=$STATE/ksmbd.conf
	PWDB=$STATE/ksmbdpwd.db
	cat > "$CONF" <<EOF
[global]
	netbios name = GS40
	server string = GS40 Apple IIgs
	map to guest = never

[disks]
	path = $DIR
	read only = no
	guest ok = no
	force user = $OWNER
	force group = $GROUP
EOF
	rm -f "$PWDB"
	touch "$PWDB"
	chmod 600 "$PWDB"
	ksmbd.adduser -C "$CONF" -P "$PWDB" -a -p "$SMB_PASS" "$SMB_USER" \
							>/dev/null 2>&1
	modprobe ksmbd 2>/dev/null
	ksmbd.control -s >/dev/null 2>&1
	if ksmbd.mountd -C "$CONF" -P "$PWDB" >/dev/null 2>&1; then
		touch "$STATE/smb.on"
		chmod 666 "$STATE/smb.on" 2>/dev/null
	else
		echo "ksmbd failed to start" | put smb.err
		chmod 666 "$STATE/smb.err" 2>/dev/null
	fi
}

smb_off() {
	if [ "$(id -u)" != 0 ]; then
		sudo -n "$0" smb off 2>/dev/null
		rm -f "$STATE/smb.on" 2>/dev/null
		return
	fi
	ksmbd.control -s >/dev/null 2>&1
	rm -f "$STATE/smb.on" "$STATE/smb.err"
}

# Bootloader settings with DISABLE_HDMI=$1, read from stdin: the line goes
#  right after [all] (or first if there is no [all])
set_disable_hdmi() {
	awk -v v="$1" '
		/^DISABLE_HDMI=/ { next }
		{ print }
		$0 == "[all]" && !done { print "DISABLE_HDMI=" v; done = 1 }
		END { if (!done) print "DISABLE_HDMI=" v }'
}

# Raspberry Pi 4 bootloader screen: hide (1) or show (0).  The setting is
#  in the board's EEPROM; the Pi installs the update at the next power-on.
splash() {
	echo "working" | put eeprom
	EE=/usr/share/kegs-eeprom
	if [ -f "$EE/pieeprom.bin" ] && have rpi-eeprom-config; then
		# KEGS SD image: make pieeprom.upd from the bootloader shipped
		#  with it and put it on the boot partition with recovery.bin
		if ! rpi-eeprom-config "$EE/pieeprom.bin" |
			set_disable_hdmi "$1" > "$STATE/bootconf.txt" ||
		   ! rpi-eeprom-config --config "$STATE/bootconf.txt" \
			--out "$STATE/pieeprom.upd" "$EE/pieeprom.bin" \
			>/dev/null 2>&1 ||
		   ! rpi-eeprom-digest -i "$STATE/pieeprom.upd" \
			-o "$STATE/pieeprom.sig" >/dev/null 2>&1; then
			echo "error: could not make the update" | put eeprom
			return
		fi
		mkdir -p "$STATE/boot"
		if ! as_root mount -t vfat /dev/mmcblk0p1 "$STATE/boot"; then
			echo "error: could not open the boot partition" |
								put eeprom
			return
		fi
		if as_root cp "$STATE/pieeprom.upd" "$STATE/pieeprom.sig" \
				"$EE/recovery.bin" "$STATE/boot/"; then
			echo "ok" | put eeprom
		else
			echo "error: could not write the boot partition" |
								put eeprom
		fi
		sync
		as_root umount "$STATE/boot"
	elif have rpi-eeprom-config && have vcgencmd; then
		# Raspberry Pi OS: change the current settings, stage update
		if as_root rpi-eeprom-config 2>/dev/null |
			set_disable_hdmi "$1" > "$STATE/bootconf.txt" &&
		   grep -q '^\[all\]' "$STATE/bootconf.txt" &&
		   as_root rpi-eeprom-config --apply "$STATE/bootconf.txt" \
							>/dev/null 2>&1; then
			echo "ok" | put eeprom
		else
			echo "error: rpi-eeprom-config failed" | put eeprom
		fi
	else
		echo "error: only on a Raspberry Pi 4" | put eeprom
	fi
}

# At start-up: make the board's bootloader match the F4 setting ($1 = 1 hide,
#  0 show).  A new Pi 4 has the default EEPROM, so the setting is installed
#  by the first start; nothing happens when it already matches or when the
#  current setting cannot be read.
splash_sync() {
	have rpi-eeprom-config || return
	cur=$(as_root rpi-eeprom-config 2>/dev/null) || return
	[ -n "$cur" ] || return
	now=$(echo "$cur" | sed -n 's/^DISABLE_HDMI=//p' | tail -1)
	[ "${now:-0}" = "$1" ] && return
	splash "$1"
}

# ---- USB drive -----------------------------------------------------------
# F4 > Disk Configuration > "USB drive".  The first partition of the first
# USB disk (/dev/sdX) is mounted on /media/usb (FAT, exFAT, NTFS or ext4).
# $STATE/usb: STATE=none|present|mounted|working, DEV=, FS=, INFO=, MSG=
USB_MNT=/media/usb
SYS_BLOCK=${GS40_SYS_BLOCK:-/sys/block}
PROC_MOUNTS=${GS40_PROC_MOUNTS:-/proc/mounts}

# First partition of the first sd* disk (the disk itself if it has none)
usb_dev() {
	for d in "$SYS_BLOCK"/sd*; do
		[ -d "$d" ] || continue
		n=${d##*/}
		for p in "$d/$n"[0-9]*; do
			if [ -d "$p" ]; then
				echo "${p##*/}"
				return
			fi
		done
		echo "$n"
		return
	done
}

# "Kingston DataTraveler 14.5GB" for a device name like sda1
usb_info() {
	disk=${1%%[0-9]*}
	v=$(cat "$SYS_BLOCK/$disk/device/vendor" 2>/dev/null)
	m=$(cat "$SYS_BLOCK/$disk/device/model" 2>/dev/null)
	sectors=$(cat "$SYS_BLOCK/$disk/size" 2>/dev/null)
	gb=$(awk -v s="${sectors:-0}" 'BEGIN { printf "%.1fGB", s * 512 / 1e9 }')
	echo "$v $m $gb" | tr -s ' ' | sed 's/^ //'
}

usb_mounted_line() {
	grep " $USB_MNT " "$PROC_MOUNTS" 2>/dev/null | head -n 1
}

usb_status() {
	line=$(usb_mounted_line)
	MSG=$(cat "$STATE/usb.err" 2>/dev/null | head -n 1)
	if [ -n "$line" ]; then
		set -- $line		# device mountpoint fstype ...
		dev=${1#/dev/}
		{
			echo "STATE=mounted"
			echo "DEV=$dev"
			echo "FS=$3"
			echo "INFO=$(usb_info "$dev")"
			echo "MSG=$MSG"
		} | put usb
		return
	fi
	dev=$(usb_dev)
	if [ -z "$dev" ]; then
		{ echo "STATE=none"; echo "MSG=$MSG"; } | put usb
	else
		{
			echo "STATE=present"
			echo "DEV=$dev"
			echo "INFO=$(usb_info "$dev")"
			echo "MSG=$MSG"
		} | put usb
	fi
}

usb_mount() {
	rm -f "$STATE/usb.err"
	dev=$(usb_dev)
	if [ -z "$dev" ]; then
		echo "No USB drive" > "$STATE/usb.err"
		usb_status
		return
	fi
	if [ -n "$(usb_mounted_line)" ]; then
		usb_status
		return
	fi
	echo "STATE=working" | put usb
	as_root mkdir -p "$USB_MNT"
	ok=0
	for fs in vfat exfat ntfs3 ext4; do
		case "$fs" in
		vfat)		o=rw,noatime,flush,umask=000 ;;
		exfat|ntfs3)	o=rw,noatime,umask=000 ;;
		*)		o=rw,noatime ;;
		esac
		if as_root mount -t "$fs" -o "$o" "/dev/$dev" "$USB_MNT"; then
			ok=1
			break
		fi
	done
	if [ "$ok" != 1 ]; then
		echo "Cannot mount (not FAT, exFAT, NTFS or ext4?)" > "$STATE/usb.err"
	fi
	usb_status
}

usb_umount() {
	rm -f "$STATE/usb.err"
	if [ -n "$(usb_mounted_line)" ]; then
		echo "STATE=working" | put usb
		sync
		if ! as_root umount "$USB_MNT"; then
			echo "In use: take the disk out of its slot in Disk Config, try again" > "$STATE/usb.err"
		fi
	fi
	usb_status
}

# ---- Updates (SD-card image only) ---------------------------------------
# The latest GitHub release has two files besides the SD image:
#   gs40-update.txt   VERSION=..  IMAGE_GEN=..  SHA256=..
#   gs40-pi4-aarch64  the emulator itself
# A new gs40 is saved as /kegs/update/gs40 on the FAT partition, and
# kegs-start runs it instead of /usr/bin/gs40.  If the release needs a
# newer IMAGE_GEN than /etc/gs40-image-gen, the libraries or scripts in
# the image are too old for it: only a new SD image helps ("full").
UPD_BASE=${GS40_UPDATE_URL:-https://github.com/udiweinstein/gs40/releases/latest/download}
UPD_DIR=/kegs/update
IMAGE_GEN_FILE=/etc/gs40-image-gen

# $STATE/update: STATE=..., REMOTE=..., MSG=... (read by KEGS)
upd_put() {
	{
		echo "STATE=$1"
		echo "REMOTE=$2"
		echo "MSG=$3"
	} | put update
}

# Is version $1 newer than $2?  Versions are dotted numbers ("1.4", "1.10");
# a remote version that is not one (the old "udi-3") is never newer, a local
# one that is not one counts as 0.
upd_newer() {
	case "$1" in ""|*[!0-9.]*) return 1 ;; esac
	case "$2" in ""|*[!0-9.]*) set -- "$1" 0 ;; esac
	awk -v a="$1" -v b="$2" 'BEGIN {
		n = split(a, x, "."); m = split(b, y, ".")
		if (m > n) n = m
		for (i = 1; i <= n; i++) {
			if (x[i] + 0 > y[i] + 0) exit 0
			if (x[i] + 0 < y[i] + 0) exit 1
		}
		exit 1 }'
}

upd_fetch() {
	curl -fsSL --max-time "$2" -o "$3" "$UPD_BASE/$1" 2>"$STATE/curl.err"
}

# The Pi has no battery clock: without a network time it says 1970, and
# every HTTPS certificate then looks "not yet valid".  So, once per boot:
#  1. never earlier than the day the image was built (/etc/gs40-build-date)
#  2. then the real time from the Date: header of github.com (HTTPS with
#     -k only for this header, else plain HTTP).  A wrong time can only
#     make the certificate check of the real download fail, not pass a
#     fake certificate.
# Every step is logged in $STATE/kegs-net.err (see boot-log/net-log.txt).
fix_clock() {
	[ -f "$STATE/clock.ok" ] && return 0
	if [ "$(date +%Y)" -lt 2025 ] 2>/dev/null &&
					[ -f /etc/gs40-build-date ]; then
		b=$(cat /etc/gs40-build-date)
		echo "clock: was $(date +%F), setting to build date $b" >&2
		as_root date -u -s "$b" >/dev/null || echo "clock: date -s failed" >&2
	fi
	d=
	for url in https://github.com http://github.com; do
		d=$(curl -skI --max-time 10 "$url" |
			sed -n 's/^[Dd][Aa][Tt][Ee]: *//p' | tr -d '\r' | head -1)
		[ -n "$d" ] && break
		echo "clock: no Date header from $url" >&2
	done
	set -- $d		# Thu, 10 Dec 2026 15:23:53 GMT
	if [ -z "$5" ]; then
		return 1
	fi
	case "$3" in
	Jan) m=01 ;; Feb) m=02 ;; Mar) m=03 ;; Apr) m=04 ;; May) m=05 ;;
	Jun) m=06 ;; Jul) m=07 ;; Aug) m=08 ;; Sep) m=09 ;; Oct) m=10 ;;
	Nov) m=11 ;; Dec) m=12 ;; *) echo "clock: bad Date: $d" >&2; return 1 ;;
	esac
	case "$2" in ?) dd=0$2 ;; *) dd=$2 ;; esac
	echo "clock: setting to $4-$m-$dd $5 (from: $d)" >&2
	if as_root date -u -s "$4-$m-$dd $5" >/dev/null; then
		touch "$STATE/clock.ok"
	else
		echo "clock: date -s failed" >&2
	fi
}

# What a failed curl (exit code $1) means, in words that fit the F4 menu
upd_curl_msg() {
	# curl's own words ("curl: (60) SSL certificate problem: ..."), if any
	detail=$(sed -n 's/^curl: ([0-9]*) //p' "$STATE/curl.err" 2>/dev/null |
							head -n 1 | head -c 60)
	case "$1" in
	22) echo "No update files in the latest GitHub release yet" ;;
	6|7) echo "No internet connection" ;;
	28) echo "GitHub did not answer in time" ;;
	35|51|58|59|60|77|83|90|91)
		echo "Secure connection failed ($1, clock $(date +%Y)): $detail" ;;
	*) echo "Download failed ($1): $detail" ;;
	esac
}

# Reads gs40-update.txt into R_VERSION, R_GEN, R_SHA; 1 if it can't
upd_manifest() {
	R_VERSION= R_GEN= R_SHA=
	if ! have curl; then
		upd_put error "" "curl is missing from this image"
		return 1
	fi
	fix_clock
	upd_fetch gs40-update.txt 20 "$STATE/update.txt"
	rc=$?
	if [ "$rc" -ne 0 ]; then
		upd_put error "" "$(upd_curl_msg "$rc")"
		return 1
	fi
	R_VERSION=$(sed -n 's/^VERSION=//p' "$STATE/update.txt" | tr -d '\r' | head -1)
	R_GEN=$(sed -n 's/^IMAGE_GEN=//p' "$STATE/update.txt" | tr -d '\r' | head -1)
	R_SHA=$(sed -n 's/^SHA256=//p' "$STATE/update.txt" | tr -d '\r' | head -1)
	case "$R_GEN" in ""|*[!0-9]*) R_GEN= ;; esac
	if [ -z "$R_VERSION" ] || [ -z "$R_GEN" ]; then
		upd_put error "" "The release has no valid gs40-update.txt"
		return 1
	fi
	return 0
}

upd_check() {
	if [ ! -f "$IMAGE_GEN_FILE" ]; then
		upd_put unsupported "" "Only on the SD-card image (Pi OS: use pi-update.sh)"
		return
	fi
	upd_put checking "" "Checking..."
	upd_manifest || return
	MYGEN=$(tr -d '\r\n ' < "$IMAGE_GEN_FILE")
	case "$MYGEN" in ""|*[!0-9]*) MYGEN=0 ;; esac
	if ! upd_newer "$R_VERSION" "$1"; then
		upd_put uptodate "$R_VERSION" "Up to date"
	elif [ "$R_GEN" -gt "$MYGEN" ]; then
		upd_put full "$R_VERSION" "Full update: write the new SD image"
	else
		upd_put available "$R_VERSION" "New version $R_VERSION"
	fi
}

upd_install() {
	if [ ! -f "$IMAGE_GEN_FILE" ]; then
		upd_put unsupported "" "Only on the SD-card image"
		return
	fi
	upd_put installing "" "Checking..."
	upd_manifest || return
	MYGEN=$(tr -d '\r\n ' < "$IMAGE_GEN_FILE")
	case "$MYGEN" in ""|*[!0-9]*) MYGEN=0 ;; esac
	if ! upd_newer "$R_VERSION" "$1"; then
		upd_put uptodate "$R_VERSION" "Up to date"
		return
	fi
	if [ "$R_GEN" -gt "$MYGEN" ]; then
		upd_put full "$R_VERSION" "Full update: write the new SD image"
		return
	fi
	if [ -z "$R_SHA" ]; then
		upd_put error "$R_VERSION" "The release has no checksum"
		return
	fi
	if ! mountpoint -q /kegs; then
		upd_put error "$R_VERSION" "The GS40 partition is not mounted"
		return
	fi
	mkdir -p "$UPD_DIR" 2>/dev/null
	rm -f "$UPD_DIR/gs40.new"
	upd_put installing "$R_VERSION" "Downloading $R_VERSION..."
	upd_fetch gs40-pi4-aarch64 300 "$UPD_DIR/gs40.new"
	rc=$?
	if [ "$rc" -ne 0 ]; then
		rm -f "$UPD_DIR/gs40.new"
		upd_put error "$R_VERSION" "$(upd_curl_msg "$rc")"
		return
	fi
	GOT=$(sha256sum "$UPD_DIR/gs40.new" | cut -d' ' -f1)
	if [ "$GOT" != "$R_SHA" ]; then
		rm -f "$UPD_DIR/gs40.new"
		upd_put error "$R_VERSION" "Checksum mismatch, nothing installed"
		return
	fi
	chmod 755 "$UPD_DIR/gs40.new"
	if ! mv -f "$UPD_DIR/gs40.new" "$UPD_DIR/gs40"; then
		upd_put error "$R_VERSION" "Could not write to the GS40 partition"
		return
	fi
	rm -f "$UPD_DIR/gs40.bad"
	echo "$R_VERSION" > "$UPD_DIR/version"
	sync
	upd_put installed "$R_VERSION" "Installed $R_VERSION - restart to use it"
}

upd_remove() {
	rm -f "$UPD_DIR/gs40" "$UPD_DIR/gs40.new" "$UPD_DIR/gs40.bad" \
							"$UPD_DIR/version"
	sync
	upd_put removed "" "Built-in version restored - restart"
}

case "$1" in
status)		status ;;
scan)		scan ;;
connect)	connect "$2" "$3" ;;
splash)		splash "$2" ;;
splash-sync)	splash_sync "$2" ;;
usb-status)	usb_status ;;
usb-mount)	usb_mount ;;
usb-umount)	usb_umount ;;
update-check)	upd_check "$2" ;;
update-install)	upd_install "$2" ;;
update-remove)	upd_remove ;;
smb)
	case "$2" in
	on)	smb_on "$3" ;;
	*)	smb_off ;;
	esac
	status ;;
boot)
	# $2=SSID $3=PASSWORD $4=SMB(0/1) $5=DIR
	if [ -n "$2" ] && ! use_nm; then
		connect "$2" "$3"
	fi
	if [ "$4" = 1 ]; then
		smb_on "$5"
	fi
	status ;;
*)
	echo "usage: kegs-net status|scan|connect SSID [PASS]|smb on DIR|smb off|boot ..." >&2
	exit 1 ;;
esac
