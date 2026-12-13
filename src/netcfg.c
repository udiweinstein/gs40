/************************************************************************/
/*			KEGS: Apple //gs Emulator			*/
/*			Copyright 2002-2023 by Kent Dickey		*/
/*									*/
/*	This code is covered by the GNU GPL v3				*/
/*	See the file COPYING.txt or https://www.gnu.org/licenses/	*/
/*	This program is provided with no warranty			*/
/*									*/
/*	The KEGS web page is kegs.sourceforge.net			*/
/*	You may contact the author at: kadickey@alumni.princeton.edu	*/
/************************************************************************/

// F4 "Network Configuration" menu (Linux only: Raspberry Pi OS and the
//  Buildroot SD image): Wi-Fi network and password, scan, connect, SMB
//  file sharing of the disks folder, and the IP addresses.
// All the real work is done by the shell script kegs-net (kegs-net.sh),
//  always started in the background, which writes its results to files
//  in /tmp/kegs-net.  KEGS only reads those small files, so the
//  emulator never waits for the network.

#include "defc.h"

// Saved in config.kegs (see g_cfg_net_menu in config.c)
char	*g_cfg_wifi_ssid = "";
char	*g_cfg_wifi_pass = "";
int	g_cfg_net_smb = 0;
int	g_cfg_disable_splash = 1;	// Raspberry Pi 4 bootloader screen

#ifdef __linux__

#include <sys/wait.h>
#include <time.h>

#define NET_STATE_DIR	"/tmp/kegs-net"
#define NET_MAX_SCAN	6

extern char g_config_kegs_name[];

char	g_net_helper[1024] = { 0 };
time_t	g_net_last_status_req = 0;
int	g_net_scanning = 0;
char	g_net_scan_ssid[NET_MAX_SCAN][80];
char	g_net_wifi[40];
char	g_net_ssid[80];
char	g_net_ip[200];
char	g_net_smb_state[100];

// Find kegs-net: next to the KEGS executable (installed or built), in
//  src/ below it (git checkout), else in the PATH
static void
net_find_helper()
{
	char	exe[1024], try[1100];
	char	*slash;
	ssize_t	len;

	if(g_net_helper[0]) {
		return;
	}
	snprintf(g_net_helper, sizeof(g_net_helper), "kegs-net");
	len = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
	if(len <= 0) {
		return;
	}
	exe[len] = 0;
	slash = strrchr(exe, '/');
	if(!slash) {
		return;
	}
	*slash = 0;
	snprintf(try, sizeof(try), "%s/kegs-net", exe);
	if(access(try, X_OK) == 0) {
		cfg_strncpy(g_net_helper, try, sizeof(g_net_helper));
		return;
	}
	snprintf(try, sizeof(try), "%s/src/kegs-net.sh", exe);
	if(access(try, X_OK) == 0) {
		cfg_strncpy(g_net_helper, try, sizeof(g_net_helper));
	}
}

// Run the helper with up to 5 arguments, in the background, not waiting
//  for it.  Arguments go straight to exec (no shell), so SSIDs and
//  passwords with spaces or quotes are safe.
static void
net_run(const char *a1, const char *a2, const char *a3, const char *a4,
						const char *a5)
{
	pid_t	pid;

	net_find_helper();
	pid = fork();
	if(pid < 0) {
		return;
	}
	if(pid == 0) {
		// Child: fork again so the helper is adopted by init and
		//  never becomes a zombie of KEGS
		setsid();
		if(fork() == 0) {
			int fd = open("/dev/null", O_RDWR);
			if(fd >= 0) {
				dup2(fd, 0);
				dup2(fd, 1);
				dup2(fd, 2);
			}
			execlp(g_net_helper, g_net_helper, a1, a2, a3, a4, a5,
								(char *)0);
			_exit(127);
		}
		_exit(0);
	}
	(void)waitpid(pid, 0, 0);
}

// Folder to share: the disk images folder (F4 main menu), without '/'
static void
net_share_dir(char *buf, int len)
{
	int	cur;

	kegs_disks_dir(buf, len);
	cur = (int)strlen(buf);
	if((cur > 1) && (buf[cur - 1] == '/')) {
		buf[cur - 1] = 0;
	}
}

