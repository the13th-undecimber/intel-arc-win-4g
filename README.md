# intel-arc-win-4g

A large Resizable BAR for an Intel Arc card under **Windows**, on a machine
whose firmware will not set one up. A stock UEFI Shell and fourteen `mm`
commands. No firmware modification.

Why it works and what was measured: [TECHNICAL.md](TECHNICAL.md).
For the same problem on Linux:
[hp-rebar-sleeper-system](https://github.com/the13th-undecimber/hp-rebar-sleeper-system).
If your firmware publishes **no** MMIO window above 4 GiB, this procedure is not
enough on its own — see [below](#machines-with-no-window-above-4-gib).

---

## Requirements

**Your firmware already publishes an MMIO window above 4 GiB.** From a Linux
live USB:

    sudo grep "PCI Bus" /proc/iomem

A line starting at or above `100000000` means yes. Ignore the **Above 4G
Decoding** setting in your BIOS; it does not answer this.

**A second graphics card, with a display attached to it.** The card being
resized drops off while its BAR moves. The second card carries the picture
through that gap, which is what lets the shell session continue.

It does not have to be the one the firmware chose for its console. **Measured on
an HP Z230**, where the Arc was the console device and could not be talked out
of it: both cards were putting out a picture, the Arc blacked out when the
script ran, the GT 1030 carried on, and the Arc came back and ended up as
Windows' primary display.

Do not expect the BIOS to decide which card the firmware uses. On that same
Z230 the setup utility offers a primary VGA device per slot, the setting was
pointed at the other card, and the firmware disregarded it — the console stayed
with the card in the lower-numbered slot, and unplugging that card's monitor did
not move it either.

**Secure Boot off.**

**A UEFI Shell on a FAT32 stick** as `\EFI\BOOT\BOOTX64.EFI`. On Debian or
Ubuntu: `sudo apt install efi-shell-x64`.

---

## Do not

- **Do not copy the addresses in the worked example.** They are one machine's.
  On another machine they point at some other device.
- **Do not reuse a script after adding, removing or moving any PCIe card.** The
  bus numbers in it can change, and it will then write to whatever is at the old
  address without complaining. Generate it again.
- **Do not clear the memory decode of the card driving the firmware console.**
  The machine hangs outright. Moving that card's BAR is survivable — it blacks
  out and comes back — but that one write is not.
- **Do not write a bridge's `0x24` before its `0x28` and `0x2C`.** For the one
  instant between those writes the bridge claims almost the whole 32-bit MMIO
  space, including the console and the disk controller. Some machines survive
  it; an HP Z230 hangs. See
  [TECHNICAL.md](TECHNICAL.md#the-order-of-the-three-writes).
- **Do not disable Secure Boot before checking BitLocker** (`manage-bde
  -status`). This is the only step here a power cycle will not undo.
- **Do not use the minimal UEFI Shell build.** It has no `mm`.
- **Do not read bridge windows back with `lspci`.** Use `setpci`.
- **Do not run `mm` without `-n` when reading.**
- **Do not write anything before the address check in step 5 passes.**

---

## Procedure

### 0. Generate the script

From the live USB, booted with `modprobe.blacklist=i915,xe`, in the hardware
configuration you are going to use:

    sudo bash ./gen-rebar-nsh.sh

It reads the machine's PCI layout and writes `rebar.nsh`. It changes nothing.
It prints the addresses it chose, the `setpci` commands to check them with, and
the one `mm` read that confirms the addressing before you write anything.

Options:

| | |
|---|---|
| `-o <dir>` | where to write |
| `-d <bdf>` | which card |
| `-m <n>` | cap the BAR at 2^n MiB |
| `-b <addr>` | place the window at this address, for firmware that publishes none above 4 GiB. Read [below](#machines-with-no-window-above-4-gib) first |
| `-x` | emit the memory-decode-off write. Off by default; see step 4 |

Steps 1 to 3 are the same work by hand. Step 5 onward applies either way.

### 1. Survey, from Linux

Boot the live USB with `modprobe.blacklist=i915,xe`.

    ARC=$(lspci -Dn | awk '$2 ~ /^03/ && $3 ~ /^8086:/ {print $1; exit}')
    echo "$ARC"
    sudo setpci -s "$ARC" 428.l                        # current size
    cat /sys/bus/pci/devices/$ARC/resource2_resize     # sizes it accepts
    readlink -f /sys/bus/pci/devices/$ARC              # the bridge chain
    sudo grep "PCI Bus" /proc/iomem                    # the windows
    lspci -tv

Expect **three** bridges between the host bridge and the card. Check whether the
switch's upstream port has a BAR of its own:

    sudo lspci -vv -s <switch upstream bdf> | grep -i "Region 0"

### 2. Work out the values

Pick a range inside the host bridge window your card sits under, aligned to the
BAR size. All three bridges get a window; the parent's is larger than the
child's by at least the switch's own BAR.

| Offset | Width | Field |
|---|---|---|
| `0x24` | 32-bit | prefetchable base (low 16) and limit (high 16) |
| `0x28` | 32-bit | prefetchable base, upper 32 bits |
| `0x2C` | 32-bit | prefetchable limit, upper 32 bits |

Arithmetic: [TECHNICAL.md](TECHNICAL.md#bridge-window-registers).

### 3. Check the values in Linux

    sudo setpci -s <bridge> 24.l=<value>
    sudo setpci -s <bridge> 24.l

Read every register back before going further.

### 4. Write the script

`mm` addresses in PCIE mode:

    (Bus << 28) | (Device << 20) | (Function << 12) | Register

Order: ReBAR control, card's BAR, switch's BAR, then the three bridge windows
parent to child. **Within each bridge, `0x28` and `0x2C` go before `0x24`** —
`0x24` is the write that completes the window, and until the upper halves are in
place it completes it somewhere catastrophic.

Start the file with `echo -off` and use no `echo` statements.

The specification asks for the card's memory decode to be cleared before its BAR
is resized. The generator leaves that write out, because on two machines here it
hangs the firmware rather than helping, and two others were fine without it.
`-x` puts it back. Never use it on the card driving the display.

The Windows EFI System Partition is a convenient place for the script, writable
from Windows with `mountvol X: /S`.

### 5. Run it

Boot the shell. Check the addressing first:

    mm 0x<bus>0000000 -pcie -w 4 -n

This must return your card's device and vendor ID — `56A68086` for an A310. If
it does not, stop.

Then:

    fs3:\rebar.nsh
    fs3:\EFI\Microsoft\Boot\bootmgfw.efi

`map -r` lists the filesystems. The Windows ESP is the one holding
`\EFI\Microsoft\Boot\bootmgfw.efi`.

### 6. Automate it

Put `rebar.nsh` and [`startup.nsh`](startup.nsh) at the root of the shell's USB
stick. `startup.nsh` runs by itself, so booting the stick is the whole
procedure. **ESC** during the countdown skips it.

Keep both files on the shell stick and refer to `rebar.nsh` with no `fs`
number. Filesystem numbering shifts when you add or remove a card, so
`fs3:\rebar.nsh` stops resolving; a relative name follows the stick the shell
booted from. The supplied `startup.nsh` searches `fs0` to `fs5` for the Windows
boot manager for the same reason.

This survives renumbering. It does not survive **renumbering of the PCI buses** —
see the second entry under [Do not](#do-not).

---

## Machines with no window above 4 GiB

`-b` will place the window anywhere you name, and on Linux that is enough:
`pci=nocrs` makes the kernel ignore ACPI and the hardware routes the addresses
fine.

**Windows does not accept it.** Measured on an HP Z230: with the BAR written to
an address outside the host bridge's `_CRS`, Windows came up with the BAR back
below 4 GiB and the Resizable BAR control register reprogrammed to a size that
fits there. It does this silently.

On such a machine the window has to be declared in ACPI before Windows reads it,
which is a patched DSDT injected at boot and a separate piece of work:
[intel-arc-win-no4g](https://github.com/the13th-undecimber/intel-arc-win-no4g).
That procedure uses `-b` and this same script for the second half.

---

## Worked example

One machine's values, to show the shape of the answer. Lenovo ThinkStation P520,
Arc A310 at `b5:00.0` in slot 4, GT 1030 driving the display from slot 2.

    pci0000:b2 → b2:00.0 → b3:00.0 → b4:01.0 → b5:00.0 (A310)
    host bridge window: 0x4C000000000 – 0x4FFFFFFFFFF

| What | Range |
|---|---|
| `b2:00.0` window | `4C000000000` – `4C1FFFFFFFF` (8 GiB) |
| `b3:00.0` window | `4C000000000` – `4C0FFFFFFFF` (4 GiB) |
| `b4:01.0` window | `4C000000000` – `4C0FFFFFFFF` (4 GiB) |
| switch's own BAR0 | `4C100000000` (8 MiB) |
| A310 BAR 2 | `4C000000000` (4 GiB) |

`rebar.nsh`:

    echo -off
    mm 0xB50000428 0x00000C22 -pcie -w 4
    mm 0xB50000018 0x00000000 -pcie -w 4
    mm 0xB5000001C 0x000004C0 -pcie -w 4
    mm 0xB30000010 0x00000000 -pcie -w 4
    mm 0xB30000014 0x000004C1 -pcie -w 4
    mm 0xB20000028 0x000004C0 -pcie -w 4
    mm 0xB2000002C 0x000004C1 -pcie -w 4
    mm 0xB20000024 0xFFF10001 -pcie -w 4
    mm 0xB30000028 0x000004C0 -pcie -w 4
    mm 0xB3000002C 0x000004C0 -pcie -w 4
    mm 0xB30000024 0xFFF10001 -pcie -w 4
    mm 0xB40100028 0x000004C0 -pcie -w 4
    mm 0xB4010002C 0x000004C0 -pcie -w 4
    mm 0xB40100024 0xFFF10001 -pcie -w 4

The run this was taken from also began with `mm 0xB50000004 0x0000 -pcie -w 2`,
the memory-decode-off write, which is what `-x` emits. It is left out above
because the generator leaves it out.

---

## Verified

**Lenovo ThinkStation P520** — Xeon W-2123, 32 GB, Windows 11 25H2, Intel driver
32.0.101.9175, Secure Boot off, Above 4G Decoding disabled. **Arc A310** in slot
4, **GT 1030** in slot 2 driving the display.

**Result:** BAR 2 at 4 GiB. Intel Graphics Software reports **Resizable BAR:
enabled**. No warning in Device Manager. oneAPI enumerates the card and Blender's
Cycles renders on it.

**Nothing else has been tested.** One machine, a handful of boots. Not tested:
sustained load, sleep and resume, Windows Update.

Machines with no MMIO window above 4 GiB are now covered, but not by this
procedure alone — see [above](#machines-with-no-window-above-4-gib).

**The BAR resets at every power-off.** Every boot goes through the shell.

Nothing is written to firmware. Cut the power and the machine is as it was.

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
