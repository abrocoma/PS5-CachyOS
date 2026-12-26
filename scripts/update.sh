#!/bin/sh
# PS5 CachyOS: bring an existing install up to the newest release, no reflash.
#
# Update:   curl -fsSL https://raw.githubusercontent.com/abrocoma/PS5-CachyOS/main/scripts/update.sh | sh
# Undo:     curl -fsSL https://raw.githubusercontent.com/abrocoma/PS5-CachyOS/main/scripts/update.sh | sh -s -- --rollback
#
# Run it as your normal user, NOT with sudo (it asks for the password itself).
# It runs, in order:
#   1. update-kernel.sh   newest PS5 kernel + modules + Wi-Fi driver (+ 12-bit colour fix)
#   2. Fixes:            12-bit colour script only on FLAVA3 (PS5 Slim / VERDE got a colour tint),
#                         Wi-Fi after a warm restart (kexec)
#   3. update-extras.sh   Gaming Mode launcher (refresh rate in Steam, HDR on PS5 Fat/Pro, no Steam
#                         update loop, performance overlay), desktop Steam -steamos3 override,
#                         16-thread shader pre-caching, 12-bit colour default,
#                         lock-screen keyboard
#   4. FreeSync + 1080p 144 Hz boot options (asks first)
#   5. Rest mode:         Sleep only when rest mode works (ps5-sleep-check), display refresh after
#                         a wake; asks to turn rest mode on (experimental, default no, system
#                         software 3.00-13.60), then shows whether the kernel took it
#   6. quiet-fan.sh       quieter fan curve + SoC Temp in the panel (asks first, default no)
#   7. Updater:           "Update PS5 CachyOS" icon (runs this script) + a daily check that
#                         shows a notification when a newer kernel is out
#   8. System packages:   pacman -Syu + flatpak update + lists new .pacnew files (asks first)
#   Then optional extras not yet installed (one key each): CPU boost (ps5-linux-tools),
#   Cloudflare DNS, PS5 Hardware Control app (NotHavocc),
#   KDE apps (Kate, KDE Connect, Ark, Gwenview, Okular).
# Steps 1-7 keep backups, so --rollback undoes them (package updates in step 8 can't be undone).
set -u

R=https://raw.githubusercontent.com/abrocoma/PS5-CachyOS/main/scripts
BOOT=${PS5_BOOT:-/boot/efi}
CMD="$BOOT/cmdline.txt"
OPTS="hdmi.vrr=1 hdmi.extended_tmds=1"