// Read /tmp/kegs-net/status (KEY=value lines); ask for a fresh one at
//  most every 2 seconds while the menu is shown
static void
net_update_status()
{
	char	line[256];
	FILE	*f;
	time_t	now;
	int	len;

	now = time(0);
	if((now - g_net_last_status_req) >= 2) {
		g_net_last_status_req = now;
		net_run("status", 0, 0, 0, 0);
	}
	f = fopen(NET_STATE_DIR "/status", "r");
	if(!f) {
		cfg_strncpy(g_net_wifi, "?", sizeof(g_net_wifi));
		return;
	}
	while(fgets(line, sizeof(line), f)) {
		len = (int)strlen(line);
		while(len && ((line[len-1] == '\n') || (line[len-1] == '\r'))) {
			line[--len] = 0;
		}
		if(!strncmp(line, "WIFI=", 5)) {
			cfg_strncpy(g_net_wifi, line + 5, sizeof(g_net_wifi));
		} else if(!strncmp(line, "SSID=", 5)) {
			cfg_strncpy(g_net_ssid, line + 5, sizeof(g_net_ssid));
		} else if(!strncmp(line, "IP=", 3)) {
			cfg_strncpy(g_net_ip, line + 3, sizeof(g_net_ip));
		} else if(!strncmp(line, "SMB=", 4)) {
			cfg_strncpy(g_net_smb_state, line + 4,
						sizeof(g_net_smb_state));
		}
	}
	fclose(f);
}

static void
net_read_scan()
{
	char	line[256];
	FILE	*f;
	int	i, len;

	for(i = 0; i < NET_MAX_SCAN; i++) {
		g_net_scan_ssid[i][0] = 0;
	}
	f = fopen(NET_STATE_DIR "/scan", "r");
	if(!f) {
		return;
	}
	i = 0;
	while((i < NET_MAX_SCAN) && fgets(line, sizeof(line), f)) {
		len = (int)strlen(line);
		while(len && ((line[len-1] == '\n') || (line[len-1] == '\r'))) {
			line[--len] = 0;
		}
		cfg_strncpy(&g_net_scan_ssid[i][0], line, 80);
		i++;
	}
	fclose(f);
}

// First IP address in g_net_ip ("1.2.3.4 wlan0;5.6.7.8 eth0")
static void
net_first_ip(char *buf, int len)
{
	int	i;

	for(i = 0; (i < len - 1) && g_net_ip[i] && (g_net_ip[i] != ' '); i++) {
		buf[i] = g_net_ip[i];
	}
	buf[i] = 0;
}

static char *
net_dup(const char *str)
{
	return kegs_malloc_str(str);
}

// Called by KEGS at start-up, after config.kegs is read: join Wi-Fi
//  (only on the Buildroot image, NetworkManager does it on Pi OS) and
//  start file sharing if it was left on
void
cfg_net_boot()
{
	char	dir[1024];

	net_share_dir(dir, sizeof(dir));
	unlink(NET_STATE_DIR "/scan");
	net_run("boot", g_cfg_wifi_ssid, g_cfg_wifi_pass,
				g_cfg_net_smb ? "1" : "0", dir);
	// A new Pi 4 has the default bootloader: hide/show its screen as set
	net_run("splash-sync", g_cfg_disable_splash ? "1" : "0", 0, 0, 0);
}

// The SMB On/Off line changed
void
cfg_net_smb_changed()
{
	char	dir[1024];

	if(g_cfg_net_smb) {
		net_share_dir(dir, sizeof(dir));
		net_run("smb", "on", dir, 0, 0);
	} else {
		net_run("smb", "off", 0, 0, 0);
	}
	g_net_last_status_req = 0;
}

char *
cfg_net_connect(int get_status)
{
	char	buf[160];

	if(!get_status) {
		if(g_cfg_wifi_ssid[0]) {
			cfg_strncpy(g_net_wifi, "connecting",
							sizeof(g_net_wifi));
			net_run("connect", g_cfg_wifi_ssid, g_cfg_wifi_pass,
								0, 0);
		}
		return 0;
	}
	net_update_status();
	if(!strcmp(g_net_wifi, "connected")) {
		snprintf(buf, sizeof(buf), "Connected to %s", g_net_ssid);
	} else if(!strcmp(g_net_wifi, "connecting")) {
		snprintf(buf, sizeof(buf), "Connecting...");
	} else if(!strcmp(g_net_wifi, "none")) {
		snprintf(buf, sizeof(buf), "No Wi-Fi hardware");
	} else if(!strcmp(g_net_wifi, "?")) {
		snprintf(buf, sizeof(buf), "...");
	} else {
		snprintf(buf, sizeof(buf), "Not connected (press Enter)");
	}
	return net_dup(buf);
}

