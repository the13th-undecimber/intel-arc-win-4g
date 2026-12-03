#!/bin/bash
# gen-rebar-nsh.sh - read this machine's PCI layout and write the UEFI Shell
# script that gives an Intel Arc card a large BAR under Windows.
#
#   sudo bash ./gen-rebar-nsh.sh              write rebar.nsh here
#   sudo bash ./gen-rebar-nsh.sh -o /mnt/usb  write it somewhere else
#   sudo bash ./gen-rebar-nsh.sh -d 0000:b5:00.0
#
# Nothing is changed. This only reads.
#
# Run it on the machine you are going to use, in the configuration you are
# going to use, with the Arc drivers held back:
#
#   boot a Linux live USB with  modprobe.blacklist=i915,xe
#
# Every address it emits contains a PCI bus number. Move a card, add a card,
# remove a card, and those numbers can change. Run this again whenever the
# hardware changes; do not reuse an old rebar.nsh.

set -u

OUT=.
DEV=
MAXIDX=

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUT=$2; shift 2 ;;
        -d) DEV=$2; shift 2 ;;
        -m) MAXIDX=$2; shift 2 ;;
        -h|--help)
            awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"
            exit 0 ;;
        *)  echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*" >&2; }

# SYSROOT lets the test harness point this at a captured machine. Empty in use.
SYSROOT=${GEN_REBAR_SYSROOT:-}
SYS=$SYSROOT/sys/bus/pci/devices
IOMEM=$SYSROOT/proc/iomem
DEVROOT=$SYSROOT/sys/devices

[ -n "$SYSROOT" ] || [ "$(id -u)" = 0 ] || \
    die "run this with sudo (it reads /proc/iomem)"

# Extended config space, little-endian, straight out of sysfs. No setpci needed.
cfg32() {
    local v
    v=$(od -An -tx4 -j "$2" -N4 "$SYS/$1/config" 2>/dev/null | tr -d ' \n')
    [ ${#v} = 8 ] || return 1
    printf '%s\n' "$v"
}

# ------------------------------------------------------------------ device ---

# Linux resource flags we care about.
F_MEM=0x200
F_PREFETCH=0x2000

# Is line N of this device's resource file a prefetchable memory BAR that holds
# an address? Prints "start size" if so.
pref_bar() {
    local line start end flags
    line=$(sed -n "${2}p" "$SYS/$1/resource" 2>/dev/null) || return 1
    set -- $line
    start=$1; end=$2; flags=$3
    [ $(( flags & F_PREFETCH )) -ne 0 ] || return 1
    [ $(( start )) -ne 0 ] || [ $(( end )) -ne 0 ] || return 1
    printf '%d %d\n' "$(( start ))" "$(( end - start + 1 ))"
}

if [ -z "$DEV" ]; then
    for d in "$SYS"/*; do
        bdf=${d##*/}
        [ -r "$d/class" ] || continue
        case "$(cat "$d/class")" in 0x03*) ;; *) continue ;; esac
        [ "$(cat "$d/vendor" 2>/dev/null)" = "0x8086" ] || continue
        [ -r "$d/resource2_resize" ] || continue
        DEV=$bdf
        break
    done
fi
[ -n "$DEV" ] || die "no Intel graphics device with a resizable BAR found"
[ -r "$SYS/$DEV/resource2_resize" ] || die "$DEV has no resizable BAR 2"

if [ -e "$SYS/$DEV/driver" ]; then
    say "WARNING: a driver is bound to $DEV."
    say "         Boot with modprobe.blacklist=i915,xe so the values read here"
    say "         are the ones the firmware left, not the ones a driver set."
    say
fi

VENDEV=$(printf '%s%s' \
    "$(cut -c3- < "$SYS/$DEV/device")" "$(cut -c3- < "$SYS/$DEV/vendor")")
VENDEV=$(echo "$VENDEV" | tr 'a-f' 'A-F')

# ------------------------------------------------------------------- sizes ---