die() { echo "ERROR: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

# One line per step; everything the steps print goes to the log.
LOG="$HOME/.cache/ps5-update.log"
RULE='──────────────────────────────────────────────────────────────'
if [ -t 1 ]; then
	GRN=$(printf '\033[32m'); RED=$(printf '\033[31m'); YEL=$(printf '\033[33m')
	BLD=$(printf '\033[1m'); DIM=$(printf '\033[2m'); OFF=$(printf '\033[0m'); CL=$(printf '\r\033[K')
	BLU=$(printf '\033[38;5;33m')
else
	GRN= RED= YEL= BLD= DIM= OFF= CL= BLU=
fi
line() { printf '%s  %s%s%s %-20s %s' "$CL" "$1" "$2" "$OFF" "$3" "$4"; }
busy() { line "$DIM" "…" "$1" "$2"; }
ok()   { line "$GRN" "✓" "$1" "$2"; echo; }
bad()  { line "$RED" "✗" "$1" "$2"; echo; }
skip() { line "$DIM" "–" "$1" "$2"; echo; }
# run <step> <command...>: output to the log under a marker for that step
run() { s=$1; shift; printf '\n===== %s =====\n' "$s" >> "$LOG"; "$@" >> "$LOG" 2>&1 </dev/null; }
# what <step> printed (for checks and error output)
out() { awk -v m="===== $1 =====" '$0 == m { b = ""; on = 1; next } /^===== / { on = 0 } on { b = b $0 "\n" } END { printf "%s", b }' "$LOG"; }
# the last lines of a failed step, under its line
why() { out "$1" | grep -v '^[[:space:]]*$' | tail -n 6 | sed "s/^/      $DIM/; s/\$/$OFF/"; }
# pacman's progress from the log, on the step's line, until it's killed (only in a terminal)
pkg_progress() {
	while sleep 1; do
		out Packages | awk '
			/^Packages \(/ { split($2, a, /[()]/); t = a[2] }
			/^ .* downloading\.\.\.$/ && t { d++ }
			/^(upgrading|installing|reinstalling|downgrading) .*\.\.\.$/ { i++; p = $2; sub(/\.\.\.$/, "", p) }
			END { if (i) print "installing " i "/" t ": " p; else if (d) print "downloading " d "/" t }' |
		while IFS= read -r m; do busy "System packages" "$(printf '%.60s' "$m")"; done
	done
}
# The header: title and intro on the left, PS5 logo and this console's info on the right.
# Narrow windows: no logo; very narrow: the info goes under the title.
header() {
	gpu=$(cat /sys/class/drm/card*/device/device 2>/dev/null | head -1)
	ic=$(journalctl -k -b --no-pager 2>/dev/null | sed -n 's/.*HDMI IC Type \[\([A-Za-z0-9]*\)\].*/\1/p' | head -1)
	if [ "$gpu" = 0x13da ]; then model="PS5 Pro"; elif [ "$ic" = VERDE ]; then model="PS5 Slim"; elif [ "$ic" = FLAVA3 ]; then model="PS5 Fat"; else model="PS5"; fi
	[ -n "$ic" ] && model="$model ($ic HDMI)"
	kern=$(uname -r); [ "$kern" = "${new:-}" ] && kern="$kern$kd"
	plasma=$(plasmashell --version 2>/dev/null | sed -n 's/^plasmashell /KDE Plasma /p')
	mem=$(free -h --si 2>/dev/null | awk '/^Mem:/ { print $3 " / " $2 }')
	disk=$(df -h --output=used,size / 2>/dev/null | awk 'NR == 2 { print $1 " / " $2 }')
	up=$(uptime -p 2>/dev/null | sed 's/^up //')
	# one colour per label (256-colour codes; empty without a terminal)
	if [ -n "$OFF" ]; then
		cK=$(printf '\033[38;5;135m'); cD=$(printf '\033[38;5;114m'); cM=$(printf '\033[38;5;220m')
		cS=$(printf '\033[38;5;208m'); cU=$(printf '\033[38;5;211m')
	else
		cK= cD= cM= cS= cU=
	fi
	cols=$( (stty size </dev/tty) 2>/dev/null | awk '{ print $2 }'); [ -n "$cols" ] || cols=80
	# left: plain text + its style; right: logo + info
	set -- \
		"PS5 CachyOS Updater"                  "$BLD" "██████  ███████ ███████" "$BLD$model$OFF" \
		"github.com/abrocoma/PS5-CachyOS"      "$BLU" "██   ██ ██      ██     " "${cK}Kernel$OFF   $kern" \
		""                                     ""     "██████  ███████ ███████" "${cD}Desktop$OFF  ${plasma:-KDE Plasma}" \
		"Kernel, fixes, extras, packages."     "$DIM" "██           ██      ██" "${cM}Memory$OFF   $mem" \
		"Your files and settings stay as"      "$DIM" "██      ███████ ███████" "${cS}Disk$OFF     $disk" \
		"they are."                            "$DIM" "                       " "${cU}Uptime$OFF   $up"
	if [ "$cols" -ge 104 ]; then
		while [ $# -ge 4 ]; do printf '  %s%-34s%s %s│%s  %s%s%s   %s\n' "$2" "$1" "$OFF" "$DIM" "$OFF" "$BLU" "$3" "$OFF" "$4"; shift 4; done
	else
		# not wide enough for three columns: the logo goes on top
		printf '  %s%s%s\n' "$BLU" "██████  ███████ ███████" "$OFF" "$BLU" "██   ██ ██      ██     " "$OFF" \
			"$BLU" "██████  ███████ ███████" "$OFF" "$BLU" "██           ██      ██" "$OFF" "$BLU" "██      ███████ ███████" "$OFF"
		echo
	fi
	if [ "$cols" -ge 104 ]; then
		:
	elif [ "$cols" -ge 74 ]; then
		while [ $# -ge 4 ]; do printf '  %s%-34s%s %s│%s  %s\n' "$2" "$1" "$OFF" "$DIM" "$OFF" "$4"; shift 4; done
	else
		while [ $# -ge 4 ]; do printf '  %s%s%s\n' "$2" "$1" "$OFF"; shift 4; done
		echo
		printf '  %s\n' "$BLD$model$OFF" "${cK}Kernel$OFF   $kern" "${cD}Desktop$OFF  ${plasma:-KDE Plasma}" "${cM}Memory$OFF   $mem" "${cS}Disk$OFF     $disk" "${cU}Uptime$OFF   $up"
	fi
	w=$cols; [ "$w" -gt 100 ] && w=100
	printf '%s%s%s\n\n' "$DIM" "$(printf '%*s' "$((w - 2))" '' | sed 's/ /─/g' | sed 's/^/  /')" "$OFF"
}
# One key from the keyboard (also when this script itself is piped in): enter, esc or the character.
key() {
	old=$(stty -g </dev/tty 2>/dev/null) || { echo none; return; }
	stty -icanon -echo min 1 time 0 </dev/tty
	k=$(dd bs=1 count=1 </dev/tty 2>/dev/null | od -An -c | tr -d ' ')
	# arrow keys etc. send more right after Esc: read and drop it, and don't count it as Esc
	stty min 0 time 1 </dev/tty; more=$(dd bs=16 count=1 </dev/tty 2>/dev/null | od -An -c | tr -d ' ')
	stty "$old" </dev/tty
	case "$k" in '\n'|'\r') echo enter ;; 033) [ -z "$more" ] && echo esc || echo other ;; *) echo "$k" ;; esac
}
ask() { # ask "question" default(y|n, used only without a keyboard)
	printf '%s  %s?%s %s\n\n    %sEnter = continue    Esc = abort%s' "$CL" "$YEL" "$OFF" "$1" "$DIM" "$OFF"
	while :; do
		case $(key) in
		enter|y|Y) a=0; break ;;
		esc|n|N) a=1; break ;;
		none) [ "$2" = y ] && a=0 || a=1; break ;;
		esac
	done
	# remove the question again; the step's result line takes its place
	if [ -n "$CL" ]; then printf '\r\033[K\033[1A\r\033[K\033[1A\r\033[K'; else echo; fi
	return $a
}
# ?t=<time>: skip GitHub's 5-minute cache, so a fix is used right after it's pushed
fetch() { curl -fsSL "$R/$1?t=$(date +%s)" || die "couldn't download $1 (are you online?)"; }