char *
cfg_net_scan(int get_status)
{
	char	buf[80];
	int	i, num;

	if(!get_status) {
		unlink(NET_STATE_DIR "/scan");
		g_net_scanning = 1;
		net_run("scan", 0, 0, 0, 0);
		return 0;
	}
	net_read_scan();
	num = 0;
	for(i = 0; i < NET_MAX_SCAN; i++) {
		if(g_net_scan_ssid[i][0]) {
			num++;
		}
	}
	if(!g_net_scanning) {
		return net_dup("Press Enter, then pick a network below");
	}
	if(num == 0 || !strcmp(&g_net_scan_ssid[0][0], "Scanning...")) {
		return net_dup("Scanning...");
	}
	if(!strcmp(&g_net_scan_ssid[0][0], "No Wi-Fi hardware")) {
		return net_dup("No Wi-Fi hardware");
	}
	snprintf(buf, sizeof(buf), "%d found, pick one below", num);
	return net_dup(buf);
}

// The 6 lines below "Scan": show a found network, Enter picks it
static char *
net_pick(int get_status, int num)
{
	const char *ssid;

	if(!g_net_scanning) {
		return 0;
	}
	ssid = &g_net_scan_ssid[num][0];
	if(!ssid[0] || !strcmp(ssid, "Scanning...") ||
				!strcmp(ssid, "No Wi-Fi hardware")) {
		return 0;
	}
	if(!get_status) {
		cfg_file_update_ptr(&g_cfg_wifi_ssid, (char *)ssid, 1);
		return 0;
	}
	return net_dup(ssid);
}

char *cfg_net_pick0(int get_status) { return net_pick(get_status, 0); }
char *cfg_net_pick1(int get_status) { return net_pick(get_status, 1); }
char *cfg_net_pick2(int get_status) { return net_pick(get_status, 2); }
char *cfg_net_pick3(int get_status) { return net_pick(get_status, 3); }
char *cfg_net_pick4(int get_status) { return net_pick(get_status, 4); }
char *cfg_net_pick5(int get_status) { return net_pick(get_status, 5); }

char *
cfg_net_smb_status(int get_status)
{
	char	buf[160];

	if(!get_status) {
		return 0;
	}
	net_update_status();
	if(!strcmp(g_net_smb_state, "on")) {
		snprintf(buf, sizeof(buf), "On  (user: kegs  password: apple2)");
	} else if(!strncmp(g_net_smb_state, "error", 5)) {
		snprintf(buf, sizeof(buf), "%s", g_net_smb_state);
	} else if(g_cfg_net_smb) {
		snprintf(buf, sizeof(buf), "Starting...");
	} else {
		snprintf(buf, sizeof(buf), "Off");
	}
	return net_dup(buf);
}

char *
cfg_net_smb_windows(int get_status)
{
	char	ip[64], buf[160];

	if(!get_status) {
		return 0;
	}
	net_update_status();
	net_first_ip(ip, sizeof(ip));
	if(!ip[0] || strcmp(g_net_smb_state, "on")) {
		return 0;
	}
	snprintf(buf, sizeof(buf), "\\\\%s\\disks", ip);
	return net_dup(buf);
}

char *
cfg_net_smb_mac(int get_status)
{
	char	ip[64], buf[160];

	if(!get_status) {
		return 0;
	}
	net_update_status();
	net_first_ip(ip, sizeof(ip));
	if(!ip[0] || strcmp(g_net_smb_state, "on")) {
		return 0;
	}
	snprintf(buf, sizeof(buf), "smb://%s/disks", ip);
	return net_dup(buf);
}

char *
cfg_net_share_status(int get_status)
{
	char	dir[1024];

	if(!get_status) {
		return 0;
	}
	net_share_dir(dir, sizeof(dir));
	return net_dup(dir);
}

char *
cfg_net_ip(int get_status)
{
	char	buf[200];
	int	i, j;

	if(!get_status) {
		return 0;
	}
	net_update_status();
	if(!g_net_ip[0]) {
		return net_dup("No network");
	}
	// "1.2.3.4 wlan0;5.6.7.8 eth0" -> "1.2.3.4 (wlan0)  5.6.7.8 (eth0)"
	j = 0;
	for(i = 0; g_net_ip[i] && (j < (int)sizeof(buf) - 6); i++) {
		if(g_net_ip[i] == ' ') {
			buf[j++] = ' ';
			buf[j++] = '(';
		} else if(g_net_ip[i] == ';') {
			buf[j++] = ')';
			buf[j++] = ' ';
			buf[j++] = ' ';
		} else {
			buf[j++] = g_net_ip[i];
		}
	}
	buf[j++] = ')';
	buf[j] = 0;
	return net_dup(buf);
}

