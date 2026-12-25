#!/bin/bash
# m2linux: put Linux on the PS5 M.2 so it starts with no USB drive attached.
#
# EXPERIMENTAL. The full install ERASES the target M.2. Review it before running, and only use
# it on a drive you can lose. PS5 games on the M.2 are deleted too: move them to the console's
# internal storage first (PS5 Settings > Storage).
#
# Two disk layouts, picked by itself:
#   ps5    For an M.2 that stays plugged in (Gen4). Format it in the PS5 OS first. The PS5's own
#          header at the start of the drive is kept and the Linux partitions go after it, where the
#          PS5 Linux kernel looks for them, so the PS5 OS shouldn't ask to format the drive again.
#   plain  A normal GPT, for drives the PS5 OS doesn't accept (Gen3): insert them after the PS logo.
# Force one with --layout=ps5 or --layout=plain.
#
# Run it as root. With no option it shows a menu and picks the right mode for your situation:
#   sudo bash install-to-m2.sh              Menu (recommended).
#   sudo bash install-to-m2.sh --full       From USB: ERASES the M.2 and clones this running system to it.
#   sudo bash install-to-m2.sh --boot-only  From USB, M.2 already has CachyOS: (re)build the boot files
#                                           and starter only. Nothing is erased.
#   sudo bash install-to-m2.sh --check      Only looks: which layout this M.2 would get. Changes nothing.
#   sudo bash install-to-m2.sh --here       From INSIDE the booted M.2: set up its boot files + starter
#                                           in place. Nothing is erased. Starter written to ~/Desktop/m2-starter.
#
# Afterwards: start the PS5 OS with the USB drive plugged in and run m2linux-installer.elf (it copies
# the starter to internal storage), unplug the USB drive, then run m2loader.elf.
#
# How it starts: m2loader loads the starter from /data/ps5-linux on internal storage. The starter scans
# the M.2 and kexecs the kernel on the M.2's boot partition, so kernel updates made on the M.2 apply
# without touching internal storage. If that hand-off fails, the starter boots the M.2 directly.
set -euo pipefail

DISK=${M2_DISK:-/dev/nvme0n1}      # target M.2
SRC=${M2_SRC:-/}                   # system to copy (full install)
USBBOOT=${M2_USBBOOT:-/boot/efi}   # USB boot partition; the starter goes to $USBBOOT/m2-starter
BOOT_LABEL=CACHYBOOT
ROOT_LABEL=cachyos-m2
BOOT_MIB=1024
KVER=$(uname -r)

MODE=menu
LAYOUT=auto
WANT_STARTER=0   # the starter is universal (hosted, the Flasher downloads it); build it locally only on request
for a in "$@"; do
	case "$a" in
		--full) MODE=full ;;
		--check) MODE=check ;;
		--boot-only) MODE=boot ;;
		--here) MODE=here ;;
		--menu) MODE=menu ;;
		--with-starter) WANT_STARTER=1 ;;
		--layout=ps5|--layout=plain) LAYOUT=${a#--layout=} ;;
		*) echo "usage: $0 [--full [--layout=ps5|plain] | --check | --boot-only | --here] [--with-starter]   (no option = menu)" >&2; exit 2 ;;
	esac
done
HOME_DIR=$(getent passwd "${SUDO_USER:-root}" 2>/dev/null | cut -d: -f6); [ -d "$HOME_DIR" ] || HOME_DIR=/root
STARTER_OUT=${M2_STARTER_OUT:-$HOME_DIR/Desktop/m2-starter}   # where --here writes the starter files

