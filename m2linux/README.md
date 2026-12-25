# m2linux — boot PS5 Linux from the M.2 with no USB attached (experimental)

m2linux lets Linux start from the internal M.2 without a USB drive plugged in, and keeps kernel
updates working. Three parts:

- **m2loader** — the ps5-linux loader with one extra search path (`/data/ps5-linux/`), so it boots
  a small *starter* from internal storage when no USB is present.
- **starter** — a tiny kernel + initrd on internal storage. On boot it scans the M.2 and `kexec`s
  the kernel on the M.2's boot partition, so updates made on the M.2 apply without touching internal
  storage. If the hand-off fails it boots the M.2 directly.
- **install-to-m2.sh** — sets up the M.2 (and optionally clones the running system to it).

## How the pieces fit

1. Get CachyOS onto the M.2 (clone with `install-to-m2.sh`, or you already have it).
2. Put the starter on internal storage (`/data/ps5-linux/`): via the Linux Flasher, or FTP the three
   files there, or the `m2linux-installer` payload reading `m2-starter/` from a USB.
3. Run `m2loader` with no USB — Linux starts from the M.2.

The starter is universal: it boots whatever kernel is on the M.2, and its fall-back uses
`root=LABEL=cachyos-m2`, so one prebuilt starter works for every install.

The easiest way to do step 2 is the **Linux Flasher's M2 menu** ("Set up USB-less boot"), which also
**sets the GPU VRAM** for USB-less boots (it writes `/data/ps5-linux/vram.txt`, which the loader reads —
PS5 Hardware Control can't set VRAM in this mode).

## Installing to the M.2

> **A full install erases the whole M.2, PS5 games included.** Move games you want to keep to
> internal storage first.

Start CachyOS from USB with the M.2 inserted and an internet connection, then:

```bash
curl -fLO https://raw.githubusercontent.com/abrocoma/PS5-CachyOS/main/m2linux/install-to-m2.sh
sudo bash install-to-m2.sh --check   # only looks, changes nothing
sudo bash install-to-m2.sh --full
```

There are two layouts; the script picks one by looking at the drive:

- **M.2 that stays plugged in (Gen4):** format it in the PS5 settings first, not from Linux or a PC.
  `--check` must say `Result: ps5`, and the install says `Layout: ps5`. The PS5's own header stays on
  the drive, so the PS5 doesn't ask to format it.
- **M.2 the PS5 doesn't support (Gen3):** gets a normal partition table (`Layout: plain`). Insert it
  after the PS logo at every start. If it is in earlier, the PS5 rejects it and tells you to power off and
  unplug it.

If the PS5 ever asks to format a Gen4 M.2, say no: it would erase Linux.

## Built-in Wi-Fi

The PS5's built-in Wi-Fi works without USB too. The installer sets it up: it repairs the Wi-Fi chip's
addresses at startup (they can get lost in the hand-off) and copies the Wi-Fi firmware that the normal loader
took from your console.

Already installed with an older version? Download the script again **on the M.2 system** and run
`sudo bash install-to-m2.sh --here`. Nothing is erased; it also renews the boot files. If it says there is
no firmware file, copy `lib/nxp/pcieuartiw620_combo_v1.bin` from your USB's boot partition to
`/usr/lib/firmware/nxp/` on the M.2.

**Experimental.** Thanks to Aliakbar for the first test on a real Gen4 drive.