// ---- F4 "Software Update" menu ------------------------------------------
// Check GitHub for a newer GS40 and install it, on the SD-card image only
//  (there, /etc/gs40-image-gen exists).  Like everything here, the work is
//  done by kegs-net (update-check, update-install, update-remove), which
//  writes /tmp/kegs-net/update; KEGS only reads that file.  A downloaded
//  gs40 goes to /kegs/update/gs40, and kegs-start runs it instead of the
//  one built into the image.  If the release needs a newer image than
//  this one (IMAGE_GEN), the menu says a full SD image update is needed.

#ifndef UPD_IMAGE_FILE
#define UPD_IMAGE_FILE	"/etc/gs40-image-gen"
#define UPD_OVERRIDE	"/kegs/update/gs40"
#endif

extern const char g_kegs_fork_version_str[];
extern int g_sdl_quit_requested __attribute__((weak));

char	g_net_ip_shown[200];		// the IP line last drawn
char	g_upd_state[32];
char	g_upd_remote[40];
char	g_upd_msg[160];
time_t	g_upd_started = 0;

static int
upd_on_image()
{
	return access(UPD_IMAGE_FILE, R_OK) == 0;
}

// Read /tmp/kegs-net/update (STATE=, REMOTE=, MSG= lines)
static void
upd_read()
{
	char	line[256];
	FILE	*f;
	int	len;

	g_upd_state[0] = 0;
	g_upd_remote[0] = 0;
	g_upd_msg[0] = 0;
	f = fopen(NET_STATE_DIR "/update", "r");
	if(!f) {
		return;
	}
	while(fgets(line, sizeof(line), f)) {
		len = (int)strlen(line);
		while(len && ((line[len-1] == '\n') || (line[len-1] == '\r'))) {
			line[--len] = 0;
		}
		if(!strncmp(line, "STATE=", 6)) {
			cfg_strncpy(g_upd_state, line + 6, sizeof(g_upd_state));
		} else if(!strncmp(line, "REMOTE=", 7)) {
			cfg_strncpy(g_upd_remote, line + 7,
							sizeof(g_upd_remote));
		} else if(!strncmp(line, "MSG=", 4)) {
			cfg_strncpy(g_upd_msg, line + 4, sizeof(g_upd_msg));
		}
	}
	fclose(f);
}

// A check or install started less than a minute ago is still running
static int
upd_busy()
{
	upd_read();
	if(strcmp(g_upd_state, "checking") && strcmp(g_upd_state, "installing")) {
		return 0;
	}
	return (time(0) - g_upd_started) < 60;
}

// Is the running gs40 the downloaded copy, not the one in the image?
static int
upd_running_copy()
{
	char	exe[1024];
	ssize_t	len;

	len = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
	if(len <= 0) {
		return 0;
	}
	exe[len] = 0;
	return strcmp(exe, UPD_OVERRIDE) == 0;
}

char *
cfg_upd_version(int get_status)
{
	char	buf[160], gen[16];
	FILE	*f;
	int	len;

	if(!get_status) {
		return 0;
	}
	gen[0] = 0;
	f = fopen(UPD_IMAGE_FILE, "r");
	if(f) {
		if(!fgets(gen, sizeof(gen), f)) {
			gen[0] = 0;
		}
		fclose(f);
		len = (int)strlen(gen);
		while(len && ((gen[len-1] == '\n') || (gen[len-1] == '\r'))) {
			gen[--len] = 0;
		}
	}
	snprintf(buf, sizeof(buf), "%s%s%s%s", g_kegs_fork_version_str,
		upd_running_copy() ? " (downloaded update)" : "",
		gen[0] ? ", SD image " : "", gen);
	return net_dup(buf);
}