die() { echo "ERROR: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

# --- mkinitcpio hooks ------------------------------------------------------------------------
# nvmescan: the PS5 kernel only reads an M.2 GPT at a PS5-specific offset (= the ps5 layout), so a
# normal GPT (the plain layout) shows no partitions. partx reads it in userspace before root is mounted. Goes into the M.2 system (so
# initrds built by the updater there keep booting) and into this system (for the starter).
install_nvmescan() {
	local d="$1"
	mkdir -p "$d/etc/initcpio/hooks" "$d/etc/initcpio/install"
	cat > "$d/etc/initcpio/hooks/nvmescan" <<'EOF'
#!/usr/bin/ash
run_hook() {
    local i=0
    while [ ! -b /dev/nvme0n1 ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done
    [ -b /dev/nvme0n1 ] || return 0
    udevadm settle -t 5 2>/dev/null
    # PS5 layout (GPT at sector 65537): the kernel reads it itself, just wait for the partitions.
    if [ "$(dd if=/dev/nvme0n1 bs=512 skip=65537 count=1 2>/dev/null | head -c 8)" = "EFI PART" ]; then
        i=0
        while [ ! -b /dev/nvme0n1p2 ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
    fi
    i=0
    while [ ! -b /dev/nvme0n1p2 ] && [ $i -lt 10 ]; do
        partx -a /dev/nvme0n1 2>/dev/kmsg
        udevadm settle -t 5 2>/dev/null
        [ -b /dev/nvme0n1p2 ] && break
        sleep 1; i=$((i+1))
    done
}
EOF
	cat > "$d/etc/initcpio/install/nvmescan" <<'EOF'
#!/bin/bash
build() {
    add_binary partx
    add_runscript
}
help() {
    echo "Runs partx on the PS5 M.2 so its (normal GPT) partitions appear before root is mounted."
}
EOF
}
# m2kexec: only in the starter. Mounts the M.2 boot partition and kexecs its kernel; on any failure
# it returns, and the starter mounts root= from its own cmdline (= boots the M.2 directly).
install_m2kexec() {
	mkdir -p /etc/initcpio/hooks /etc/initcpio/install
	cat > /etc/initcpio/hooks/m2kexec <<'EOF'
#!/usr/bin/ash
run_hook() {
    msg ":: m2linux: hand-off, looking for the M.2 kernel"
    local dev log
    dev=$(findfs LABEL=CACHYBOOT 2>/dev/null) || dev=/dev/nvme0n1p1
    [ -b "$dev" ] || { msg ":: m2linux: no M.2 boot partition, booting directly"; return 0; }
    mkdir -p /m2boot
    mount "$dev" /m2boot 2>/dev/null || { msg ":: m2linux: mount failed, booting directly"; return 0; }
    log=/m2boot/m2kexec.log
    { echo "m2linux hand-off $(cat /proc/uptime)"; echo "files: $(ls /m2boot 2>/dev/null)"; } > "$log" 2>/dev/null; sync
    if [ -f /m2boot/bzImage ] && [ -f /m2boot/initrd.img ] && [ -f /m2boot/cmdline.txt ]; then
        echo "kexec -l ..." >> "$log"; sync
        if kexec -l /m2boot/bzImage --initrd=/m2boot/initrd.img --command-line="$(cat /m2boot/cmdline.txt)" 2>>"$log"; then
            echo "kexec -l OK, handing off" >> "$log"; sync
            umount /m2boot 2>/dev/null
            msg ":: m2linux: handing off to the M.2 kernel"
            kexec -e
            echo "kexec -e returned" >> "$log"; sync
        else
            echo "kexec -l FAILED" >> "$log"; sync
        fi
    else
        echo "missing bzImage/initrd.img/cmdline.txt on the M.2" >> "$log"; sync
    fi
    umount /m2boot 2>/dev/null
    msg ":: m2linux: hand-off not done, booting the M.2 directly"
    return 0
}
EOF
	cat > /etc/initcpio/install/m2kexec <<'EOF'
#!/bin/bash
build() {
    add_binary kexec
    add_binary findfs
    add_runscript
}
help() {
    echo "m2linux starter: kexec the kernel on the M.2 boot partition, else boot the M.2 directly."
}
EOF
}

# --- built-in Wi-Fi --------------------------------------------------------------------------
# $1 = root of the M.2 system ("" = this one), $2 = boot folder that may hold the firmware file the
# loader copies from the console. Without a USB drive nothing else brings that file to the M.2.
setup_wifi() {
	local fw=nxp/pcieuartiw620_combo_v1.bin f="$1/usr/local/sbin/ps5-stage-firmware" t
	if [ ! -e "$1/usr/lib/firmware/$fw" ]; then
		if [ -f "$2/lib/$fw" ]; then
			install -Dm644 "$2/lib/$fw" "$1/usr/lib/firmware/$fw"
		else
			echo "Wi-Fi: no firmware file in $2/lib/nxp. Start once from USB with the normal loader, then run this again."
		fi
	fi
	[ -f "$f" ] || { echo "Wi-Fi: $f not found, skipped"; return 0; }
	if ! grep -q '^restore_bars()' "$f"; then
		grep -q '^modprobe moal' "$f" || { echo "Wi-Fi: unknown $f, skipped"; return 0; }
		t=$(mktemp)
		cat > "$t" <<'EOF'

# After a kexec (m2linux hand-off, warm restart) the Wi-Fi chip has lost its PCI
# addresses. The driver would then reset it, which leaves it dead until a power-off
# and holds up the boot for 70 s. Write back the addresses the kernel assigned.
restore_bars() {
    command -v setpci >/dev/null || return 0
    for dev in /sys/bus/pci/devices/*; do
        [ "$(cat "$dev/vendor")" = 0x1b4b ] && [ "$(cat "$dev/device")" = 0x2b56 ] || continue
        slot=${dev##*/}
        [ ! -e "$dev/driver" ] || continue
        # the low 4 bits are fixed type flags: a lost address reads 0000000c
        [ $((0x$(setpci -s "$slot" BASE_ADDRESS_0) & ~0xf)) -eq 0 ] || continue
        n=0
        while read -r start _ flags; do
            case $n in 0|2|4)
                # 64-bit prefetchable memory, below 4 GB
                [ $((start)) -gt 0 ] && [ $((start)) -lt 4294967296 ] || return 0
                setpci -s "$slot" BASE_ADDRESS_$n="$(printf %x $((start | 0xc)))" BASE_ADDRESS_$((n + 1))=0
            esac
            n=$((n + 1)); [ $n -lt 6 ] || break
        done < "$dev/resource"
        echo "Wi-Fi: PCI addresses restored on $slot"
    done
}
restore_bars || true

EOF
		cp -p "$f" "$f.bak-m2linux"
		awk -v add="$t" '/^modprobe moal/ && !d { while ((getline l < add) > 0) print l; d=1 } { print }' "$f.bak-m2linux" > "$f"
		rm -f "$t"
		sh -n "$f" || { cp -p "$f.bak-m2linux" "$f"; echo "Wi-Fi: change failed, old script kept"; return 0; }
	fi
	[ -x "$1/usr/bin/setpci" ] || echo "Wi-Fi: 'setpci' is missing on the M.2 system: install pciutils there"
	echo "Wi-Fi: ready for starts without USB"
}

# --- disk layout -----------------------------------------------------------------------------
# m2disk probe DISK          prints ps5 | pc | blank: what the start of the drive looks like
# m2disk write DISK MIB      ps5 layout: GPT at sector 65536 like m2_init, partition 1 = MIB (EFI),
#                            partition 2 = the rest. Prints "start size" (sectors) for both.
#                            Never writes to the first 65536 or the last 34224 sectors (the PS5's).
# m2disk clear DISK          removes a GPT left by the ps5 layout (the kernel would prefer it)
# m2disk info DISK           a few sector starts, for bug reports
# m2disk sum DISK            checksum of the two PS5 areas
m2disk() {
	python3 -I - "$@" <<'EOF'
import hashlib, os, struct, sys, uuid, zlib
S, MBR, TAIL, N, ES = 512, 65536, 34224, 32, 128
ARR = N * ES // S
op, dev = sys.argv[1:3]
fd = os.open(dev, os.O_RDONLY if op in ("probe", "sum", "info") else os.O_RDWR)
total = os.lseek(fd, 0, os.SEEK_END) // S
last = total - 1 - TAIL
rd = lambda lba, n=1: os.pread(fd, n * S, lba * S)
def wr(lba, b):
    end = lba + len(b) // S - 1
    if lba < MBR or end > last or len(b) % S:
        sys.exit(f"refusing to write sectors {lba}-{end}")
    if os.pwrite(fd, b, lba * S) != len(b):
        sys.exit("short write")
if op == "probe":
    head = os.pread(fd, 4 << 20, 0)
    pc_types = {uuid.UUID(u).bytes_le for u in (
        "0FC63DAF-8483-4772-8E79-3D69D8477DE4", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
        "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", "E3C9E316-0B5C-4DB8-817D-F92DF00215AE",
        "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC",
        "7C3457EF-0000-11AA-AA11-00306543ECAC", "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F")}
    if not any(head):
        print("blank")
    elif head[S:S + 8] == b"EFI PART":
        types = {head[1024 + i * ES:1040 + i * ES] for i in range(128)} - {bytes(16)}
        print("pc" if not types or types & pc_types else "ps5")
    elif head[510:512] == b"\x55\xaa" and any(head[450 + i * 16] not in (0, 0xEE) for i in range(4)):
        print("pc")
    elif not any(head[4096:]):
        print("blank")
    else:
        print("ps5")
elif op == "info":
    # first 32 bytes of the sectors that say what the drive is
    for lba in (0, 1, 2, 8, 2048, 4096, MBR, MBR + 1, last, total - 1):
        b = rd(lba)
        print(f"  {lba:>12}  {b[:32].hex(' ', 4)}  {'empty' if not any(b) else ''.join(chr(c) if 32 < c < 127 else '.' for c in b[:32])}")
    head = os.pread(fd, 32 << 20, 0)
    print("  MiB with data in the first 32:", sum(any(head[i << 20:(i + 1) << 20]) for i in range(32)))
elif op == "sum":
    h = hashlib.sha256()
    for a, b in ((0, MBR), (last + 1, total)):
        while a < b:
            n = min(8192, b - a); h.update(rd(a, n)); a += n
    print(h.hexdigest())
elif op == "clear":
    if last > MBR + 2 * ARR + 4:
        if rd(MBR + 1)[:8] == b"EFI PART":
            wr(MBR, bytes(S * (2 + ARR)))
        if rd(last)[:8] == b"EFI PART":
            wr(last - ARR, bytes(S * (1 + ARR)))
elif op == "write":
    first, usable_end = MBR + 1 + ARR + 1, last - ARR - 1
    p1 = (first + 2047) // 2048 * 2048
    p2 = p1 + int(sys.argv[3]) * 2048
    end = (usable_end + 1) // 2048 * 2048 - 1
    if end - p2 < 4 * 1024 * 2048:
        sys.exit("the drive is too small")
    def ent(t, a, b, name):
        return struct.pack("<16s16sQQQ72s", uuid.UUID(t).bytes_le, uuid.uuid4().bytes_le, a, b, 0, name.encode("utf-16-le"))
    ents = (ent("C12A7328-F81F-11D2-BA4B-00A0C93EC93B", p1, p2 - 1, "boot")
            + ent("0FC63DAF-8483-4772-8E79-3D69D8477DE4", p2, end, "root")).ljust(ARR * S, b"\0")
    guid = uuid.uuid4().bytes_le
    def hdr(my, alt, arr):
        f = lambda c: struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, c, 0, my, alt, first,
                                  usable_end, guid, arr, N, ES, zlib.crc32(ents))
        return f(zlib.crc32(f(0))).ljust(S, b"\0")
    size = min(last - MBR, 0xFFFFFFFF)
    mbr = bytes(446) + struct.pack("<8BII", 0, 0, 0, 0, 0xEE, 0, 0, 0, MBR + 1, size) + bytes(48) + b"\x55\xaa"
    wr(last - ARR, ents); wr(last, hdr(last, MBR + 1, last - ARR))
    wr(MBR + 2, ents); wr(MBR + 1, hdr(MBR + 1, last, MBR + 2)); wr(MBR, mbr)
    os.fsync(fd)
    print(p1, p2 - p1); print(p2, end - p2 + 1)
EOF
}