DESK=$(xdg-user-dir DESKTOP 2>/dev/null || true); [ -n "$DESK" ] && [ "$DESK" != "$HOME" ] || DESK="$HOME/Desktop"
UBIN="$HOME/.local/bin"; UNIT="$HOME/.config/systemd/user"; APPS="$HOME/.local/share/applications"

install_updater() {
	mkdir -p "$UBIN" "$UNIT" "$APPS" "$DESK"
	cat > "$UBIN/ps5-update" <<PS5EOF
#!/bin/sh
# Runs the newest PS5 CachyOS updater from GitHub.
# The icon opens this Konsole window with its own, read-only state folder, so it always opens at
# the icon's 104 x 32 instead of the last size; don't pass that folder on to the update itself.
unset XDG_STATE_HOME
curl -fsSL "$R/update.sh?t=\$(date +%s)" | sh
echo
printf "\nPress any key to close"
old=\$(stty -g </dev/tty 2>/dev/null) && stty -icanon -echo min 1 time 0 </dev/tty
dd bs=1 count=1 </dev/tty >/dev/null 2>&1
[ -n "\$old" ] && stty "\$old" </dev/tty
PS5EOF
	cat > "$UBIN/ps5-update-check" <<'PS5EOF'
#!/bin/sh
# Shows a notification when the repo's PS5 kernel differs from the running one (once per version).
# No version ordering: kernel names end in a commit hash (sort -V ranks pb33e above p1472).
new=$(curl -fsSL --max-time 30 https://raw.githubusercontent.com/abrocoma/PS5-CachyOS/main/scripts/update-kernel.sh | sed -n 's/^KVER=//p' | head -1)
cur=$(uname -r)
[ -n "$new" ] && [ "$new" != "$cur" ] || exit 0
seen="$HOME/.cache/ps5-update-notified"
[ "$(cat "$seen" 2>/dev/null)" = "$new" ] && exit 0
mkdir -p "$HOME/.cache"
notify-send -a "PS5 CachyOS" -i system-software-update "PS5 CachyOS update available" \
	"Kernel $new is out (you have $cur). Open \"Update PS5 CachyOS\" on the desktop." && echo "$new" > "$seen"
PS5EOF
	chmod 755 "$UBIN/ps5-update" "$UBIN/ps5-update-check"
	# read-only state folder for the updater's Konsole window: it can't remember a size
	st="$HOME/.local/state/ps5-update"
	mkdir -p "$st"; chmod 755 "$st"; rm -f "$st/konsolestaterc"; chmod 555 "$st"
	# Breeze's update icon, framed tighter so it's as big as the other desktop icons
	mkdir -p "$HOME/.local/share/icons"
	cat > "$HOME/.local/share/icons/ps5-update-circle.svg" <<'PS5EOF'
<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" id="svg7" version="1.1" viewBox="3 3 18 18" width="24" height="24">
  <defs id="defs3">
    <style type="text/css" id="current-color-scheme">.ColorScheme-Text { color: #fcfcfc; } </style>
  </defs>
  <g transform="translate(1,1)">
    <path id="path842" d="m11 3a8 8 0 0 0-8 8h1a7 7 0 0 1 7-7 7 7 0 0 1 7 7 7 7 0 0 1-7 7 7 7 0 0 1-6.3105469-4h2.3105469v-1h-2.6972656-1.0332032-0.2695312v1 3h1v-2.195312a8 8 0 0 0 7 4.195312 8 8 0 0 0 8-8 8 8 0 0 0-8-8zm0 3-4 4h2v5h4v-5h2l-4-4z" class="ColorScheme-Text" fill="currentColor" stroke-linecap="round" style="paint-order:markers fill stroke"/>
  </g>
</svg>
PS5EOF
	for f in "$DESK/ps5-update.desktop" "$APPS/ps5-update.desktop"; do
		cat > "$f" <<PS5EOF
[Desktop Entry]
Type=Application
Name=Update PS5 CachyOS
Comment=Install the newest PS5 kernel, fixes, extras and system updates
Exec=env XDG_STATE_HOME=$HOME/.local/state/ps5-update konsole --hide-menubar --hide-tabbar --hide-toolbars -p TerminalColumns=104 -p TerminalRows=32 -p "LocalTabTitleFormat=PS5 CachyOS Updater" -e $UBIN/ps5-update
Icon=$HOME/.local/share/icons/ps5-update-circle.svg
Terminal=false
Categories=System;
PS5EOF
		chmod 755 "$f"
	done
	cat > "$UNIT/ps5-update-check.service" <<PS5EOF
[Unit]
Description=Check for a newer PS5 CachyOS kernel
[Service]
Type=oneshot
ExecStart=$UBIN/ps5-update-check
PS5EOF
	cat > "$UNIT/ps5-update-check.timer" <<'PS5EOF'
[Unit]
Description=Daily check for a newer PS5 CachyOS kernel
[Timer]
OnActiveSec=3min
OnUnitActiveSec=1d
Persistent=true
[Install]
WantedBy=timers.target
PS5EOF
	systemctl --user daemon-reload 2>/dev/null
	systemctl --user enable --now ps5-update-check.timer >/dev/null 2>&1 &&
		echo "Added the \"Update PS5 CachyOS\" icon and a daily update check." ||
		echo "Added the \"Update PS5 CachyOS\" icon (the daily check couldn't be switched on)."
}

remove_updater() {
	systemctl --user disable --now ps5-update-check.timer >/dev/null 2>&1
	rm -f "$UNIT/ps5-update-check.service" "$UNIT/ps5-update-check.timer" "$UBIN/ps5-update" "$UBIN/ps5-update-check" \
		"$DESK/ps5-update.desktop" "$APPS/ps5-update.desktop" "$HOME/.cache/ps5-update-notified" \
		"$HOME/.local/share/icons/ps5-update-circle.svg"
	[ -d "$HOME/.local/state/ps5-update" ] && chmod 755 "$HOME/.local/state/ps5-update" && rm -rf "$HOME/.local/state/ps5-update"
	systemctl --user daemon-reload 2>/dev/null
	echo "Removed the updater icon and the daily check."
}

# Run the kernel script as root. sudo drops environment variables, so pass PS5_BOOT on
# when it's set (e.g. PS5_BOOT=/boot/efi sh update.sh to skip the same-drive check).
kernel_sh() {
	if [ -n "${PS5_BOOT:-}" ]; then sudo env PS5_BOOT="$PS5_BOOT" sh "$@"; else sudo sh "$@"; fi
}

[ "$(id -u)" != 0 ] || die "run it as your normal user, without sudo (it asks for the password itself)."
grep -q 'console=ttyTitania0' /proc/cmdline || die "this doesn't look like Linux on a PS5. Nothing changed."
command -v curl >/dev/null || die "'curl' is missing. Install it with: sudo pacman -S curl"

if [ "${1:-}" = "--rollback" ]; then
	echo "Undoing the update (password needed)..."
	sudo -v || exit 1
	say "Kernel"
	fetch update-kernel.sh | kernel_sh -s -- --rollback
	say "Gaming Mode extras"
	fetch update-extras.sh | sudo sh -s -- --rollback
	[ -f /usr/local/bin/ps5-color-depth.bak-update ] && sudo mv /usr/local/bin/ps5-color-depth.bak-update /usr/local/bin/ps5-color-depth && echo "Colour script restored."
	if [ -f /etc/modprobe.d/ps5-wifi-order.conf ]; then
		say "Wi-Fi start"
		sudo rm -f /etc/modprobe.d/ps5-wifi-order.conf
		[ -f /usr/local/sbin/ps5-stage-firmware.bak-update ] && sudo mv /usr/local/sbin/ps5-stage-firmware.bak-update /usr/local/sbin/ps5-stage-firmware
		echo "Wi-Fi start restored."
	fi
	if [ -f "$CMD.bak-update" ]; then
		say "Boot options"
		sudo cp "$CMD.bak-update" "$CMD" && echo "Boot options restored."
	fi
	if grep -q 'S3_RESUME_ENABLED=1' "$CMD" 2>/dev/null || [ -e /usr/local/sbin/ps5-sleep-check ]; then
		say "Rest mode"
		sudo sed -i 's/ S3_RESUME_ENABLED=1//' "$CMD"
		sudo systemctl disable ps5-sleep-check.service 2>/dev/null
		sudo rm -f /usr/local/sbin/ps5-sleep-check /etc/systemd/system/ps5-sleep-check.service \
			/usr/lib/systemd/system-sleep/ps5-vt-refresh /run/systemd/sleep.conf.d/ps5-no-suspend.conf
		echo "Rest mode off, its files removed."
	fi
	if [ -x /usr/local/sbin/ps5-fan-curve ] && ask "Also remove the quiet fan curve?" n; then
		fetch quiet-fan.sh | sh -s -- --remove
	fi
	say "Updater"
	remove_updater
	echo "Note: system packages and Flatpak apps updated in step 8/8 cannot be undone."
	echo; echo "Done. Restart to boot the previous kernel."
	exit 0
fi

[ -t 1 ] && printf '\033[H\033[2J'
echo   # a little room above the header
# newest kernel version and date from the repo (also shown in the header)
ks=$(curl -fsSL --max-time 30 "$R/update-kernel.sh" 2>/dev/null)
new=$(printf '%s\n' "$ks" | sed -n 's/^KVER=//p' | head -1)
kdate=$(printf '%s\n' "$ks" | sed -n 's/^KDATE="\([^"]*\)".*/\1/p' | head -1)
kd=${kdate:+, $kdate}   # ", 20 Nov 2026" when the repo says it
header
sudo -v || exit 1
T0=$(date +%s)
# keep sudo alive through long steps
( while sleep 50; do sudo -n -v 2>/dev/null || exit 0; done ) &
KEEP=$!
PROG=
trap 'kill $KEEP $PROG 2>/dev/null' EXIT
mkdir -p "$HOME/.cache"
echo "PS5 CachyOS update, $(date)" > "$LOG"
echo
RESTART=0

# 1. Kernel
KFAIL=0
if [ -n "$new" ] && [ "$new" != "$(uname -r)" ]; then busy "Kernel" "installing $new (1-3 min)"; else busy "Kernel" "checking"; fi
kernel_step() { fetch update-kernel.sh | kernel_sh; }
if run Kernel kernel_step; then
	if out Kernel | grep -q '^Done: kernel'; then
		ok "Kernel" "updated to $new$kd"; RESTART=1
	elif out Kernel | grep -q 'already on the newest kernel'; then
		if [ "$(uname -r)" = "$new" ]; then ok "Kernel" "up to date ($new$kd)"; else ok "Kernel" "up to date ($(uname -r))"; fi
	else
		ok "Kernel" "done"
	fi
else
	KFAIL=1
	bad "Kernel" "failed, your current kernel stays"; why Kernel
fi

# 2. Fixes
busy "Fixes" "checking"
CD=/usr/local/bin/ps5-color-depth
fixes_step() {
	[ -f "$CD" ] || { echo "no colour script"; return 0; }
	fetch files/ps5-color-depth > /tmp/ps5-color-depth.new || return 1
	if ! cmp -s /tmp/ps5-color-depth.new "$CD"; then
		sudo cp "$CD" "$CD.bak-update" && sudo install -m 755 /tmp/ps5-color-depth.new "$CD" && echo "colour script updated"
	fi
	rm -f /tmp/ps5-color-depth.new
}
# Wi-Fi after a warm restart: the chip has lost its PCI addresses and locks up when udev loads the
# driver before they are back. ps5-stage-firmware puts them back and then loads the driver, so
# udev has to leave it alone. Only where that script is the known one and runs at every start.
SF=/usr/local/sbin/ps5-stage-firmware
WO=/etc/modprobe.d/ps5-wifi-order.conf
wifi_step() {
	{ [ -f "$SF" ] && grep -q '^modprobe moal' "$SF" && systemctl is-enabled -q ps5-stage-firmware.service; } ||
		{ echo "no ps5-stage-firmware service"; return 0; }
	command -v setpci >/dev/null || { echo "setpci (pciutils) is missing"; return 1; }
	for f in ps5-stage-firmware ps5-wifi-order.conf; do fetch "files/$f" > "/tmp/$f.new" && [ -s "/tmp/$f.new" ] || return 1; done
	sh -n /tmp/ps5-stage-firmware.new || return 1
	w=
	# the script first: with only the blacklist nothing would put the addresses back
	if ! cmp -s /tmp/ps5-stage-firmware.new "$SF"; then
		{ [ -f "$SF.bak-update" ] || sudo cp -p "$SF" "$SF.bak-update"; } && sudo install -m 755 /tmp/ps5-stage-firmware.new "$SF" || return 1
		w=1
	fi
	if ! cmp -s /tmp/ps5-wifi-order.conf.new "$WO"; then
		sudo install -m 644 /tmp/ps5-wifi-order.conf.new "$WO" || return 1
		w=1
	fi
	rm -f /tmp/ps5-stage-firmware.new /tmp/ps5-wifi-order.conf.new
	[ -z "$w" ] || echo "Wi-Fi start fixed"
}
FIXED= FIXBAD=
run Fixes fixes_step || FIXBAD=Fixes
out Fixes | grep -q 'colour script updated' && FIXED="colour script updated"
run WiFi wifi_step || FIXBAD="$FIXBAD WiFi"
out WiFi | grep -q 'Wi-Fi start fixed' && FIXED="${FIXED:+$FIXED, }Wi-Fi after a warm restart"
if [ -n "$FIXBAD" ]; then
	bad "Fixes" "failed"; for f in $FIXBAD; do why "$f"; done
else
	ok "Fixes" "${FIXED:-nothing to fix}"
fi

# 3. Gaming Mode and Steam extras
busy "Gaming Mode extras" "checking"
extras_step() { fetch update-extras.sh | sudo sh; }
if run Extras extras_step; then
	ok "Gaming Mode extras" "up to date"
elif out Extras | grep -q "doesn't have the SteamOS-style Gaming Mode"; then
	skip "Gaming Mode extras" "not used on this install"
else
	bad "Gaming Mode extras" "failed"; why Extras
fi

# 4. FreeSync and 1080p 144 Hz
if grep -q 'hdmi.vrr=1' "$CMD" 2>/dev/null; then
	ok "FreeSync, 144 Hz" "on"
elif [ ! -f "$CMD" ]; then
	skip "FreeSync, 144 Hz" "$CMD not found"
elif ask "Turn on FreeSync (VRR) and 1080p 144 Hz? Safe to leave on." y; then
	if sudo cp "$CMD" "$CMD.bak-update" && sudo sed -i "1s/[[:space:]]*\$/ $OPTS/" "$CMD"; then
		ok "FreeSync, 144 Hz" "turned on"; RESTART=1
	else
		bad "FreeSync, 144 Hz" "couldn't change $CMD"
	fi
else
	skip "FreeSync, 144 Hz" "aborted (stays off)"
fi

# 5. Rest mode (experimental, optional). The kernel decides: it offers rest mode (mem_sleep
#    "deep") only with S3_RESUME_ENABLED=1 on a system software version it has offsets for.
#    Sleep stays hidden whenever rest mode isn't available (ps5-sleep-check), so nobody lands
#    in suspend to idle, which is untested on the PS5.
REST_FW="3.00-13.60"
rest_files() {
	for f in ps5-sleep-check ps5-sleep-check.service ps5-vt-refresh; do
		fetch "files/$f" > "/tmp/$f.new" || return 1
	done
	sudo install -m 755 /tmp/ps5-sleep-check.new /usr/local/sbin/ps5-sleep-check &&
	sudo install -m 644 /tmp/ps5-sleep-check.service.new /etc/systemd/system/ps5-sleep-check.service &&
	sudo install -D -m 755 /tmp/ps5-vt-refresh.new /usr/lib/systemd/system-sleep/ps5-vt-refresh &&
	sudo systemctl daemon-reload && sudo systemctl enable --now ps5-sleep-check.service || return 1
	rm -f /tmp/ps5-sleep-check.new /tmp/ps5-sleep-check.service.new /tmp/ps5-vt-refresh.new
}
# a kernel with rest-mode support runs now, or was just installed (7.3.8-pc8fe5 and newer)
if [ -e /sys/power/mem_sleep ] || { [ "$KFAIL" = 0 ] && out Kernel | grep -q '^Done: kernel'; }; then
	run Rest rest_files || { bad "Rest mode" "couldn't install its files"; why Rest; }
	if grep -q 'S3_RESUME_ENABLED=1' "$CMD" 2>/dev/null; then
		fw=$(sudo dmesg 2>/dev/null | sed -n 's/.*no offsets\{0,1\} for system software \([0-9.]*\).*/\1/p' | tail -1)
		if grep -qF "[deep]" /sys/power/mem_sleep 2>/dev/null; then
			ok "Rest mode" "on: Sleep in the menu, wake with the power or PS button"
		elif [ -n "$fw" ]; then
			skip "Rest mode" "not supported on system software $fw (works on $REST_FW)"
		else
			ok "Rest mode" "on after a restart"; RESTART=1
		fi
	elif [ ! -f "$CMD" ]; then
		skip "Rest mode" "$CMD not found"
	elif ask "Turn on rest mode (experimental)? Sleep keeps your session; wake with the power or PS button. PS5 system software $REST_FW only" n; then
		if sudo cp "$CMD" "$CMD.bak-rest" && sudo sed -i "1s/[[:space:]]*\$/ S3_RESUME_ENABLED=1/" "$CMD"; then
			ok "Rest mode" "turned on (after a restart)"; RESTART=1
		else
			bad "Rest mode" "couldn't change $CMD"
		fi
	else
		skip "Rest mode" "off (Sleep stays hidden)"
	fi
fi

# 6. Quiet fan curve (optional)
if [ -x /usr/local/sbin/ps5-fan-curve ]; then
	ok "Quiet fan curve" "on"
elif ask "Install the quieter fan curve? The console runs warmer in games." n; then
	busy "Quiet fan curve" "installing"
	fan_step() { fetch quiet-fan.sh | sh; }
	if run Fan fan_step; then ok "Quiet fan curve" "installed"; else bad "Quiet fan curve" "failed"; why Fan; fi
else
	skip "Quiet fan curve" "aborted (kernel default curve)"
fi

# 7. Updater icon + daily check
if run Updater install_updater; then ok "Updater" "icon and daily check"; else bad "Updater" "failed"; why Updater; fi

# 8. System packages and apps
if ask "Update system packages and apps now? Takes a few minutes." y; then
	busy "System packages" "updating (a few minutes)"
	PROG=
	if [ -n "$CL" ]; then pkg_progress & PROG=$!; fi
	run Packages sudo pacman -Syu --noconfirm --needed mangohud lib32-mangohud; rc=$?
	[ -n "$PROG" ] && { kill "$PROG" 2>/dev/null; wait "$PROG" 2>/dev/null; }
	if [ "$rc" = 0 ]; then
		n=$(out Packages | sed -n 's/^Packages (\([0-9]*\)).*/\1/p' | head -1)
		tot=$(pacman -Qq 2>/dev/null | grep -c .)
		if [ -n "$n" ]; then ok "System packages" "$n updated ($tot installed)"; else ok "System packages" "up to date ($tot installed)"; fi
	else
		bad "System packages" "failed (run 'sudo pacman -Syu' to see why)"; why Packages
	fi
	if command -v flatpak >/dev/null 2>&1; then
		busy "Flatpak apps" "updating"
		# what will change, counted before the update; the installed apps by name
		ua=$(flatpak remote-ls --updates --app --columns=application 2>/dev/null | grep -c .)
		ur=$(flatpak remote-ls --updates --runtime --columns=application 2>/dev/null | grep -c .)
		na=$(flatpak list --app --columns=name 2>/dev/null | grep -c .)
		names=$(flatpak list --app --columns=name 2>/dev/null | head -n 4 | paste -sd, - | sed 's/,/, /g')
		[ "$na" -gt 4 ] && names="$names, …"
		if run Flatpak flatpak update -y --noninteractive; then
			if [ "$na" = 0 ]; then
				ok "Flatpak apps" "none installed"
			elif [ $((ua + ur)) = 0 ] || out Flatpak | grep -qi 'nothing to'; then
				ok "Flatpak apps" "up to date: $na apps ($names)"
			else
				ok "Flatpak apps" "$ua apps + $ur runtimes updated ($na apps: $names)"
			fi
		else
			bad "Flatpak apps" "failed"; why Flatpak
		fi
	fi
	pacnew=$(find /etc -name '*.pacnew' -newermt '-1 hour' 2>/dev/null || true)
	if [ -n "$pacnew" ]; then
		printf '\n===== New .pacnew files =====\n%s\n' "$pacnew" >> "$LOG"
		line "$YEL" "!" "Config files" "$(printf '%s\n' "$pacnew" | grep -c .) new .pacnew file(s), listed in the log"; echo
	fi
else
	skip "System packages" "aborted"
fi

# Optional extras, only offered while they're not installed. One key each, Enter = done.
# kernels with ps5-linux-patches 730b80e+ run the fan themselves (hwmon ps5_fan); ps5fan would override that
kfan()     { grep -qx ps5_fan /sys/class/hwmon/hwmon*/name 2>/dev/null; }
has_boost() { systemctl is-enabled -q ps5boost 2>/dev/null; }
# only the connections in use: an old, unused profile without it shouldn't bring the question back
has_dns() {
	n=0
	for c in $(nmcli -t -f UUID,TYPE con show --active 2>/dev/null | grep -E ':(802-3-ethernet|802-11-wireless)$' | cut -d: -f1); do
		nmcli -g ipv4.dns con show "$c" | grep -q '1\.1\.1\.1' || return 1
		n=1
	done
	[ $n = 1 ]
}
KDE_APPS="kate kdeconnect ark gwenview okular"
# an app counts as there when installed with pacman or as a Flatpak; KWrite counts as a text editor too
have_app() {
	pacman -Q "$1" >/dev/null 2>&1 && return 0
	case $1 in
	kate) pacman -Q kwrite >/dev/null 2>&1 || flatpak info org.kde.kate >/dev/null 2>&1 || flatpak info org.kde.kwrite >/dev/null 2>&1 ;;
	*) flatpak info "org.kde.$1" >/dev/null 2>&1 ;;
	esac
}
missing_apps() { m=; for a in $KDE_APPS; do have_app "$a" || m="$m $a"; done; echo $m; }
app_names() { echo "$1" | sed 's/ /, /g; s/kate/Kate/; s/kdeconnect/KDE Connect/; s/ark/Ark/; s/gwenview/Gwenview/; s/okular/Okular/'; }
has_hwcon() { [ -x /usr/local/bin/ps5-hwcon-gui ]; }
# installed hwcon version (from its own source, no file of ours) and the newest release tag
hwcon_have() { sed -n 's/^__version__ = "\(.*\)"/\1/p' /opt/ps5-hwcon-gui/src/ps5hwcon/__init__.py 2>/dev/null; }
hwcon_latest() {
	curl -fsS --max-time 10 https://api.github.com/repos/NotHavocc/ps5-hwcon-gui/releases/latest 2>/dev/null |
		sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1
}
# HWCON_NEW = newer release tag when the installed app is older, else empty
HWCON_NEW=
if has_hwcon; then
	hv=$(hwcon_have); ht=$(hwcon_latest)
	if [ -n "$hv" ] && [ -n "$ht" ] && [ "${ht#v}" != "$hv" ] &&
		[ "$(printf '%s\n%s\n' "$hv" "${ht#v}" | sort -V | tail -n 1)" = "${ht#v}" ]; then
		HWCON_NEW=$ht
	fi
fi
# ps5-linux-tools builds ps5_control with make + a C compiler; the image has neither
boost_step() {
	{ command -v make >/dev/null && command -v cc >/dev/null && command -v git >/dev/null; } ||
		sudo pacman -S --needed --noconfirm make gcc git || return 1
	d=$(mktemp -d) && git clone -q --depth 1 https://github.com/ps5-linux/ps5-linux-tools "$d/src" &&
		(cd "$d/src" && sudo ./install.sh) || { rm -rf "$d"; return 1; }
	rm -rf "$d"
	if kfan; then
		sudo systemctl disable --now ps5fan 2>/dev/null || true   # the kernel's fan curve stays in charge
		sudo systemctl enable --now ps5boost
	else
		sudo systemctl enable --now ps5fan ps5boost
	fi
}
dns_step() {
	nmcli -t -f UUID,TYPE,NAME con show | grep -E '^[^:]+:(802-3-ethernet|802-11-wireless):' |
	while IFS=: read -r uuid type name; do
		sudo nmcli con mod "$uuid" ipv4.dns "1.1.1.1 1.0.0.1" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes &&
			echo "DNS set on $name" || exit 1
	done || return 1
	nmcli -t -f DEVICE,TYPE,STATE device | while IFS=: read -r dev type state; do
		case "$type:$state" in ethernet:connected|wifi:connected) sudo nmcli device reapply "$dev" >/dev/null ;; esac
	done
}
# NotHavocc's PS5 Hardware Control (github.com/NotHavocc/ps5-hwcon-gui). --force: its CPU page
# needs a kernel with a cpufreq driver; without one the rest of the app still works.
hwcon_step() {
	command -v git >/dev/null || sudo pacman -S --needed --noconfirm git || return 1
	d=$(mktemp -d) && git -c advice.detachedHead=false clone -q --depth 1 ${HWCON_NEW:+--branch "$HWCON_NEW"} https://github.com/NotHavocc/ps5-hwcon-gui "$d/src" &&
		(cd "$d/src" && bash ./install.sh --force) || { rm -rf "$d"; return 1; }
	rm -rf "$d"
}
while :; do
	menu=
	keys=
	has_boost || { menu="$menu\n    [b]  CPU boost (ps5boost)"; keys="$keys b"; }
	has_dns   || { menu="$menu\n    [d]  Faster website loading (Cloudflare DNS 1.1.1.1)"; keys="$keys d"; }
	if ! has_hwcon; then menu="$menu\n    [h]  PS5 Hardware Control app by NotHavocc (fan, temps, GPU, LED)"; keys="$keys h"
	elif [ -n "$HWCON_NEW" ]; then menu="$menu\n    [h]  Update PS5 Hardware Control: $(hwcon_have) -> ${HWCON_NEW#v} (settings kept)"; keys="$keys h"; fi
	APPS=$(missing_apps)
	[ -z "$APPS" ] || { menu="$menu\n    [k]  KDE apps: $(app_names "$APPS")"; keys="$keys k"; }
	# "b, d or h" from the keys still on offer
	keylist=$(echo $keys | sed 's/ /, /g; s/\(.*\), /\1 or /')
	[ -n "$menu" ] || break
	n=$(printf "$menu" | grep -c .)
	printf "%s\n  %sOptional extras (not installed yet)%s$menu\n\n    %sPress %s to install that one, or Enter to finish.%s" "$CL" "$YEL" "$OFF" "$DIM" "$keylist" "$OFF"
	k=$(key)
	# remove the menu again
	if [ -n "$CL" ]; then i=0; while [ $i -lt $((n + 3)) ]; do printf '\r\033[K\033[1A'; i=$((i + 1)); done; printf '\r\033[K'; else echo; fi
	case $k in
	b|B)
		busy "CPU boost" "downloading and building (1-2 min)"
		if run Boost boost_step; then ok "CPU boost" "installed"; else bad "CPU boost" "failed"; why Boost; break; fi ;;
	d|D)
		busy "Cloudflare DNS" "setting"
		if run DNS dns_step; then ok "Cloudflare DNS" "set on wired + Wi-Fi"; else bad "Cloudflare DNS" "failed"; why DNS; break; fi ;;
	h|H)
		busy "PS5 Hardware Control" "downloading and installing (1-3 min)"
		if run Hwcon hwcon_step; then
			if [ -n "$HWCON_NEW" ]; then ok "PS5 Hardware Control" "updated to ${HWCON_NEW#v}: restart the app if it's open"; HWCON_NEW=
			else ok "PS5 Hardware Control" "installed: app menu, PS5 Hardware Control"; fi
		else bad "PS5 Hardware Control" "failed"; why Hwcon; break; fi ;;
	k|K)
		busy "KDE apps" "installing (1-2 min)"
		if run KDEapps sudo pacman -S --needed --noconfirm $APPS; then ok "KDE apps" "installed"; else bad "KDE apps" "failed"; why KDEapps; break; fi ;;
	*) break ;;
	esac
done

took=$(( $(date +%s) - T0 ))
if [ $took -ge 60 ]; then took="$((took / 60)) min $((took % 60)) s"; else took="$took s"; fi
printf '\n%s%s%s\n' "$DIM" "$RULE" "$OFF"
if [ "$KFAIL" = 1 ]; then
	printf '%sDone, but the kernel step failed.%s Everything else was updated.\n' "$BLD" "$OFF"
	echo "Run the updater again later, or open an issue with the log below."
elif [ "$RESTART" = 1 ]; then
	printf '%s%sAll done.%s Restart PS5 Linux to use the new kernel and settings.\n' "$BLD" "$GRN" "$OFF"
else
	printf '%s%sAll done.%s Everything is up to date.\n' "$BLD" "$GRN" "$OFF"
fi
printf '%sFinished in %s. Details: %s%s\n' "$DIM" "$took" "$LOG" "$OFF"
{ echo; echo "Undo steps 1-7: curl -fsSL $R/update.sh | sh -s -- --rollback"; } >> "$LOG"
