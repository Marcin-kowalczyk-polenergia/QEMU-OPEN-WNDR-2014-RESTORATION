#!/bin/sh
# SPDX-License-Identifier: MIT
# Run a finished image. All paths are relative to this script.
set -eu
CDPATH= cd -P -- "$(dirname -- "$0")"

usage='Usage: ./run.sh [--offline] [--lan] [--lan1=LINK ... --lan4=LINK]
  --lan             Put this host on the first free LAN port
  --lanN=host       Put this host on port N (192.168.1.250/24)
  --lanN=tap:NAME   Use an existing TAP, configured by you
  --lanN=bridge:BR  Attach to an existing isolated Linux bridge
  --lanN=socket:P   Listen on 127.0.0.1:P for one Ethernet peer
  --offline         Disconnect the WAN only

Example: ./run.sh --lan4=host --lan1=bridge:br-lab --lan2=socket:23001'
fail() { echo "$*" >&2; exit 2; }

# Older launch commands use LANn_TAP or LANn_PORT. Treat them like explicit links.
saved_link() {
    if [ -n "$1" ] && [ -n "$2" ]; then fail "LAN$3 has both a TAP and a socket"; fi
    saved=${1:+tap:$1}${2:+socket:$2}
}
saved_link "${LAN1_TAP:-}" "${LAN1_PORT:-}" 1; lan1=$saved
saved_link "${LAN2_TAP:-}" "${LAN2_PORT:-}" 2; lan2=$saved
saved_link "${LAN3_TAP:-}" "${LAN3_PORT:-}" 3; lan3=$saved
saved_link "${LAN4_TAP:-}" "${LAN4_PORT:-}" 4; lan4=$saved
auto_host=no
offline=no
for opt do
    case "$opt" in
        --lan) auto_host=yes ;;
        --offline) offline=yes ;;
        --lan1=?*) [ -z "$lan1" ] || fail 'LAN1 already assigned'; lan1=${opt#*=} ;;
        --lan2=?*) [ -z "$lan2" ] || fail 'LAN2 already assigned'; lan2=${opt#*=} ;;
        --lan3=?*) [ -z "$lan3" ] || fail 'LAN3 already assigned'; lan3=${opt#*=} ;;
        --lan4=?*) [ -z "$lan4" ] || fail 'LAN4 already assigned'; lan4=${opt#*=} ;;
        -h|--help) echo "$usage"; exit 0 ;;
        *) fail "$usage" ;;
    esac
done
# Resolve the convenience flag after explicit assignments, regardless of order.
case " $lan1 $lan2 $lan3 $lan4 " in *' host '*) auto_host=no ;; esac
if [ "$auto_host" = yes ]; then
    if   [ -z "$lan1" ]; then lan1=host
    elif [ -z "$lan2" ]; then lan2=host
    elif [ -z "$lan3" ]; then lan3=host
    elif [ -z "$lan4" ]; then lan4=host
    else fail 'All four LAN ports are assigned. Omit --lan or free one port.'
    fi
fi

if [ "$offline" = yes ]; then
    wan=hubport,id=wan,hubid=2
else
    wan=user,id=wan,restrict=off,ipv6=off,net=172.20.8.0/23,host=172.20.8.1,dns=172.20.8.3,dhcpstart=172.20.8.15
fi

# Use the checkout's build as a pair, or the two files in a standalone copy.
images=.
if [ -e build/vmlinux ] || [ -e build/router.cpio ]; then
    images=build
fi
for image in "$images/vmlinux" "$images/router.cpio"; do
    if [ ! -f "$image" ] || [ ! -s "$image" ]; then
        echo "Missing or empty $image. Finish the build with make or unpack both runtime images." >&2
        exit 1
    fi
done

disk=local/state.ext4
if [ -L local ] || [ -L "$disk" ]; then
    echo "Refusing a symbolic link in $disk" >&2
    exit 1
fi
if [ ! -e "$disk" ]; then
    echo "Missing $disk. Restore your saved disk or run ./create-disk.sh for factory settings." >&2
    exit 1
fi
for tool in qemu-system-mipsel debugfs flock; do
    command -v "$tool" >/dev/null || { echo "Install $tool first" >&2; exit 1; }
done

# Hold the lock through QEMU's exit. Inspect the disk before attaching it.
exec 9<local
flock -n 9 || { echo "Cannot lock $disk. Is this router running?" >&2; exit 1; }
if [ ! -f "$disk" ] || [ "$(stat -c %s "$disk")" != 33554432 ] ||
   [ "$(debugfs -R 'cat /wndr4500-nvram-r14' "$disk" 2>/dev/null)" != WNDR4500-NVRAM-R14 ]; then
    echo "Unrecognized settings disk $disk. Left untouched." >&2
    exit 1
fi

# Validate the complete wiring plan before creating any host interfaces.
seen=
claim() {
    case " $seen " in *" $1 "*) fail "LAN$n repeats $1. Use one link per endpoint." ;; esac
    seen="$seen $1"
}
check_name() {
    case "$1" in
        ''|.|..|*[!a-zA-Z0-9_.-]*|????????????????*) fail "Invalid interface name for LAN$n" ;;
    esac
}