# --- in-place mode: run from inside the booted M.2 to set up only its boot files + the starter,
# without partitioning or cloning. ---
build_starter() {
	# $1 = output dir, $2 = cmdline (its root= is swapped to the universal LABEL)
	local out="$1" cmd="$2" sc
	install_nvmescan ""
	install_m2kexec
	sc=$(mktemp)
	printf 'MODULES=(nvme nls_iso8859-1)\nBINARIES=()\nFILES=()\nHOOKS=(base udev modconf block nvmescan m2kexec filesystems fsck)\nCOMPRESSION="gzip"\n' > "$sc"
	mkdir -p "$out"
	mkinitcpio -c "$sc" -k "$KVER" -g "$out/initrd.img" >/tmp/mk-starter.log 2>&1 ||
		{ tail -20 /tmp/mk-starter.log; rm -f "$sc"; die "building the starter failed"; }
	rm -f "$sc"
	cp "$STARTER_BZ" "$out/bzImage"
	printf '%s\n' "$(printf '%s' "$cmd" | sed -E "s#root=[^ ]*#root=LABEL=$ROOT_LABEL#")" > "$out/cmdline.txt"
	[ -f "$STARTER_VRAM" ] && cp "$STARTER_VRAM" "$out/vram.txt"
}
run_here() {
	local RUUID RDEV BOOT CONF KIMG CMDLINE
	RDEV=$(findmnt -no SOURCE /); RUUID=$(findmnt -no UUID /)
	BOOT=/boot/efi
	[ -n "$RUUID" ] || die "couldn't read this system's root UUID"
	findmnt -n "$BOOT" >/dev/null 2>&1 || die "$BOOT is not mounted (the M.2 boot partition)"
	[ -d "/usr/lib/modules/$KVER" ] || die "no modules for the running kernel $KVER"
	for c in mkinitcpio blkid findmnt lsblk partx e2label; do command -v "$c" >/dev/null || die "'$c' is missing"; done
	say "In-place m2linux setup (root UUID=$RUUID, kernel $KVER)"

	# root label -> cachyos-m2, so the universal starter's fallback matches (boots by UUID regardless)
	cl=$(e2label "$RDEV" 2>/dev/null || true)
	[ "$cl" = "$ROOT_LABEL" ] || { e2label "$RDEV" "$ROOT_LABEL" && echo "relabeled root -> $ROOT_LABEL"; }

	# scan hook into the running system
	install_nvmescan ""
	CONF=/etc/mkinitcpio.conf
	grep -q '^HOOKS=(' "$CONF" || die "unexpected HOOKS in $CONF"
	if ! grep -q '^HOOKS=(.*\bnvmescan\b' "$CONF"; then
		cp "$CONF" "$CONF.bak-m2linux"; sed -i 's/^\(HOOKS=(.*\bblock\b\)/\1 nvmescan/' "$CONF"
	fi
	grep -q '^HOOKS=(.*\bnvmescan\b' "$CONF" || die "couldn't add nvmescan to $CONF"

	# M.2 boot files in /boot/efi
	say "M.2 boot files -> $BOOT"
	KIMG=/boot/vmlinuz-$KVER; [ -f "$KIMG" ] || KIMG=$BOOT/bzImage
	[ -f "$KIMG" ] || die "no kernel image (/boot/vmlinuz-$KVER or $BOOT/bzImage)"
	cp "$KIMG" "$BOOT/bzImage"
	mkinitcpio -k "$KVER" -g "$BOOT/initrd.img" >/tmp/mk-m2.log 2>&1 || { tail -20 /tmp/mk-m2.log; die "building the M.2 initrd failed"; }
	CMDLINE=$(sed -E "s#(^| )root=[^ ]*#\1root=UUID=$RUUID#" /proc/cmdline)
	case " $CMDLINE " in *" root=UUID=$RUUID "*) ;; *) CMDLINE="root=UUID=$RUUID $CMDLINE" ;; esac
	case " $CMDLINE " in *" console=ttyTitania0 "*) ;; *) CMDLINE="$CMDLINE console=ttyTitania0" ;; esac
	setup_wifi "" "$BOOT"
	# Keep udev from loading the Wi-Fi driver first: ps5-stage-firmware does, after restoring its addresses.
	case " $CMDLINE " in *modprobe.blacklist=moal*) ;; *) CMDLINE="$CMDLINE modprobe.blacklist=moal,mlan" ;; esac
	printf '%s\n' "$CMDLINE" > "$BOOT/cmdline.txt"

	# starter (universal — the Flasher downloads it; build locally only with --with-starter)
	if [ "$WANT_STARTER" = 1 ]; then
		say "Starter files -> $STARTER_OUT"
		STARTER_BZ="$BOOT/bzImage"; STARTER_VRAM="$BOOT/vram.txt"
		build_starter "$STARTER_OUT" "$CMDLINE"
		chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$STARTER_OUT" 2>/dev/null || true
	else
		say "Starter: skipped (use the Linux Flasher's \"Set up USB-less boot\", or --with-starter to build it here)"
	fi
	sync
	say "Done"
	echo "M.2 boot files set up in $BOOT (root UUID=$RUUID)."
	[ "$WANT_STARTER" = 1 ] && echo "Starter files: $STARTER_OUT  ($(ls "$STARTER_OUT" 2>/dev/null | tr '\n' ' '))"
	cat <<EOF

