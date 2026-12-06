# intel-arc-win-4g

A large Resizable BAR for an Intel Arc card under **Windows**, on a machine
whose firmware will not set one up. A stock UEFI Shell and fourteen `mm`
commands. Nothing is flashed and nothing is stored.

Why it works and what was measured: [TECHNICAL.md](TECHNICAL.md).
The same problem on Linux:
[hp-rebar-sleeper-system](https://github.com/the13th-undecimber/hp-rebar-sleeper-system).

---

## Does this apply to you?

From a Linux live USB, as root:

    sudo grep "PCI Bus" /proc/iomem

**A line starting at or above `100000000`** means your firmware publishes a
window above 4 GiB. This repository.

**No such line** means there is nowhere to put a large BAR, and writing one
anyway does not survive Windows. That case needs the window declared in ACPI
first:
[intel-arc-win-no4g](https://github.com/the13th-undecimber/intel-arc-win-no4g).

Ignore the **Above 4G Decoding** setting in your BIOS. It does not answer this.

---

## What you need

- A second graphics card, with a display attached to it
- Secure Boot off
- A FAT32 USB stick with a UEFI Shell at `\EFI\BOOT\BOOTX64.EFI`
  (`sudo apt install efi-shell-x64` — the full build, not the minimal one)
- Linux on the machine — a live USB is enough — booted with
  `modprobe.blacklist=i915,xe`

---

## 1. Generate the script

In the hardware configuration you are going to use:

    sudo bash ./gen-rebar-nsh.sh

It reads the machine's PCI layout and writes `rebar.nsh`. It changes nothing.
It prints the addresses it chose, the `setpci` commands to check them with, and
the one `mm` read that confirms the addressing before you write anything.

| | |
|---|---|
| `-o <dir>` | where to write |
| `-d <bdf>` | which card |
| `-m <n>` | cap the BAR at 2^n MiB |
| `-b <addr>` | place the window at this address. For [intel-arc-win-no4g](https://github.com/the13th-undecimber/intel-arc-win-no4g) |
| `-x` | emit the memory-decode-off write. See the warnings |

## 2. Copy it to the stick

`rebar.nsh` at the root of the shell's USB stick. The Windows EFI System
Partition works too, writable from Windows with `mountvol X: /S`.

## 3. Run it

Boot the shell. **Check the addressing before writing anything** — the
generator printed the exact command, which looks like

    mm 0xB50000000 -pcie -w 4 -n

It must return your card's device and vendor ID (`56A68086` for an A310). If it
returns anything else, stop and generate the script again.

Then:

    rebar.nsh
    fs3:\EFI\Microsoft\Boot\bootmgfw.efi

`map -r` lists the filesystems; the Windows ESP is the one holding
`bootmgfw.efi`.

## 4. Automate it, optionally

Put [`startup.nsh`](startup.nsh) next to `rebar.nsh` on the stick. It runs by
itself, so booting the stick becomes the whole procedure. **ESC** during the
countdown skips it. It finds the Windows boot manager itself, and refers to
`rebar.nsh` without an `fs` number, because filesystem numbering shifts when
cards are added or removed.

---

## Every boot

Nothing is stored. Power off and the BAR is 256 MiB again, which is what the
firmware thinks it should be. Boot the shell and run it again.

---

## Warnings

- **Do not clear the memory decode of the card driving the firmware console.**
  The machine hangs outright. Moving that card's BAR is survivable — it blacks
  out and comes back — but that one write is not. This is what `-x` emits, and
  why it is off by default.
- **Regenerate the script after adding, removing or moving any PCIe card.** The
  bus numbers in it change, and it will write to the old addresses without
  complaining.
- **Check BitLocker before turning Secure Boot off** (`manage-bde -status`). It
  is the only step here a power cycle does not undo.

A wrong address written through `mm` hangs the machine. Power-cycle, pull the
stick, and nothing is lost — but check the address first.

The rest of the sharp edges, including why the generated script writes the
bridge registers in the order it does, are in
[TECHNICAL.md](TECHNICAL.md#the-order-of-the-three-writes).

---

## Verified

**Lenovo ThinkStation P520** — Xeon W-2123, 32 GB, Windows 11 25H2, Intel driver
32.0.101.9175, Secure Boot off, Above 4G Decoding disabled. **Arc A310** in slot
4, **GT 1030** in slot 2 driving the display.

**Result:** BAR 2 at 4 GiB. Intel Graphics Software reports **Resizable BAR:
enabled**. No warning in Device Manager. oneAPI enumerates the card and Blender's
Cycles renders on it.

One machine, a handful of boots. Not tested: sustained load, sleep and resume,
Windows Update.

Nothing is written to firmware. Cut the power and the machine is as it was.

---

## Doing it by hand

The generator is a convenience. The registers, the arithmetic, the worked
example from the P520, and the order the writes have to go in are all in
[TECHNICAL.md](TECHNICAL.md#doing-it-by-hand).

---

## License and credits

Released under [CC0 1.0](LICENSE). No attribution required.

Written with the help of Claude (Anthropic).

Prior art: a
[report on the ReBarUEFI discussions](https://github.com/xCuri0/ReBarUEFI/discussions/410)
does the same thing on a Dell Precision 5820 with a purpose-built EFI program
and an NVRAM change. Comparison:
[TECHNICAL.md](TECHNICAL.md#comparison-with-the-dell-5820-method).

If this works on a machine not listed above, or fails on one, an issue saying so
would be useful.
