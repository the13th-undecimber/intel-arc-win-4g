# Technical notes

Background for [intel-arc-win-4g](README.md). The README is the procedure; this
is why it works and what was measured.

**A note on what is what.** Sections headed **Measured** describe something
observed on real hardware, with the output it produced — on the Lenovo
ThinkStation P520 described in the README unless another machine is named.
Everything else is background. Where the two disagree, believe the measurement.

- [Why the firmware leaves the BAR small](#why-the-firmware-leaves-the-bar-small)
- [Above 4G Decoding is not the thing to check](#above-4g-decoding-is-not-the-thing-to-check)
- [Why an Arc Pro works and a consumer Arc does not](#why-an-arc-pro-works-and-a-consumer-arc-does-not)
- [The Resizable BAR capability](#the-resizable-bar-capability)
- [Bridge window registers](#bridge-window-registers)
- [The order of the three writes](#the-order-of-the-three-writes)
- [The switch inside the card](#the-switch-inside-the-card)
- [Why Windows accepts it](#why-windows-accepts-it)
- [The display card and the decode write](#the-display-card-and-the-decode-write)
- [Machines with no window above 4 GiB](#machines-with-no-window-above-4-gib)
- [Comparison with the Dell 5820 method](#comparison-with-the-dell-5820-method)
- [The mm command](#the-mm-command)
- [Measurements](#measurements)

---

## Why the firmware leaves the BAR small

A Resizable BAR negotiation has two halves: the card advertises the sizes it
accepts, and *something* writes the chosen size into the card's control
register before resources are assigned. Firmware that supports Resizable BAR
does the second half at POST.

Firmware that does not support it simply never writes that register. The card
keeps whatever size it powered up with — 256 MiB on every consumer Arc seen
here — and the firmware places a 256 MiB BAR, which is correct behaviour for
what the card is asking for.

So on a machine like this there is nothing broken to repair. There is a register
nobody writes. This procedure writes it, and then has to fix up the bridge
windows by hand because the firmware already finished its own resource
assignment on the old assumption.

---

## Above 4G Decoding is not the thing to check

The BIOS option governs where the firmware is willing to place 64-bit BARs
during POST and whether it describes that space to the operating system. It is
not a switch for Resizable BAR, and it is not a reliable indicator of whether
usable space above 4 GiB exists.

**Measured.** The verified machine has Above 4G Decoding **disabled** and
publishes four MMIO windows above 4 GiB regardless, one per host bridge, each
256 GiB.

What matters is what the firmware actually publishes, which is visible in
`/proc/iomem` as root. An unprivileged read returns zeroes.

---

## Why an Arc Pro works and a consumer Arc does not

**Measured.** The ReBAR control register, read with the drivers blacklisted so
nothing but firmware has touched the card:

| Card | `0x428` | Size index | Size |
|---|---|---|---|
| Arc Pro B60 24GB | `0x00000f22` | 15 | 32 GiB |
| Arc A310 | `0x00000822` | 8 | 256 MiB |

**The Pro card ships with the large size already written.** The firmware does
not need to negotiate anything; it reads 32 GiB, finds room in the window it
publishes above 4 GiB, and places it. It works out of the box on a machine with
no Resizable BAR support at all.

The A310 ships at 256 MiB and nothing ever changes that.

This is the whole of the asymmetry. It is not that the Pro card is supported
and the consumer card is not — it is that one of them asks for what it wants
and the other waits to be asked.

---

## The Resizable BAR capability

A PCI Express extended capability in the card's configuration space. On every
Arc card seen here it sits at offset `0x420`, with the first entry's capability
register at `0x424` and its control register at `0x428`.

The control register packs three things:

| Bits | Meaning |
|---|---|
| 2:0 | which BAR this entry controls |
| 7:5 | how many resizable BARs the capability describes |
| 13:8 | the current size, as log2 of the size in MiB |

**Measured.** An A310 reads `0x00000822` before and `0x00000c22` after:

- `0x22` → bits 2:0 = `2`, so this entry controls **BAR 2**; bits 7:5 = `1`, so
  there is one resizable BAR on the card.
- bits 13:8 go from `0x08` to `0x0c`: 2^8 MiB = 256 MiB becomes 2^12 MiB = 4 GiB.

The sizes a card will accept are a bitmap, readable from Linux at
`/sys/bus/pci/devices/<bdf>/resource2_resize`, where bit *n* means 2^*n* MiB.
An A310 reads `0x1f00` — bits 8 through 12, so 256 MiB through 4 GiB.

**Why BAR 2.** On these cards BAR 0 is the register aperture (16 MiB, called
`GTTMMADR` in driver messages) and BAR 2 is the VRAM aperture. Only BAR 2 is
resizable. BAR 0 is the one whose failure stops a driver attaching at all,
because a driver that cannot reach the registers can do nothing.

The specification asks for the card's memory decode to be off while the size
changes, and the reason is sound: the size takes effect immediately, so a BAR
that was valid a moment ago is now the wrong size at the old address. It is
nonetheless left out of the generated script by default, because on the two
machines where the card being resized was also the console device, that single
write hung the firmware — see [below](#the-display-card-and-the-decode-write). Two
other machines were fine without it. `-x` emits it.

**Windows will reprogram this register.** If the size written here does not fit
anywhere Windows is willing to put it, Windows does not leave the card alone: it
writes a smaller size into `0x428` itself and places that. A BAR that comes back
at 256 MiB has not been ignored, it has been overruled.

---

## Bridge window registers

A PCI-to-PCI bridge forwards a prefetchable memory range to everything below it,
described by four registers:

| Offset | Width | Field |
|---|---|---|
| `0x24` | 16-bit | prefetchable memory base, bits 31:20 in bits 15:4 |
| `0x26` | 16-bit | prefetchable memory limit, same encoding |
| `0x28` | 32-bit | prefetchable base, upper 32 bits |
| `0x2C` | 32-bit | prefetchable limit, upper 32 bits |

The low nibble of `0x24` and `0x26` indicates 64-bit addressing (`1`) or 32-bit
(`0`). The window granularity is 1 MiB, and the limit's low 20 bits are implied
to be `0xFFFFF`.

    base  = (upper32_base  << 32) | ((base_reg  & 0xFFF0) << 16)
    limit = (upper32_limit << 32) | ((limit_reg & 0xFFF0) << 16) | 0xFFFFF

`0x24` and `0x26` are adjacent, so one 32-bit write sets both: limit in the high
half, base in the low half.

**Worked:** for `0x4C000000000` – `0x4C0FFFFFFFF` (4 GiB),

    0x28          = 0x000004C0
    0x2C          = 0x000004C0
    0x24 (32-bit) = 0xFFF10001      base 0x000|1, limit 0xFFF|1

For `0x4C000000000` – `0x4C1FFFFFFFF` (8 GiB), only `0x2C` differs: `0x000004C1`.

### The 32-bit / 64-bit indicator is writable here

The specification describes the low nibble as read-only, indicating what the
bridge supports. **Measured:** all three bridges in the chain reported `[32-bit]`
as the firmware had left them, and all three accepted `0xFFF10001` and read it
back unchanged, moving to 64-bit addressing. Whatever the specification says
about these bits, on this hardware they took the write.

A one-command check before relying on it:

    sudo setpci -s <bridge> 24.l=fff10001
    sudo setpci -s <bridge> 24.l

### Read back with setpci, not lspci

`lspci` reports bridge windows from the kernel's resource bookkeeping, not from
the registers. Writes made behind the kernel's back do not appear. The symptom
is an `lspci` output that contradicts itself:

    Region 2: Memory at e0000000 ... [size=256M]     ← kernel's record, stale
    BAR 2: current size: 4GB                          ← read from config space

The second line is true. Use `setpci` to read registers.

---

## The order of the three writes

The three registers do not describe three independent things. `0x24` carries
bits 31:20 of **both** the base and the limit, and `0x28`/`0x2C` carry the rest.
A window is only meaningful once all three agree, and the bridge forwards
whatever they currently say in the meantime.

Write `0x24` first, while `0x28` and `0x2C` still hold the firmware's values of
zero, and for the duration of two config writes the bridge is claiming

    0x00000000 – 0xFFFFFFFF

which is the whole 32-bit MMIO space — the console framebuffer, the disk
controller, the interrupt controller, everything. Traffic meant for other
devices goes down the bridge instead and is never answered.

**Measured.** Writing `0x24` first works on a Lenovo P520 and hangs an HP Z230
on the first bridge. Whether a machine survives it appears to come down to what
is behind that bridge and what the firmware is doing at the time, which is not
something to rely on.

Writing `0x28` and `0x2C` first has no such moment: until `0x24` is written the
base still exceeds the limit, so the window stays closed, and the single write
that opens it opens it in the right place.

This repository shipped the wrong order in its first version, in the generator
and in the worked example both. It went unnoticed because the machine it was
developed on is one of the ones that survives it.

---

## The switch inside the card

Arc cards put a PCIe switch between the GPU and the root port, so the chain from
the host bridge is three bridges deep, not one:

    host bridge → root port → switch upstream port → switch downstream port → GPU

**All three windows have to move.** Moving only the root port's leaves the GPU's
BAR outside its immediate parent.

**And the switch has a BAR of its own.** **Measured:** the upstream port carries
an 8 MiB prefetchable BAR. That BAR must sit **inside the root port's window and
outside the switch's own downstream window**, because a bridge does not claim
addresses it is forwarding.

This shows up in the firmware's own layout, which is 264 MiB where the GPU only
needs 256:

    e0000000-f07fffff : PCI Bus 0000:b3     root port      264 MiB
     e0000000-efffffff : PCI Bus 0000:b4    switch up      256 MiB
      e0000000-efffffff : PCI Bus 0000:b5   switch down    256 MiB
    (f0000000-f07fffff is the switch's own BAR, 8 MiB)

So the parent window is made larger than the child's, and the switch's BAR is
placed in the gap. Giving all three bridges the same window leaves the switch's
own BAR nowhere legal to live.

---

## Why Windows accepts it

This was the open question, and the reason the experiment was worth running:
Windows' PnP manager does its own resource arbitration, and could have thrown
the whole arrangement away at boot.

It did not. The card came up with the 4 GiB BAR, the driver attached without a
warning, and Intel's own software reported Resizable BAR as enabled.

The reason is that **the address range used was already described in ACPI.** The
firmware publishes a 256 GiB window per host bridge in `_CRS`, and the BAR was
placed inside the one belonging to the card's own bridge. From Windows' point of
view nothing is out of bounds; the devices are simply arranged differently
inside space the firmware said was theirs.

That was an inference when this was first written. It has since been tested on a
machine that publishes no such window, and it holds: step outside `_CRS` and
Windows undoes the work. See [below](#machines-with-no-window-above-4-gib).

---

## The display card and the decode write

**Measured, and the firmest result here.** Disabling the memory decode of the
graphics card that is currently driving the display hangs the machine, and no
way around it was found.

The test: BIOS video priority set to the A310's slot, monitor on the A310, GT
1030 still installed. Three attempts, all on the same instruction —
`mm 0xB50000004 0x0000`, the memory-decode disable, which was then the first
write in the script.

| Attempt | Console output after the write | GOP disconnected first | How invoked | Result |
|---|---|---|---|---|
| 1 | `echo` statements present | no | by hand | hang |
| 2 | silent | yes (`disconnect`, returned Success) | by hand | hang |
| 3 | silent | no | by hand | hang |
| 4 | silent | no | `startup.nsh`, automatic | hang |

Attempt 4 was run deliberately, after the automation was in place, to find out
whether the realistic accident — a configuration changed, the stick booted, and
nothing typed — fails any differently. It does not. Same instruction, same hang,
and the same recovery: pull the stick, cut the power, put the card back.

Attempt 2 is the interesting one. `disconnect <handle>` on the card's Graphics
Output Protocol handle succeeded and behaved exactly as intended — the console
stopped updating, the image froze, and the keyboard still responded — and the
machine still hung at the same instruction a moment later. So the cause is not
console writes landing on a dead framebuffer, and not the GOP protocol being
queried later by the Windows Boot Manager. It is the decode disable itself.

Two further observations from the same session: after `disconnect`, the shell
could no longer execute commands at all (a blind `reset` did nothing), and
during the hang the keyboard's Caps Lock LED still toggled, slowly. Something in
firmware was still running and something else was wedged.

**The same rule has now appeared five times across two machines and two
operating systems:**

| Machine | How | Target | Result |
|---|---|---|---|
| HP Z240 | UEFI Shell `mm` | primary GPU | hang |
| HP Z240 | UEFI Shell `mm` | secondary GPU | fine |
| HP Z240 | Linux, driver unbind | primary B580 | blackout, hang |
| Lenovo P520 | UEFI Shell `mm`, by hand | primary A310 | hang |
| Lenovo P520 | UEFI Shell `startup.nsh`, automatic | primary A310 | hang |

This is why the generator stopped emitting that write at all. The specification
wants it; the hardware here does not tolerate it on the console device; and on
the machines where the target is not the console device, omitting it does no
harm.

### Moving the BAR of the console card is survivable

The rule above is about that one write, not about the card. **Measured on an HP
Z230**, where the firmware insists on using the Arc as its console and the
generated script contains no decode-off write: both cards were driving a
display, the A310 went dark the moment the script ran, the GT 1030 carried on
uninterrupted, and the A310 came back by itself and was Windows' primary display
afterwards. The run completed normally.

What the firmware did between those two moments is not known. The observable
part is that the console survived because a second card was still presenting
one.

So the second card is not there to take the console away from the Arc — on that
machine nothing can. It is there so that something is still on screen while the
Arc is not.

The Linux side of this project solves the same problem differently — it asks
plymouth to quit and unbinds simpledrm before moving the BAR, which hands the
framebuffer back properly rather than pulling it out from underneath. There is
no equivalent move available from the shell.

### Choosing which card the firmware uses

Not always a BIOS setting. **Measured on an HP Z230**, with an A310 in slot 2
and a GT 1030 in slot 4:

| What was set | What happened |
|---|---|
| Slot 4 marked "primary VGA device", slot 2 marked "non-boot device" | console came up on the slot 2 card |
| Slot 2 card's Option ROM disabled | the device stayed enumerated; console unchanged |
| Slot 2 card's monitor unplugged | nothing displayed anywhere during POST |

So on that machine the setting is offered and disregarded, and the console
follows the lower-numbered slot. Whether swapping the cards between slots moves
it was not tried.

**Untried:** redirecting the firmware console to a serial port, so that no
graphics device is the console at all. The P520 has a COM header on the board,
though it takes a Lenovo-specific cable. Whether the firmware would then leave
the GPU alone is unknown.

---

## Machines with no window above 4 GiB

The procedure as written depends on the firmware already publishing MMIO space
above 4 GiB. An HP Z230 is the opposite case: it publishes nothing above 4 GiB,
which is why the Linux tool for these machines needs `pci=nocrs` to make the
kernel ignore ACPI and use the whole physical address space anyway.

**That `pci=nocrs` works at all proves the hardware routes those addresses to
PCI.** The path exists; only the description is missing. Which made the question
for Windows narrow and testable: **does Windows accept a BAR outside the host
bridge's `_CRS`?**

**Measured on an HP Z230: no.** With BAR 2 written to 4 GiB at `0x1000000000`
from the shell and the bridge windows following it, Windows booted with BAR 2 at
256 MiB at `0xD0000000` — back inside the declared space — and `0x428` back at
its default. Linux, from the same shell session, kept both. Windows does not
report any of this; the card simply comes up small.

So the answer is the harder one. The firmware's ACPI has to describe the window
before Windows reads it, which means patching the DSDT in memory between POST
and the Windows boot manager. That works, and it is a separate repository:
[intel-arc-win-no4g](https://github.com/the13th-undecimber/intel-arc-win-no4g).
It uses `-b` and this script for the second half of the job.

---

## Comparison with the Dell 5820 method

A [report on the ReBarUEFI
discussions](https://github.com/xCuri0/ReBarUEFI/discussions/410) describes
getting a 16 GiB BAR under Windows on a Dell Precision 5820 with an RTX 3080,
without flashing firmware. It is the closest prior art, and the differences are
instructive.

| | Dell Precision 5820 | This procedure |
|---|---|---|
| NVRAM change | required (`SocketCommonRcConfig`, MMIO-High granularity 1 GiB → 64 GiB) | **none** |
| Purpose-built EFI program | required | **none** |
| GOP driver stopped | yes | not needed (the target is not the display) |
| BAR assignment | left to Windows | written explicitly |
| Tooling | custom two-stage program | stock UEFI Shell, 14 `mm` commands |

The 5820 needed its NVRAM change because the window above 4 GiB was only 1 GiB
and had to be enlarged. Changing the firmware's *input* rather than patching its
*output* is the more elegant solution to that problem, and it keeps ACPI
consistent for free.

**The P520 needs none of it** because the firmware already publishes 256 GiB per
host bridge. There was nothing to enlarge. Whether a machine needs the harder
approach comes down to one `grep` of `/proc/iomem`.

The "none" in the second row belongs to this procedure specifically. A machine
with no window above 4 GiB has nothing to enlarge *and* nothing to place into,
and no setting that would change either — a Haswell C226 board has no
`SocketCommonRcConfig`. There the firmware's output has to be patched, which
does take a purpose-built EFI program, and that is what the other repository
contains. The elegant half of the fork is not always available.

---

## The mm command

The EDK2 shell's `mm` builds a PCIE address as:

    (Segment << 36) | (Bus << 28) | (Device << 20) | (Function << 12) | Register

So `b5:00.0` register `0x428` is `0xB50000428`, and `b4:01.0` register `0x24` is
`0xB40100024`.

**Verify the arithmetic before writing anything** by reading offset `0x00`,
which must return the device and vendor ID:

    mm 0xB50000000 -pcie -w 4 -n     → 56A68086 for an A310

**Use `-n`.** Without it, `mm` displays the value and waits for a replacement.
Anything typed next — including the next command — is read as that value,
rejected as malformed, and Enter walks on to the following register. It is easy
to write to several registers this way without meaning to.

`mm` given a value writes and returns, so scripts of writes need no `-n`.

The shell is available on Debian and Ubuntu as `efi-shell-x64`, which installs
`/usr/share/efi-shell-x64/shellx64.efi`. It must be the full build; the minimal
build has no `mm`. A quick check, since the strings are UTF-16:

    strings -el shellx64.efi | grep -ci smbiosview

A non-zero count means the debug command set is present.

---

## What a configuration change moves, and what it does not

Every address in the generated script contains a PCI bus number. A `.nsh` script
cannot read a register and branch on it, so there is no way for the script to
notice that a bus number has moved; it writes to the old address regardless of
what is now there. The failure is silent.

The damage is bounded. Every register involved is volatile: cut the power and
the machine is as it was. The worst case is that Windows does not start until
the shell stick is removed and the machine power-cycled.

### Filesystem numbering does move

The UEFI Shell numbers FAT volumes `fs0`, `fs1` and so on at every boot. Adding
or removing any card that carries a FAT partition shifts them, so an absolute
`fs3:\rebar.nsh` stops resolving.

Two changes remove that dependency:

- Keep `rebar.nsh` on the shell's own stick and call it with no `fs` prefix. When
  `startup.nsh` runs, the working directory is the volume the shell booted from,
  so a relative name follows the stick.
- Search `fs0` to `fs5` for `\EFI\Microsoft\Boot\bootmgfw.efi` with `if exist`
  rather than naming one.

**Both verified on the P520** across three configurations, including two with a
FAT-carrying card removed.

**This traded a loud failure for a quiet one.** The missing-file error used to
stop the script before it wrote anything. Nothing stops it now, which is why
regenerating after a hardware change is the procedure rather than a suggestion.

### Bus numbering did not move on the P520

Measured on the P520, A310 in slot 4 throughout, firmware slot enumeration order
2 → 4 → 1 → 3 → 6 → 5:

| Card removed | Position in enumeration order | A310's bus |
|---|---|---|
| x1 NVMe adapter | after the A310 | `b5` |
| x4 NVMe adapter | after the A310 | `b5` |
| GT 1030, slot 2 | **before the A310** | `b5` |

Three removals, one of them ahead of the card in enumeration order, and the
chain stayed `b2 → b3 → b4 → b5`. This firmware assigns each slot a fixed bus
range instead of packing numbers across populated slots, which the high starting
number is consistent with.

Do not generalise it:

- The card itself never moved slot. A different slot is a different root port
  and a different bus range.
- One machine's firmware. Packing bus numbers across populated slots is ordinary
  behaviour elsewhere, and consumer boards commonly do it.

So the rule stays as written. Regenerating costs one command.

---

## Measurements

### The machine

Lenovo ThinkStation P520, Xeon W-2123 (46-bit physical addressing), 32 GB,
Windows 11 25H2 on NVMe, Above 4G Decoding **disabled**, four PCI host bridges.

    40000000000-43fffffffff : PCI Bus 0000:00
    44000000000-47fffffffff : PCI Bus 0000:16
    48000000000-4bfffffffff : PCI Bus 0000:64
    4c000000000-4ffffffffff : PCI Bus 0000:b2   ← the A310's, 256 GiB, empty

PCIe cards: NVMe in slot 1, GT 1030 in slot 2, NVMe in slot 3, A310 in slot 4,
USB expansion in slot 6. The A310's host bridge carries nothing but the A310 and
its audio function; all four NVMe drives are on other host bridges, so a mistake
in this work cannot reach the boot path.

### Before

    ReBAR control   0x00000822         256 MiB
    supported       0x1f00             256 MiB … 4 GiB
    BAR 2           0xe0000000         256 MiB, below 4 GiB
    bridge windows  e0000000-f07fffff  264 MiB, 32-bit, all three

### After

    ReBAR control   0x00000C22         4 GiB
    BAR 2           0x4C000000000      4 GiB
    switch BAR0     0x4C100000000      8 MiB
    b2:00.0 window  4C000000000-4C1FFFFFFFF   8 GiB, 64-bit
    b3:00.0 window  4C000000000-4C0FFFFFFFF   4 GiB, 64-bit
    b4:01.0 window  4C000000000-4C0FFFFFFFF   4 GiB, 64-bit

Windows: Intel Graphics Software reports **Resizable BAR enabled**, driver
32.0.101.9175, no warning in Device Manager. oneAPI enumerates the card and
Blender's Cycles renders on it.

### Not measured

Whether it makes anything faster. Sustained load over hours. Sleep and resume.
Windows Update. Any other machine on this procedure alone.