Put the starter on internal storage (/data/ps5-linux/), one of:
 - Linux Flasher -> "Set up USB-less boot" (downloads the universal starter), or
 - FTP the three files to /data/ps5-linux/, or
 - copy them to a USB as m2-starter/ and run m2linux-installer.elf.
Then run m2loader.elf with no USB.
EOF
}

# --- checks ----------------------------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "run it as root: sudo bash $0 ${1:-}"
for c in mkinitcpio blkid findmnt lsblk partx blockdev; do
	command -v "$c" >/dev/null || die "'$c' is missing"
done

# running from the target M.2? (then --here / in-place is the natural choice)
rdisk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null || true)
ON_M2=0; [ "/dev/$rdisk" = "$DISK" ] && ON_M2=1

if [ "$MODE" = check ]; then
	command -v python3 >/dev/null || die "'python3' is missing"
	[ -b "$DISK" ] || die "$DISK not found. Is the M.2 detected? (start the PS5 with it inserted)"
	probe=$(m2disk probe "$DISK") || die "couldn't read $DISK"
	echo "M.2: $(lsblk -dno SIZE,MODEL "$DISK" | xargs)"
	case "$probe" in
		ps5) echo "Result: ps5  -> formatted by the PS5, the install keeps that (ps5 layout)." ;;
		pc) echo "Result: pc  -> formatted by a PC or Linux. For a Gen4 drive: format it in the PS5 OS first." ;;
		blank) echo "Result: blank  -> no format found. For a Gen4 drive: format it in the PS5 OS first." ;;
	esac
	lsblk -o NAME,START,SIZE,FSTYPE,LABEL "$DISK"
	echo "Sector starts:"
	m2disk info "$DISK"
	echo "Nothing was changed."
	exit 0