managed=no
host=no
n=0
for link in "$lan1" "$lan2" "$lan3" "$lan4"; do
    n=$((n+1))
    value=${link#*:}
    case "$link" in
        '') continue ;;
        host)
            claim host
            managed=yes
            host=yes
            ;;
        bridge:*)
            managed=yes
            check_name "$value"
            [ -d "/sys/class/net/$value/bridge" ] || fail "LAN$n needs an existing Linux bridge named $value"
            claim "bridge:$value"
            ;;
        tap:*)
            check_name "$value"
            dev=/sys/class/net/$value
            [ -r "$dev/tun_flags" ] || fail "LAN$n needs an existing TAP named $value"
            read -r flags < "$dev/tun_flags"
            [ "$((flags & 2))" -ne 0 ] || fail "$value is not a TAP"
            claim "tap:$value"
            if [ -d "$dev/master/bridge" ]; then
                master=$(readlink "$dev/master")
                claim "bridge:${master##*/}"
            fi
            ;;
        socket:*)
            case "$value" in ''|0*|*[!0-9]*|??????*) fail "Invalid LAN$n port" ;; esac
            [ "$value" -le 65535 ] || fail "Invalid LAN$n port"
            claim "socket:$value"
            ;;
        *) fail "Unknown LAN$n connection. See ./run.sh --help." ;;
    esac
done

if [ "$managed" = yes ]; then
    for tool in ip sudo; do
        command -v "$tool" >/dev/null || fail "Install $tool first"
    done
    [ -c /dev/net/tun ] && [ -w /dev/net/tun ] || fail 'The host needs access to /dev/net/tun'
fi

if [ "$host" = yes ]; then
    # The host gets a connected subnet route, so check both wider and narrower routes.
    narrow=$(ip -4 route show table all root 192.168.1.0/24)
    wide=$(ip -4 route show table all match 192.168.1.0/24)
    wide=$(printf '%s\n' "$wide" | sed '/^default /d')
    if [ -n "$narrow" ] || [ -n "$wide" ]; then
        fail 'An existing route overlaps 192.168.1.0/24. See README.md for other LAN options.'
    fi
fi

# Only TAPs created here belong to the launcher. Leave borrowed links alone.
created=
remove_lan() {
    for tap in $created; do
        ip tuntap del dev "$tap" mode tap 2>/dev/null ||
            echo "Remove the temporary LAN with sudo ip tuntap del dev $tap mode tap" >&2
    done
}
trap remove_lan EXIT
trap 'exit 1' HUP INT TERM

# Keep one netdev per jack even when nothing is connected.
set --
n=0
for link in "$lan1" "$lan2" "$lan3" "$lan4"; do
    n=$((n+1))
    value=${link#*:}
    case "$link" in
        '')
            hub=$((n+1))
            if [ "$n" = 1 ]; then hub=1; fi  # hub 2 belongs to the WAN
            set -- "$@" "hubport,id=lan$n,hubid=$hub"
            continue ;;
        socket:*)
            echo "LAN$n Ethernet on 127.0.0.1:$value."
            set -- "$@" "socket,id=lan$n,listen=127.0.0.1:$value"
            continue ;;
        tap:*) tap=$value ;;
        host|bridge:*)
            tap=wndr$n
            if [ "$link" = host ]; then tap=wndr0; fi
            [ ! -e "/sys/class/net/$tap" ] || fail "$tap already exists. Left untouched."
            sudo ip tuntap add dev "$tap" mode tap user "$(id -u)"
            created="$tap $created"
            if [ "$link" = host ]; then
                sudo ip addr add 192.168.1.250/24 dev "$tap"
                echo 'Open http://192.168.1.1/ in your Linux browser once the router starts.'
            else
                sudo ip link set dev "$tap" master "$value"
                echo "LAN$n connected to bridge $value."
            fi
            sudo ip link set dev "$tap" up ;;
    esac
    echo "LAN$n Ethernet on $tap."
    set -- "$@" "tap,id=lan$n,ifname=$tap,script=no,downscript=no"
done

if [ "$offline" = yes ]; then echo 'WAN disconnected.'
else echo 'WAN uses QEMU user networking with outbound IPv4.'; fi
echo "Settings disk: $PWD/$disk. Type poweroff at the guest prompt to finish."
qemu-system-mipsel -M malta -cpu 24Kf -accel tcg -m 256 \
    -kernel "$images/vmlinux" -initrd "$images/router.cpio" \
    -append 'console=ttyS0 rdinit=/init panic=0 i8042.noaux initramfs_async=0' \
    -vga none -display none -monitor none -serial stdio \
    -drive "file=$disk,format=raw,if=ide,index=0" \
    -netdev "$1" -device e1000,romfile=,netdev=lan1,mac=52:54:00:12:34:56,addr=0x13 \
    -netdev "$wan" -device e1000,romfile=,netdev=wan,mac=52:54:00:12:34:57,addr=0x14 \
    -netdev "$2" -device e1000,romfile=,netdev=lan2,mac=52:54:00:12:34:58,addr=0x15.0,multifunction=on \
    -netdev "$3" -device e1000,romfile=,netdev=lan3,mac=52:54:00:12:34:59,addr=0x15.1 \
    -netdev "$4" -device e1000,romfile=,netdev=lan4,mac=52:54:00:12:34:5a,addr=0x15.2