char *
cfg_upd_check(int get_status)
{
	char	buf[200];

	if(!get_status) {
		if(!upd_on_image() || upd_busy()) {
			return 0;
		}
		g_upd_started = time(0);
		unlink(NET_STATE_DIR "/update");
		net_run("update-check", g_kegs_fork_version_str, 0, 0, 0);
		return 0;
	}
	if(!upd_on_image()) {
		return net_dup("Only on the SD-card version (Pi OS: pi-update.sh)");
	}
	upd_read();
	if(!g_upd_state[0]) {
		return net_dup("Press Enter");
	}
	if(!strcmp(g_upd_state, "available")) {
		snprintf(buf, sizeof(buf), "New version %s - see Install update",
								g_upd_remote);
		return net_dup(buf);
	}
	if(!strcmp(g_upd_state, "full")) {
		snprintf(buf, sizeof(buf), "%s needs a NEW SD IMAGE (write it from a Mac/PC)",
								g_upd_remote);
		return net_dup(buf);
	}
	if(!strcmp(g_upd_state, "uptodate")) {
		snprintf(buf, sizeof(buf), "Up to date (%s)",
							g_kegs_fork_version_str);
		return net_dup(buf);
	}
	if(!strcmp(g_upd_state, "installing") ||
				!strcmp(g_upd_state, "installed") ||
				!strcmp(g_upd_state, "removed")) {
		return 0;		// Shown on the lines below
	}
	return net_dup(g_upd_msg);	// checking, error, ...
}

char *
cfg_upd_install(int get_status)
{
	char	buf[200];

	if(!upd_on_image()) {
		return 0;
	}
	if(!get_status) {
		if(upd_busy()) {
			return 0;
		}
		upd_read();
		if(strcmp(g_upd_state, "available") &&
				!(!strcmp(g_upd_state, "error") &&
							g_upd_remote[0])) {
			return 0;	// Nothing to install: check first
		}
		g_upd_started = time(0);
		net_run("update-install", g_kegs_fork_version_str, 0, 0, 0);
		return 0;
	}
	upd_read();
	if(!strcmp(g_upd_state, "available")) {
		snprintf(buf, sizeof(buf), "Press Enter to download %s",
								g_upd_remote);
		return net_dup(buf);
	}
	if(!strcmp(g_upd_state, "installing") ||
				!strcmp(g_upd_state, "installed")) {
		return net_dup(g_upd_msg);
	}
	if(!strcmp(g_upd_state, "error") && g_upd_remote[0]) {
		snprintf(buf, sizeof(buf), "%s (Enter to try again)", g_upd_msg);
		return net_dup(buf);
	}
	return 0;
}

// Quit GS40; init starts it again (kegs-start), now with the new gs40
char *
cfg_upd_restart(int get_status)
{
	FILE	*f;

	if(!upd_on_image()) {
		return 0;
	}
	if(get_status) {
		return net_dup("Press Enter (changes not saved to config.kegs are lost)");
	}
	f = fopen("/tmp/kegs-restart", "w");
	if(f) {
		fclose(f);
	}
	if(&g_sdl_quit_requested) {
		g_sdl_quit_requested = 1;
	}
	return 0;
}

// Delete the downloaded gs40: the next start uses the one in the image
char *
cfg_upd_revert(int get_status)
{
	if(!upd_on_image()) {
		return 0;
	}
	if(get_status) {
		if(access(UPD_OVERRIDE, F_OK) != 0) {
			upd_read();
			if(!strcmp(g_upd_state, "removed")) {
				return net_dup("Done - now choose Restart GS40");
			}
			return net_dup("Already using the one in the SD image");
		}
		return net_dup("Press Enter, then Restart GS40");
	}
	if(access(UPD_OVERRIDE, F_OK) == 0) {
		net_run("update-remove", 0, 0, 0, 0);
	}
	return 0;
}

// ---- F4 Disk Configuration: "USB drive" ----------------------------------
// Shows whether a USB drive is plugged in; Enter mounts it on /media/usb
//  (and Enter again unmounts it, so it is safe to unplug).  kegs-net does
//  the work (usb-status, usb-mount, usb-umount) and writes
//  /tmp/kegs-net/usb (STATE=, DEV=, FS=, INFO=, MSG= lines).  Then pick
//  the folder /media/usb for a drive in Disk Config (Cmd-Enter = DynaPro
//  folder) and programs such as YANC can copy files to and from it.

char	g_usb_state[16];
char	g_usb_fs[16];
char	g_usb_info[120];
char	g_usb_msg[100];
time_t	g_usb_last_req = 0;