fi

# menu
if [ "$MODE" = menu ]; then
	echo "m2linux setup:"
	if [ "$ON_M2" = 1 ]; then
		echo "  (running from the M.2 — $DISK)"
		echo "  1) Set up boot files here, in place (no erase)"
		printf '  choice [1/q]: '; read -r c
		case "$c" in 1) MODE=here ;; *) die "aborted" ;; esac
	else
		echo "  1) Full install: ERASE $DISK and clone this running system onto it"
		echo "  2) Boot files only: $DISK already has CachyOS"
		printf '  choice [1/2/q]: '; read -r c
		case "$c" in 1) MODE=full ;; 2) MODE=boot ;; *) die "aborted" ;; esac
	fi
fi

[ "$MODE" = here ] && { run_here; exit 0; }

# full/boot modes operate on the M.2 as a separate drive
# the images up to 2026-12-20 come without these two
need=""
command -v sgdisk >/dev/null || need="$need gptfdisk"
[ "$MODE" != full ] || command -v rsync >/dev/null || need="$need rsync"
if [ -n "$need" ]; then
	say "Installing missing tools:$need"
	pacman -S --needed --noconfirm $need || pacman -Sy --needed --noconfirm $need ||
		die "couldn't install$need. Check the internet connection. Nothing on the M.2 was changed."