# resource2_resize is a bitmap: bit n means 2^n MiB is accepted.
BITMAP=$(cat "$SYS/$DEV/resource2_resize")
IDX=
i=0
while [ "$i" -lt 48 ]; do
    [ $(( (0x$BITMAP >> i) & 1 )) -eq 1 ] && IDX=$i
    i=$(( i + 1 ))
done
[ -n "$IDX" ] || die "$DEV advertises no resizable BAR sizes"
[ -n "$MAXIDX" ] && [ "$MAXIDX" -lt "$IDX" ] && IDX=$MAXIDX

BARSIZE=$(( 1 << (IDX + 20) ))

human() {
    local b=$1
    if   [ "$b" -ge $(( 1 << 30 )) ]; then echo "$(( b >> 30 )) GiB"
    elif [ "$b" -ge $(( 1 << 20 )) ]; then echo "$(( b >> 20 )) MiB"
    else echo "$b B"; fi
}

CURCTL=$(cfg32 "$DEV" 0x428) || die "cannot read $DEV config space at 0x428"
CURIDX=$(( (0x$CURCTL >> 8) & 0x3f ))

# 0x420 is where the capability has to be for 0x428 to mean what we think.
CAPID=$(cfg32 "$DEV" 0x420) || die "cannot read $DEV config space at 0x420"
[ $(( 0x$CAPID & 0xffff )) -eq $(( 0x15 )) ] || die \
"$DEV has no Resizable BAR capability at 0x420 (found id 0x$(printf %04x $(( 0x$CAPID & 0xffff )))).
       Every offset this script emits assumes it is there. Stopping."

# ------------------------------------------------------------------- chain ---