static void
usb_update_status()
{
	char	line[256];
	FILE	*f;
	time_t	now;
	int	len;

	now = time(0);
	if((now - g_usb_last_req) >= 2) {
		g_usb_last_req = now;
		net_run("usb-status", 0, 0, 0, 0);
	}
	g_usb_state[0] = 0;
	g_usb_fs[0] = 0;
	g_usb_info[0] = 0;
	g_usb_msg[0] = 0;
	f = fopen(NET_STATE_DIR "/usb", "r");
	if(!f) {
		return;
	}
	while(fgets(line, sizeof(line), f)) {
		len = (int)strlen(line);
		while(len && ((line[len-1] == '\n') || (line[len-1] == '\r'))) {
			line[--len] = 0;
		}
		if(!strncmp(line, "STATE=", 6)) {
			cfg_strncpy(g_usb_state, line + 6, sizeof(g_usb_state));
		} else if(!strncmp(line, "FS=", 3)) {
			cfg_strncpy(g_usb_fs, line + 3, sizeof(g_usb_fs));
		} else if(!strncmp(line, "INFO=", 5)) {
			cfg_strncpy(g_usb_info, line + 5, sizeof(g_usb_info));
		} else if(!strncmp(line, "MSG=", 4)) {
			cfg_strncpy(g_usb_msg, line + 4, sizeof(g_usb_msg));
		}
	}
	fclose(f);
}

char *
cfg_usb(int get_status)
{
	char	buf[240];

	if(!get_status) {
		usb_update_status();
		if(!strcmp(g_usb_state, "mounted")) {
			net_run("usb-umount", 0, 0, 0, 0);
		} else if(!strcmp(g_usb_state, "present")) {
			net_run("usb-mount", 0, 0, 0, 0);
		}
		g_usb_last_req = 0;
		return 0;
	}
	usb_update_status();
	if(!g_usb_state[0]) {
		return net_dup("...");
	}
	if(!strcmp(g_usb_state, "working")) {
		return net_dup("Working...");
	}
	if(!strcmp(g_usb_state, "mounted")) {
		snprintf(buf, sizeof(buf), "On /media/usb (%s) - Enter to eject",
								g_usb_fs);
		return net_dup(buf);
	}
	if(!strcmp(g_usb_state, "present")) {
		if(g_usb_msg[0]) {
			snprintf(buf, sizeof(buf), "%s: %s", g_usb_info,
								g_usb_msg);
		} else {
			snprintf(buf, sizeof(buf), "%s - Enter to mount",
								g_usb_info);
		}
		return net_dup(buf);
	}
	return net_dup("No USB drive");
}

// Main menu title line: "IP address: 192.168.1.20 (wlan0)"
//  (cfg_net_ip() remembers what it showed, so the menu can tell later
//  whether the IP changed and the line needs drawing again)
char *
cfg_net_ip_line(void)
{
	char	*ip, *out;
	char	buf[256];

	ip = cfg_net_ip(1);
	if(!ip) {
		return net_dup("");
	}
	cfg_strncpy(g_net_ip_shown, g_net_ip, sizeof(g_net_ip_shown));
	snprintf(buf, sizeof(buf), "IP address: %s", ip);
	free(ip);
	out = net_dup(buf);
	return out;
}

// 1 if the IP addresses are not the ones last drawn in the main menu
int
cfg_net_ip_changed(void)
{
	net_update_status();
	return strcmp(g_net_ip, g_net_ip_shown) != 0;
}

#endif	/* __linux__ */

#ifdef __linux__
// F4 Video "Disable splash" changed: set DISABLE_HDMI in the Pi 4
//  bootloader EEPROM (kegs-net splash 1|0)
void
cfg_splash_changed()
{
	unlink(NET_STATE_DIR "/eeprom");
	net_run("splash", g_cfg_disable_splash ? "1" : "0", 0, 0, 0);
}

char *
cfg_splash_status(int get_status)
{
	char	buf[200];
	FILE	*fp;
	int	len;

	if(!get_status) {
		return 0;
	}
	buf[0] = 0;
	fp = fopen(NET_STATE_DIR "/eeprom", "r");
	if(fp) {
		if(!fgets(buf, sizeof(buf), fp)) {
			buf[0] = 0;
		}
		fclose(fp);
	}
	len = (int)strlen(buf);
	while(len && ((buf[len - 1] == '\n') || (buf[len - 1] == '\r'))) {
		buf[--len] = 0;
	}
	if(!strcmp(buf, "ok")) {
		return net_dup("Saved - turn the Pi off and on twice");
	}
	if(!strcmp(buf, "working")) {
		return net_dup("Writing...");
	}
	if(buf[0]) {
		return net_dup(buf);
	}
	return net_dup("Pi 4 boot screen (before GS40 starts)");
}
#endif