fi
for c in sgdisk wipefs mkfs.vfat mkfs.ext4 systemd-machine-id-setup; do
	command -v "$c" >/dev/null || die "'$c' is missing (needed for $MODE)"
done
[ "$MODE" = full ] && for c in rsync python3 addpart; do command -v "$c" >/dev/null || die "'$c' is missing"; done
[ -b "$DISK" ] || die "$DISK not found. Is the M.2 detected? (start the PS5 with it inserted)"
case "$DISK" in *[0-9]) P=${DISK}p ;; *) P=$DISK ;; esac
BOOTP=${P}1
ROOTP=${P}2
[ "$ON_M2" = 0 ] || die "$DISK is the drive this system is running from — use the in-place option (--here)"
[ -f "$USBBOOT/bzImage" ] && [ -f "$USBBOOT/cmdline.txt" ] || die "no bzImage/cmdline.txt in $USBBOOT (USB boot partition not mounted?)"
[ -d "/usr/lib/modules/$KVER" ] || die "no modules for the running kernel $KVER"

partx -u "$DISK" 2>/dev/null || partx -a "$DISK" 2>/dev/null || true
if mount | grep -q "^$P"; then
	die "an M.2 partition is mounted, unmount it first: $(mount | grep "^$P" | awk '{print $1" on "$3}' | tr '\n' ' ')"
fi

