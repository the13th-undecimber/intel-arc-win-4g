# intel-arc-win-4g

A large Resizable BAR for an Intel Arc card under **Windows**, on a machine whose
firmware will not set one up. No firmware modification, no NVRAM edit, no
compiled tool — a stock UEFI Shell and fifteen `mm` commands.

Why it works and what was measured: [TECHNICAL.md](TECHNICAL.md).

For the same problem on **Linux**, see
[hp-rebar-sleeper-system](https://github.com/the13th-undecimber/hp-rebar-sleeper-system),
which is a finished tool rather than a procedure.

- [Read this first](#read-this-first)
- [Does your machine qualify?](#does-your-machine-qualify)
- [What you need](#what-you-need)
- [The procedure](#the-procedure)
- [Worked example](#worked-example)
- [Automating it](#automating-it)
- [Verified](#verified)
- [Limits](#limits)
- [License and credits](#license-and-credits)

---

## Read this first

1. **This is a procedure, not a tool.** Every address here is specific to one
   machine and one slot. You work out your own. Copying the numbers below onto a
   different machine writes to whatever device happens to live at that address.
2. **One machine has been verified.** A Lenovo ThinkStation P520 with an Arc
   A310. Nothing else has been tried.
3. **You need a second graphics card.** The Arc card being resized cannot be the
   one driving your display. This is not a preference; the machine hangs.
4. **It does not persist.** The BAR resets at every power-off. Every boot goes
   through the UEFI Shell.

Nothing is written to firmware. Everything happens in PCI configuration space,
which is volatile: if anything goes wrong, cut the power and the machine comes
back exactly as it was.

---

## Does your machine qualify?

Three conditions. Check all three before starting.

**1. Your firmware already publishes an MMIO window above 4 GiB.**

This is the one that decides it. Boot a Linux live USB and run:

    sudo grep "PCI Bus" /proc/iomem

If you see a line starting at or above `100000000`, you have one. If every line
is below 4 GiB, this procedure will not work on your machine as written — see
[TECHNICAL.md](TECHNICAL.md#machines-with-no-window-above-4-gib).

Read it as root. An unprivileged user gets zeroes.

Do not go by the **Above 4G Decoding** setting in your BIOS. The verified
machine has it **disabled** and publishes four such windows regardless.

**2. You have a second graphics card, and it drives the display.**

Any card. On the verified machine an NVIDIA GT 1030 does the job. Set your BIOS
so that card is the primary display device, and attach your monitor to it.

**3. Your card's BAR is actually small.**

    sudo setpci -s <bdf> 428.l

`00000822` means 256 MiB and nobody has resized it. An Arc Pro B60 reads
`00000f22` — 32 GiB, already large, and it needs none of this.

---

## What you need

- **A UEFI Shell on a USB stick.** The full build, not the minimal one: the
  minimal build has no `mm`. On Debian or Ubuntu, `sudo apt install
  efi-shell-x64` gives you `/usr/share/efi-shell-x64/shellx64.efi`. Copy it to a
  FAT32 stick as `\EFI\BOOT\BOOTX64.EFI`.
- **Secure Boot turned off.** An unsigned shell will not start otherwise.
  **Check BitLocker first** — `manage-bde -status` — because changing Secure
  Boot on an encrypted volume asks for your recovery key at the next boot. This
  is the only step here that is not undone by a power cycle.
- **A Linux live USB**, for the survey in step 1.

---

## The procedure

### Step 1 — Survey the machine

From Linux, with the Arc drivers held back so nothing has touched the card:

    # boot the live USB with:  modprobe.blacklist=i915,xe

    ARC=$(lspci -Dn | awk '$2 ~ /^03/ && $3 ~ /^8086:/ {print $1; exit}')
    echo "$ARC"
    sudo setpci -s "$ARC" 428.l                              # current size
    cat /sys/bus/pci/devices/$ARC/resource2_resize           # sizes it accepts
    readlink -f /sys/bus/pci/devices/$ARC                    # the bridge chain
    sudo grep "PCI Bus" /proc/iomem                          # the windows
    lspci -tv                                                # the topology

From `readlink` you get the chain of bridges between the host bridge and the
card. Arc cards contain a PCIe switch, so expect **three** bridges: the root
port, the switch's upstream port, and the switch's downstream port. Every one of
them needs its window moved.

Check whether the switch's upstream port has a BAR of its own:

    sudo lspci -vv -s <switch upstream bdf> | grep -i "Region 0"

On the verified machine it is 8 MiB, and it has to be placed too.

### Step 2 — Choose an address and work out the values

Pick a range inside the host bridge window that your card sits under, aligned to
the BAR size you are asking for. The arithmetic for the bridge registers is in
[TECHNICAL.md](TECHNICAL.md#bridge-window-registers); the short version is:

| Offset | Width | What |
|---|---|---|
| `0x24` | 32-bit | prefetchable base (low 16) and limit (high 16) |
| `0x28` | 32-bit | prefetchable base, upper 32 bits |
| `0x2C` | 32-bit | prefetchable limit, upper 32 bits |

The parent's window must be **larger** than the child's if the switch has a BAR
of its own, because that BAR lives inside the parent's window and outside the
child's.

### Step 3 — Check the values in Linux first

Do not take the arithmetic to the shell untested. Write the same values with
`setpci` and read them back:

    sudo setpci -s <bridge> 24.l=<value>
    sudo setpci -s <bridge> 24.l

**Read them back with `setpci`, not `lspci`.** `lspci` shows the kernel's
bookkeeping for bridge windows, which does not know about writes made behind its
back, so it will keep showing the old values and look like a failure.

A mistake found here costs nothing. The same mistake found in the shell costs a
reboot and tells you nothing about why.

### Step 4 — Write the script

Put the writes in a `.nsh` script. `mm` addresses in PCIE mode are built as:

    (Bus << 28) | (Device << 20) | (Function << 12) | Register

So `b5:00.0` register `0x428` is `0xB50000428`.

Order: disable the card's memory decode, write the ReBAR control, move the
card's BAR, move the switch's BAR, then the three bridge windows from parent to
child.

**Keep the script silent.** Start it with `echo -off` and use no `echo`
statements. On the verified machine this is not strictly needed, but anything
that writes to the console after the card stops decoding is a hazard if you ever
run this with the target card as the display.

Put the script somewhere the shell can reach. The Windows EFI System Partition
works and is writable from Windows:

    mountvol X: /S

### Step 5 — Run it

Boot the UEFI Shell. **Verify the addressing before writing anything:**

    mm 0x<bus>0000000 -pcie -w 4 -n

This should return your card's device and vendor ID — `56A68086` for an A310. If
it does not, your address arithmetic is wrong; stop.

`-n` reads without entering the interactive editor. Without it, `mm` displays
the value and then waits for a new one, and anything you type next is read as
that value.

Then run the script and launch Windows:

    fs3:\rebar.nsh
    fs3:\EFI\Microsoft\Boot\bootmgfw.efi

`map -r` lists the filesystems; the Windows ESP is the one with
`\EFI\Microsoft\Boot\bootmgfw.efi` on it.

---

## Worked example

**These values are for one machine. They are here to show the shape of the
answer, not to be copied.**

Lenovo ThinkStation P520, Arc A310 at `b5:00.0` in slot 4, GT 1030 driving the
display from slot 2.

Bridge chain and the host bridge window it sits under:

    pci0000:b2 → b2:00.0 → b3:00.0 → b4:01.0 → b5:00.0 (A310)
    host bridge window: 0x4C000000000 – 0x4FFFFFFFFFF  (256 GiB, empty)

Target layout:

| What | Range |
|---|---|
| `b2:00.0` window | `4C000000000` – `4C1FFFFFFFF` (8 GiB) |
| `b3:00.0` window | `4C000000000` – `4C0FFFFFFFF` (4 GiB) |
| `b4:01.0` window | `4C000000000` – `4C0FFFFFFFF` (4 GiB) |
| switch's own BAR0 | `4C100000000` (8 MiB) |
| A310 BAR2 | `4C000000000` (4 GiB) |

`rebar.nsh`:

    echo -off
    mm 0xB50000004 0x0000     -pcie -w 2
    mm 0xB50000428 0x00000C22 -pcie -w 4
    mm 0xB50000018 0x00000000 -pcie -w 4
    mm 0xB5000001C 0x000004C0 -pcie -w 4
    mm 0xB30000010 0x00000000 -pcie -w 4
    mm 0xB30000014 0x000004C1 -pcie -w 4
    mm 0xB20000024 0xFFF10001 -pcie -w 4
    mm 0xB20000028 0x000004C0 -pcie -w 4
    mm 0xB2000002C 0x000004C1 -pcie -w 4
    mm 0xB30000024 0xFFF10001 -pcie -w 4
    mm 0xB30000028 0x000004C0 -pcie -w 4
    mm 0xB3000002C 0x000004C0 -pcie -w 4
    mm 0xB40100024 0xFFF10001 -pcie -w 4
    mm 0xB40100028 0x000004C0 -pcie -w 4
    mm 0xB4010002C 0x000004C0 -pcie -w 4

---

## Automating it

A file named `startup.nsh` at the root of the shell's own USB stick runs
automatically when the shell starts. Three lines turn the whole thing into
"choose the USB stick in the boot menu":

    echo -off
    fs3:\rebar.nsh
    fs3:\EFI\Microsoft\Boot\bootmgfw.efi

Press **ESC** during the countdown to skip it and get a prompt.

---

## Verified

**Lenovo ThinkStation P520** — Xeon W-2123, 32 GB, Windows 11 25H2, Intel
graphics driver 32.0.101.9175, Secure Boot off, Above 4G Decoding **disabled**.

**Arc A310** in PCIe slot 4, **GT 1030** in slot 2 driving the display.

**Result:** BAR 2 at 4 GiB. Intel's own Graphics Software reports **Resizable
BAR: enabled**. No warning on the device in Device Manager. oneAPI enumerates
the card and Blender's Cycles renders on it.

Nothing else has been tested.

---

## Limits

- **It needs a second graphics card.** Disabling the memory decode of the card
  that is driving the display hangs the machine. Three ways around it were tried
  and all three hung at the same instruction:
  [TECHNICAL.md](TECHNICAL.md#you-cannot-touch-the-display-card).
- **It does not survive a power cycle.** Every boot goes through the shell.
- **It needs Secure Boot off**, to run an unsigned shell.
- **Not tested:** sustained load over hours, sleep and resume, Windows Update,
  or any machine other than the one above.
- **Machines with no MMIO window above 4 GiB** need more than this — probably
  ACPI work. Untested.

---

## License and credits

Released under [CC0 1.0](LICENSE). Do what you like with it. No attribution
required.

Written with the help of Claude (Anthropic), which did the register arithmetic
and most of the log reading.

Prior art: a
[report on the ReBarUEFI discussions](https://github.com/xCuri0/ReBarUEFI/discussions/410)
describes getting a large BAR under Windows on a Dell Precision 5820 without
flashing, using a purpose-built EFI program and an NVRAM change. The approach
here needs neither, because the firmware on this machine already publishes the
address space; see [TECHNICAL.md](TECHNICAL.md#comparison-with-the-dell-5820-method).

If this works on a machine not listed above, or fails on one, an issue saying so
would be useful.
