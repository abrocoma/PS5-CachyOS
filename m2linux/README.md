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

**Experimental.** `install-to-m2.sh` can erase the M.2 — read it first.