WORK=$(mktemp -d)
cleanup() {
	umount "$WORK/boot" 2>/dev/null || true
	umount "$WORK/root" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/root" "$WORK/boot"

# --- full install: partition + copy ----------------------------------------------------------
if [ "$MODE" = full ]; then
	say "Full install to $DISK ($(lsblk -dno SIZE "$DISK" | tr -d ' '), $(lsblk -dno MODEL "$DISK" | sed 's/ *$//'))"
	lsblk -o NAME,SIZE,FSTYPE,LABEL "$DISK"
	used=$(df -B1 --output=used "$SRC" | tail -1 | tr -d ' ')
	size=$(lsblk -bdno SIZE "$DISK")
	[ "$used" -lt $((size - 2 * 1024 * 1024 * 1024)) ] || die "this system ($((used / 1024 / 1024 / 1024)) GB) doesn't fit on $DISK"
	probe=$(m2disk probe "$DISK") || die "couldn't read $DISK"
	if [ "$LAYOUT" = auto ]; then
		LAYOUT=plain; [ "$probe" = ps5 ] && LAYOUT=ps5
	fi
	echo
	if [ "$LAYOUT" = ps5 ]; then
		[ "$probe" = ps5 ] || die "this M.2 isn't formatted by the PS5. Format it in the PS5 OS first (Settings > Storage), then run this again. Nothing changed."
		echo "Layout: ps5. The drive was formatted by the PS5: its header stays, Linux goes after it."
	else
		echo "Layout: plain. Gen3 drive: insert it AFTER the PS logo at every start, or the PS5 rejects it and tells you to power off and unplug it."
		[ "$probe" = ps5 ] ||
			echo "If the M.2 is always plugged in (Gen4): stop here, format it in the PS5 OS first, then run this again."
	fi
	echo
	echo "PS5 GAMES on this drive are deleted too. Move them to internal storage first if you want to keep them."
	echo "This ERASES everything on $DISK and copies this system to it ($((used / 1024 / 1024 / 1024)) GB used)."
	printf 'Type ERASE to continue: '
	read -r ans
	[ "$ans" = ERASE ] || die "aborted, nothing changed"

	say "Partitioning $DISK ($LAYOUT layout)"
	partx -d "$DISK" 2>/dev/null || true
	if [ "$LAYOUT" = ps5 ]; then
		sum=$(m2disk sum "$DISK")
		parts=$(m2disk write "$DISK" "$BOOT_MIB") || die "writing the partition table failed"
		[ "$(m2disk sum "$DISK")" = "$sum" ] || die "the PS5 header changed, stopping. Format the drive in the PS5 OS again."
		blockdev --rereadpt "$DISK" 2>/dev/null || true
		udevadm settle -t 10 || true
		# normally the kernel has added them by now; make sure they are the new ones
		n=1
		while read -r start len; do
			sys=/sys/class/block/$(basename "$P")$n
			if [ -e "$sys" ]; then
				[ "$(cat "$sys/start") $(cat "$sys/size")" = "$start $len" ] ||
					die "the kernel still uses the old partitions. Restart and run this again."
			else
				addpart "$DISK" $n "$start" "$len"
			fi
			n=$((n + 1))
		done <<< "$parts"
	else
		wipefs -aq "$DISK"
		sgdisk -Z "$DISK" >/dev/null 2>&1 || true
		m2disk clear "$DISK"
		blockdev --rereadpt "$DISK" 2>/dev/null || true
		sgdisk -n1:0:+${BOOT_MIB}M -t1:EF00 -c1:boot -n2:0:0 -t2:8300 -c2:root "$DISK" >/dev/null
		partx -d "$DISK" 2>/dev/null || true
		partx -a "$DISK"
	fi
	udevadm settle -t 10 || true
	sleep 1
	[ -b "$BOOTP" ] && [ -b "$ROOTP" ] || die "the new partitions didn't appear"
	mkfs.vfat -F32 -n "$BOOT_LABEL" "$BOOTP" >/dev/null
	mkfs.ext4 -q -F -L "$ROOT_LABEL" "$ROOTP"

	say "Copying the system (takes a while)"
	mount "$ROOTP" "$WORK/root"
	rsync -aHAX -x --info=progress2 \
		--exclude='/proc/*' --exclude='/sys/*' --exclude='/dev/*' --exclude='/run/*' \
		--exclude='/tmp/*' --exclude='/var/tmp/*' --exclude='/mnt/*' --exclude='/media/*' \
		--exclude='/lost+found' --exclude='/boot/efi/*' --exclude='/swapfile' \
		--exclude='/var/cache/pacman/pkg/*' \
		"${SRC%/}/" "$WORK/root/"
else
	say "Boot files only, for the system already on $DISK"
	[ -b "$BOOTP" ] && [ -b "$ROOTP" ] || die "$DISK has no partitions 1 and 2"
	[ "$(blkid -s TYPE -o value "$BOOTP")" = vfat ] || die "$BOOTP is not a FAT boot partition"
	mount "$ROOTP" "$WORK/root"
	[ -e "$WORK/root/usr/lib/systemd/systemd" ] || die "$ROOTP doesn't look like a Linux system"
	[ -d "$WORK/root/usr/lib/modules/$KVER" ] ||
		die "the M.2 system has no modules for $KVER. Update the M.2 to the same kernel as this USB system first."
fi

ROOT_UUID=$(blkid -s UUID -o value "$ROOTP")
BOOT_UUID=$(blkid -s UUID -o value "$BOOTP")
[ -n "$ROOT_UUID" ] && [ -n "$BOOT_UUID" ] || die "couldn't read the M.2 partition UUIDs"

if [ "$MODE" = full ]; then
	say "fstab and machine id"
	cat > "$WORK/root/etc/fstab" <<EOF
# m2linux: this system on the M.2
UUID=$ROOT_UUID / ext4 defaults,noatime 0 1
UUID=$BOOT_UUID /boot/efi vfat defaults,fmask=0022,dmask=0022 0 2
EOF
	# grow-rootfs must never touch this partition table (it is full size already)
	systemctl --root="$WORK/root" disable grow-rootfs.service >/dev/null 2>&1 || true
	# a new machine id, so the M.2 copy and the USB system aren't the same machine on the network
	rm -f "$WORK/root/etc/machine-id"
	systemd-machine-id-setup --root="$WORK/root" >/dev/null
fi

# --- M.2 system: scan hook + boot files ------------------------------------------------------
say "M.2 system: partition scan hook (keeps kernel updates bootable)"
install_nvmescan "$WORK/root"
CONF="$WORK/root/etc/mkinitcpio.conf"
grep -q '^HOOKS=(' "$CONF" || die "unexpected HOOKS line in $CONF"
if ! grep -q '^HOOKS=(.*\bnvmescan\b' "$CONF"; then
	cp "$CONF" "$CONF.bak-m2linux"
	sed -i 's/^\(HOOKS=(.*\bblock\b\)/\1 nvmescan/' "$CONF"
fi
grep -q '^HOOKS=(.*\bnvmescan\b' "$CONF" || die "couldn't add nvmescan to the M.2's mkinitcpio.conf"
grep '^HOOKS=' "$CONF"

say "M.2 boot partition: kernel $KVER, initrd, cmdline"
CMDLINE=$(sed -E "s#(^| )root=[^ ]*#\1root=UUID=$ROOT_UUID#" "$USBBOOT/cmdline.txt" | head -1)
case " $CMDLINE " in *" root=UUID=$ROOT_UUID "*) ;; *) CMDLINE="root=UUID=$ROOT_UUID $CMDLINE" ;; esac
case " $CMDLINE " in *" console=ttyTitania0 "*) ;; *) CMDLINE="$CMDLINE console=ttyTitania0" ;; esac
setup_wifi "$WORK/root" "$USBBOOT"
# Keep udev from loading the Wi-Fi driver first: ps5-stage-firmware does, after restoring its addresses.
case " $CMDLINE " in *modprobe.blacklist=moal*) ;; *) CMDLINE="$CMDLINE modprobe.blacklist=moal,mlan" ;; esac
mount "$BOOTP" "$WORK/boot"
cp "$USBBOOT/bzImage" "$WORK/boot/bzImage"
# -D: take the hooks from the M.2 system; a fresh USB system has no nvmescan (found by Aliakbar)
mkinitcpio -D "$WORK/root/etc/initcpio" -D /usr/lib/initcpio -c "$CONF" -S autodetect -k "$KVER" -g "$WORK/boot/initrd.img" > "$WORK/mk-m2.log" 2>&1 ||
	{ tail -20 "$WORK/mk-m2.log"; die "building the M.2 initrd failed"; }