# /sys/devices/pci0000:b2/0000:b2:00.0/0000:b3:00.0/0000:b4:01.0/0000:b5:00.0
# First component is the host bridge, last is the card, the rest are bridges
# whose windows all have to move.
PATHS=$(readlink -f "$SYS/$DEV") || die "cannot resolve $DEV in sysfs"
PATHS=${PATHS#"$DEVROOT"/}
HOSTBR=${PATHS%%/*}
ROOTBUS=${HOSTBR#pci}

BRIDGES=
rest=${PATHS#*/}
while [ "$rest" != "${rest#*/}" ]; do
    BRIDGES="$BRIDGES ${rest%%/*}"
    rest=${rest#*/}
done
BRIDGES=${BRIDGES# }
[ -n "$BRIDGES" ] || die "$DEV sits directly on the root bus; nothing to do here"

NBR=$(set -- $BRIDGES; echo $#)

# ------------------------------------------------------------------ window ---

# Top-level /proc/iomem entries are host bridge windows. Take the one belonging
# to this card's host bridge that lives above 4 GiB.
WSTART=; WEND=
while IFS= read -r line; do
    case "$line" in
        [0-9a-f]*": PCI Bus $ROOTBUS") ;;
        *) continue ;;
    esac
    r=${line%% :*}
    s=0x${r%%-*}; e=0x${r##*-}
    [ $(( s )) -ge $(( 1 << 32 )) ] || continue
    if [ -z "$WSTART" ] || [ $(( e - s )) -gt $(( WEND - WSTART )) ]; then
        WSTART=$(( s )); WEND=$(( e ))
    fi
done < "$IOMEM"

[ -n "$WSTART" ] || die \
"this machine publishes no MMIO window above 4 GiB for host bridge $ROOTBUS.
       The procedure in the README does not cover that case."

# ------------------------------------------------------------------ layout ---

# Each bridge forwards a window starting at the same base. The deepest one only
# has to cover the card's BAR; every bridge above it also has to contain the
# BARs of the bridge below, which by definition sit outside that bridge's own
# window. So the windows grow as you go up, and each bridge's own BAR is placed
# immediately above the window of the bridge beneath it.
MIB=$(( 1 << 20 ))
roundup() { echo $(( ( ($1) + $2 - 1 ) / $2 * $2 )); }

# Bridge windows only have to be 1 MiB aligned, but every window this has been
# run against on real hardware was a power of two, naturally aligned. Address
# space above 4 GiB costs nothing here, so stay on the tested shape.
pow2() {
    local n=$MIB
    while [ "$n" -lt "$1" ]; do n=$(( n << 1 )); done
    echo "$n"
}

set -- $BRIDGES
i=$NBR
SIZES=; OWNAT=; OWNSZ=
need=$BARSIZE
while [ "$i" -ge 1 ]; do
    eval "br=\${$i}"
    need=$(pow2 "$need")
    SIZES="$need $SIZES"

    own=0
    if [ "$i" -gt 1 ]; then
        for n in 1 2 3 4 5 6; do
            if out=$(pref_bar "$br" "$n"); then
                own=${out##* }
                break
            fi
        done
    fi
    OWNSZ="$own $OWNSZ"
    if [ "$own" -gt 0 ]; then
        OWNAT="$need $OWNAT"
        need=$(( need + $(roundup "$own" "$MIB") ))
    else
        OWNAT="0 $OWNAT"
    fi
    i=$(( i - 1 ))
done
TOTAL=$(pow2 "$need")

# What we are about to move is not an obstacle to itself: the card's present
# BAR, every bridge window along the chain, and the own-BAR of every bridge
# below the root port all get rewritten. The root port's own BAR does not —
# nothing here writes its 0x10 — so it stays an obstacle like any other device.
# Anything else inside the window belongs to hardware we are not touching.
OURS=" $DEV "
set -- $BRIDGES
i=1
for br in $BRIDGES; do
    [ "$i" -gt 1 ] && OURS="$OURS $br "
    sec=$(cat "$SYS/$br/secondary_bus_number" 2>/dev/null) && \
        OURS="$OURS PCI Bus $(printf '%s:%02x' "${DEV%%:*}" "$sec") "
    i=$(( i + 1 ))
done

# Place the whole block at the lowest BAR-aligned address inside the window
# that nothing else is using.
BASE=$(roundup "$WSTART" "$TOTAL")
OCCUPIED=
while :; do
    [ $(( BASE + TOTAL - 1 )) -le "$WEND" ] || die \
"no room: need $(human $TOTAL) inside the window for host bridge $ROOTBUS"
    clash=0
    while IFS= read -r line; do
        case "$line" in *" : "*) ;; *) continue ;; esac
        r=${line%% :*}
        r=${r#"${r%%[![:space:]]*}"}        # /proc/iomem indents its children
        case "$r" in *[!0-9a-f-]*|'') continue ;; esac
        s=$(( 0x${r%%-*} )); e=$(( 0x${r##*-} ))
        [ "$s" -ge "$WSTART" ] && [ "$e" -le "$WEND" ] || continue
        [ "$s" = "$WSTART" ] && [ "$e" = "$WEND" ] && continue
        lbl=${line##*: }
        case "$OURS" in *" $lbl "*) continue ;; esac
        case " $OCCUPIED " in *" $lbl "*) ;; *) OCCUPIED="$OCCUPIED $lbl" ;; esac
        if [ "$s" -le $(( BASE + TOTAL - 1 )) ] && [ "$e" -ge "$BASE" ]; then
            clash=1; BASE=$(roundup $(( e + 1 )) "$TOTAL"); break
        fi
    done < "$IOMEM"
    [ "$clash" = 0 ] && break
done

# --------------------------------------------------------------------- out ---

# mm addresses in PCIE mode: (bus << 28) | (dev << 20) | (func << 12) | reg
mmaddr() {
    local bdf=$1 reg=$2 b d f
    bdf=${bdf#*:}
    b=0x${bdf%%:*}; bdf=${bdf#*:}
    d=0x${bdf%%.*}; f=0x${bdf##*.}
    printf '0x%X\n' $(( (b << 28) | (d << 20) | (f << 12) + reg ))
}

# Prefetchable base/limit pair, packed into one 32-bit write at 0x24.
baselimit() {
    local base=$1 size=$2 last=$(( $1 + $2 - 1 ))
    printf '0x%08X\n' $(( ((( last >> 20) & 0xFFF) << 20) \
                        | (1 << 16) \
                        | (((base >> 20) & 0xFFF) << 4) | 1 ))
}

OUTFILE=$OUT/rebar.nsh
exec 3>"$OUTFILE" || die "cannot write $OUTFILE"

{
printf '# generated by gen-rebar-nsh.sh for one specific machine\n'
printf '# %s : BAR 2 %s -> %s at 0x%X\n' \
    "$DEV" "$(human $(( 1 << (CURIDX + 20) )))" "$(human $BARSIZE)" "$BASE"
printf '# host bridge %s window 0x%X-0x%X\n' "$ROOTBUS" "$WSTART" "$WEND"
printf '#\n'
printf '# check first, by hand, that this returns %s:\n' "$VENDEV"
printf '#     mm %s -pcie -w 4 -n\n' "$(mmaddr "$DEV" 0)"
printf '#\n'
printf '# the bus numbers below are this configuration only. move any PCIe\n'
printf '# card and they can change. generate this again when that happens.\n'
printf 'echo -off\n'

printf 'mm %s 0x0000     -pcie -w 2\n' "$(mmaddr "$DEV" 0x04)"
printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$DEV" 0x428)" \
    $(( (0x$CURCTL & ~0x3f00) | (IDX << 8) ))
printf 'mm %s 0x00000000 -pcie -w 4\n' "$(mmaddr "$DEV" 0x18)"
printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$DEV" 0x1C)" $(( BASE >> 32 ))

set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    at=$(echo $OWNAT | cut -d' ' -f$i)
    if [ "$at" != 0 ]; then
        printf 'mm %s 0x00000000 -pcie -w 4\n' "$(mmaddr "$br" 0x10)"
        printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x14)" \
            $(( (BASE + at) >> 32 ))
    fi
    i=$(( i + 1 ))
done

set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    printf 'mm %s %s -pcie -w 4\n' "$(mmaddr "$br" 0x24)" \
        "$(baselimit "$BASE" "$sz")"
    printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x28)" $(( BASE >> 32 ))
    printf 'mm %s 0x%08X -pcie -w 4\n' "$(mmaddr "$br" 0x2C)" \
        $(( (BASE + sz - 1) >> 32 ))
    i=$(( i + 1 ))
done
} >&3
exec 3>&-

# ------------------------------------------------------------------ report ---

say "device        $DEV  ($VENDEV)"
say "BAR 2         $(human $(( 1 << (CURIDX + 20) ))) -> $(human $BARSIZE)"
say "host bridge   $ROOTBUS, window 0x$(printf %X $WSTART)-0x$(printf %X $WEND)"
say "bridges       $BRIDGES"
set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    at=$(echo $OWNAT | cut -d' ' -f$i)
    extra=
    [ "$at" != 0 ] && extra="  (own BAR at 0x$(printf %X $(( BASE + at ))))"
    say "              $br  0x$(printf %X $BASE)-0x$(printf %X $(( BASE + sz - 1 )))  $(human $sz)$extra"
    i=$(( i + 1 ))
done
say "BAR 2 goes to 0x$(printf %X $BASE)"
[ -n "$OCCUPIED" ] && say "stepped over  $OCCUPIED"
say
say "written to    $OUTFILE"
say
say "Check the arithmetic from Linux first. Writing it with setpci and reading it"
say "back costs nothing and a power cycle undoes it:"
set -- $BRIDGES
i=1
for sz in $SIZES; do
    eval "br=\${$i}"
    say "  sudo setpci -s ${br#*:} 24.l=$(baselimit "$BASE" "$sz") 28.l=$(printf '%08X' $(( BASE >> 32 ))) 2c.l=$(printf '%08X' $(( (BASE + sz - 1) >> 32 )))"
    i=$(( i + 1 ))
done
say
say "Then in the shell, before running anything, check the addressing by hand:"
say "  mm $(mmaddr "$DEV" 0) -pcie -w 4 -n     must return $VENDEV"
say
say "If it returns anything else, the bus numbers have moved. Generate again."
