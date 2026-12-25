# Start PS5 Linux from the M.2 without USB (m2linux, experimental)

CachyOS runs from the M.2 with no USB drive plugged in, and kernel updates keep working.

## What you need

| File | What it does | Where it runs |
|---|---|---|
| [install-to-m2.sh](install-to-m2.sh) | Copies CachyOS to the M.2 | CachyOS, started from USB |
| [Linux_Flasher.elf](https://github.com/abrocoma/PS5-Linux-Flasher/releases/latest/download/Linux_Flasher.elf) | Puts the starter files on the PS5's internal storage and sets the VRAM ([about the Linux Flasher](https://github.com/abrocoma/PS5-Linux-Flasher)) | PS5, as a payload |
| [m2loader.elf](https://github.com/abrocoma/PS5-Linux-Flasher/releases/latest/download/m2loader.elf) | Starts Linux from the M.2 | PS5, as a payload |

## Steps

1. **Install CachyOS on the M.2** from a CachyOS USB: [Installing to the M.2](#installing-to-the-m2).
   Already on the M.2? Start it and run `sudo bash install-to-m2.sh --here` there; nothing is erased.
2. **Set up the PS5, once.** Go back to the PS5 system with an internet connection, load
   `Linux_Flasher.elf` and press **M2 → Set up USB-less boot**. You can set the GPU VRAM in the same menu.
3. **Start Linux.** Unplug the USB drive and load `m2loader.elf`. Do this at every start.
   Gen3 M.2: insert it after the PS logo, before you load it.

The Flasher's M2 menu (step 2):

![M2 menu in Linux Flasher](../docs/images/flasher-m2-menu.png)

**Updates:** run **Update PS5 CachyOS** on the M.2 as usual. Steps 1 and 2 don't have to be repeated.

**If it doesn't start:** plug in your CachyOS USB and use the normal loader.

## Installing to the M.2

This is step 1 of the [steps above](#steps).

> **A full install erases the whole M.2, PS5 games included.** Move games you want to keep to
> internal storage first.

Start [CachyOS from USB](../README.md) with the M.2 inserted and an internet connection, then:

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

## How it works

- `m2loader.elf` is the ps5-linux loader with one extra search path. Without USB it loads a small *starter*
  (a kernel and initrd) from `/data/ps5-linux/` on internal storage.
- The starter finds the M.2 and switches (`kexec`) to the kernel on its boot partition. That's why updates
  on the M.2 work without touching internal storage. If the switch fails, it starts the M.2 system directly.
- The starter is the same for every install: it finds the M.2 system by its label, `cachyos-m2`.
- The Flasher saves the VRAM setting in `/data/ps5-linux/vram.txt`. PS5 Hardware Control can't set the VRAM
  for starts without USB.

**Without the Flasher:** download `bzImage`, `initrd.img` and `cmdline.txt` from the
[starter release](https://github.com/abrocoma/PS5-CachyOS/releases/tag/m2linux-starter-pc8fe5) and copy them to `/data/ps5-linux/` over FTP.

**Experimental.** Thanks to Aliakbar for the first test on a real Gen4 drive.