printf '%s\n' "$CMDLINE" > "$WORK/boot/cmdline.txt"
sync
ls -l "$WORK/boot/bzImage" "$WORK/boot/initrd.img" "$WORK/boot/cmdline.txt" | awk '{print "  "$5"  "$NF}' | sed "s#$WORK/boot/##"

# --- starter for internal storage (universal — the Flasher downloads it; --with-starter to build) ---
if [ "$WANT_STARTER" = 1 ]; then
	say "Starter for internal storage: $USBBOOT/m2-starter"
	install_nvmescan ""
	install_m2kexec
	cat > "$WORK/starter.conf" <<'EOF'
MODULES=(nvme nls_iso8859-1)
BINARIES=()
FILES=()
HOOKS=(base udev modconf block nvmescan m2kexec filesystems fsck)
COMPRESSION="gzip"
EOF
	mkdir -p "$USBBOOT/m2-starter"
	mkinitcpio -c "$WORK/starter.conf" -k "$KVER" -g "$USBBOOT/m2-starter/initrd.img" > "$WORK/mk-starter.log" 2>&1 ||
		{ tail -20 "$WORK/mk-starter.log"; die "building the starter initrd failed"; }
	cp "$USBBOOT/bzImage" "$USBBOOT/m2-starter/bzImage"
	# The starter's fallback uses the M.2 root LABEL, not its UUID, so one prebuilt starter is
	# universal (every m2linux M.2 root is labelled "$ROOT_LABEL"). The real boot still reads the
	# M.2's own cmdline.txt (with that M.2's UUID) through the hand-off, so nothing is lost.
	STARTER_CMDLINE=$(printf '%s' "$CMDLINE" | sed -E "s#root=UUID=$ROOT_UUID#root=LABEL=$ROOT_LABEL#")
	printf '%s\n' "$STARTER_CMDLINE" > "$USBBOOT/m2-starter/cmdline.txt"
	[ -f "$USBBOOT/vram.txt" ] && cp "$USBBOOT/vram.txt" "$USBBOOT/m2-starter/vram.txt"
	sync
	ls -l "$USBBOOT/m2-starter/" | awk 'NR>1{print "  "$5"  "$NF}'
else
	say "Starter: skipped (use the Linux Flasher's \"Set up USB-less boot\", or --with-starter to build it)"
fi

say "Done"
echo "M.2:      $DISK, root UUID=$ROOT_UUID, kernel $KVER"
if [ "$MODE" = full ] && [ "$LAYOUT" = ps5 ]; then
	echo "          If the PS5 OS still asks to format the M.2: say no (it would erase Linux) and tell us."
fi
[ "$WANT_STARTER" = 1 ] && echo "Starter:  $USBBOOT/m2-starter/"
cat <<EOF

Next:
 1. Put the starter on PS5 internal storage: the Linux Flasher's "Set up USB-less boot"
    (downloads the universal starter), or $([ "$WANT_STARTER" = 1 ] && echo "copy $USBBOOT/m2-starter to a USB and run m2linux-installer.elf" || echo "FTP it to /data/ps5-linux/").
 2. Unplug the USB drive and run m2loader.elf: Linux starts from the M.2.

Kernel updates: run Update PS5 CachyOS on the M.2 system as usual; the starter picks up the
new kernel by itself.
EOF
