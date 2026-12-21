#!/bin/sh
# Portable POSIX sh setup for zram plus a disk-backed swap file.
set -eu

SCRIPT_PATH=/usr/local/sbin/setup-zram-swap
UNIT_PATH=/etc/systemd/system/zram-swap.service
OPENRC_PATH=/etc/init.d/zram-swap
SYSCONF_PATH=/etc/default/zram-swap
SWAPFILE=/swapfile
ZRAM_DEV=/dev/zram0
ZRAM_SIZE=${ZRAM_SIZE-}
SWAP_SIZE=${SWAP_SIZE-}
ACTION=help

log() { printf '%s\n' "[zram-swap] $*"; }
die() { printf '%s\n' "[zram-swap] ERROR: $*" >&2; exit 1; }
require_root() { [ "$(id -u)" -eq 0 ] || die "please run as root"; }
have() { command -v "$1" >/dev/null 2>&1; }
swap_is_active() { awk -v dev="$1" 'NR > 1 && $1 == dev { found=1 } END { exit !found }' /proc/swaps; }

detect_os() {
    OS_ID=unknown
    OS_NAME=unknown
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID=${ID:-unknown}
        OS_NAME=${PRETTY_NAME:-$OS_ID}
    fi
}

detect_init() {
    INIT=unknown
    if have systemctl && [ -d /run/systemd/system ]; then
        INIT=systemd
    elif have rc-update && [ -d /etc/init.d ]; then
        INIT=openrc
    fi
}

check_platform() {
    detect_os
    case "$OS_ID" in
        ubuntu|debian|centos|rhel|rocky|almalinux|ol|fedora|alpine) ;;
        *) die "unsupported distribution: $OS_NAME (supported: CentOS/RHEL, Ubuntu, Debian, Alpine)" ;;
    esac
    detect_init
    [ "$INIT" != unknown ] || die "unsupported init system on $OS_NAME (systemd or OpenRC is required)"
}

install_dependencies() {
    missing=
    have zramctl || missing="$missing zramctl"
    have swapon || missing="$missing swapon"
    have mkswap || missing="$missing mkswap"
    have modprobe || missing="$missing modprobe"
    [ -z "$missing" ] && return 0

    log "missing required tools:$missing"
    case "$OS_ID" in
        ubuntu|debian)
            have apt-get || die "apt-get is required to install dependencies"
            log 'installing packages: util-linux kmod'
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y util-linux kmod
            ;;
        centos|rhel|rocky|almalinux|ol|fedora)
            if have dnf; then
                log 'installing packages: util-linux kmod'
                dnf install -y util-linux kmod
            elif have yum; then
                log 'installing packages: util-linux kmod'
                yum install -y util-linux kmod
            else
                die "dnf or yum is required to install dependencies"
            fi
            ;;
        alpine)
            have apk || die "apk is required to install dependencies"
            log 'installing packages: util-linux kmod'
            apk add --no-cache util-linux kmod
            ;;
        *) die "cannot select a package manager for $OS_NAME" ;;
    esac

    have zramctl || die "zramctl is still unavailable after dependency installation"
    have swapon || die "swapon is still unavailable after dependency installation"
    have mkswap || die "mkswap is still unavailable after dependency installation"
    have modprobe || die "modprobe is still unavailable after dependency installation"
}

mem_bytes() { awk '/^MemTotal:/ { print $2 * 1024; exit }' /proc/meminfo; }

size_bytes() {
    value=$1
    case "$value" in
        *G|*g) awk -v n="${value%[Gg]}" 'BEGIN { printf "%.0f", n * 1024 * 1024 * 1024 }' ;;
        *M|*m) awk -v n="${value%[Mm]}" 'BEGIN { printf "%.0f", n * 1024 * 1024 }' ;;
        *K|*k) awk -v n="${value%[Kk]}" 'BEGIN { printf "%.0f", n * 1024 }' ;;
        *[0-9]) printf '%s\n' "$value" ;;
        *) die "invalid size: $value (use bytes or a suffix such as 512M/1G)" ;;
    esac
}

human_size() {
    if have numfmt; then numfmt --to=iec --suffix=B "$1" 2>/dev/null || printf '%s bytes' "$1";
    else printf '%s bytes' "$1";
    fi
}

confirm_install() {
    ram=$(mem_bytes)
    [ -n "$ram" ] || die "unable to determine physical memory"
    target_zram=$(size_bytes "${ZRAM_SIZE:-$((ram / 2))}")
    target_swap=$(size_bytes "${SWAP_SIZE:-$ram}")
    printf '%s\n' 'The following swap configuration will be applied:'
    printf '  physical memory: %s\n' "$(human_size "$ram")"
    printf '  zram capacity:   %s (logical, 50%% of RAM by default)\n' "$(human_size "$target_zram")"
    printf '  disk swap file:   %s (%s)\n' "$(human_size "$target_swap")" "$SWAPFILE"
    printf '%s' 'Continue? [y/N] '
    answer=
    if [ -t 0 ] || [ -r /dev/stdin ]; then
        read -r answer
    else
        die "install requires a confirmation on standard input"
    fi
    case "$answer" in
        y|Y|yes|YES|Yes) ;;
        *) log 'installation cancelled'; exit 0 ;;
    esac
}

stop_zram() {
    if [ -e "$ZRAM_DEV" ]; then
        if swap_is_active "$ZRAM_DEV"; then
            swapoff "$ZRAM_DEV" || die "cannot disable $ZRAM_DEV safely; no data was changed"
        fi
        zramctl --reset "$ZRAM_DEV" || die "cannot reset $ZRAM_DEV"
    fi
}

apply_config() {
    # Keep settings when the init system invokes this script later.
    if [ -f "$SYSCONF_PATH" ]; then . "$SYSCONF_PATH"; fi
    if [ -f /etc/conf.d/zram-swap ]; then . /etc/conf.d/zram-swap; fi
    have zramctl || die "zramctl is required; install util-linux (package: util-linux)"
    have swapon || die "swapon is required; install util-linux (package: util-linux)"
    have mkswap || die "mkswap is required; install util-linux (package: util-linux)"
    have modprobe || die "modprobe is required; install kmod (package: kmod)"
    ram=$(mem_bytes)
    [ -n "$ram" ] || die "unable to determine physical memory"
    zram_bytes=$(size_bytes "${ZRAM_SIZE:-$((ram / 2))}")
    swap_bytes=$(size_bytes "${SWAP_SIZE:-$ram}")
    [ "$zram_bytes" -gt 0 ] && [ "$swap_bytes" -gt 0 ] || die "swap sizes must be greater than zero"

    modprobe zram num_devices=1 2>/dev/null || modprobe zram
    stop_zram
    if [ -e "$ZRAM_DEV" ]; then
        zramctl --size "$zram_bytes" "$ZRAM_DEV"
    else
        zramctl --find --size "$zram_bytes" >/dev/null || die "unable to create zram device"
    fi
    mkswap -f "$ZRAM_DEV" >/dev/null
    swapon -p 100 "$ZRAM_DEV"
    log "zram enabled: $ZRAM_DEV ($(human_size "$zram_bytes"), priority 100)"

    # /swapfile is managed by this script. Recreate it when its size differs,
    # because shrinking an active swap file in place is unsafe.
    current=0
    [ -f "$SWAPFILE" ] && current=$(wc -c < "$SWAPFILE")
    if [ "$current" -ne "$swap_bytes" ]; then
        log "normalizing $SWAPFILE to $(human_size "$swap_bytes")"
        if swap_is_active "$SWAPFILE"; then
            swapoff "$SWAPFILE" || die "cannot disable $SWAPFILE safely; no data was changed"
        fi
        rm -f "$SWAPFILE"
        if have fallocate && fallocate -l "$swap_bytes" "$SWAPFILE" 2>/dev/null; then :;
        else
            blocks=$((swap_bytes / 1048576))
            [ "$blocks" -gt 0 ] || blocks=1
            dd if=/dev/zero of="$SWAPFILE" bs=1M count="$blocks" 2>/dev/null
        fi
    else
        # Reinitialize even when the size matches, so an old swap signature
        # or stale activation is brought back to the requested priority.
        if swap_is_active "$SWAPFILE"; then
            swapoff "$SWAPFILE" || die "cannot disable $SWAPFILE safely; no data was changed"
        fi
    fi
    chmod 600 "$SWAPFILE"
    mkswap -f "$SWAPFILE" >/dev/null
    swapon -p 10 "$SWAPFILE"
    grep -q "^$SWAPFILE[[:space:]]" /etc/fstab 2>/dev/null || \
        printf '%s none swap sw,nofail,pri=10 0 0\n' "$SWAPFILE" >> /etc/fstab
    log "disk swap enabled: $SWAPFILE ($(human_size "$swap_bytes"), priority 10)"
}

write_systemd() {
    mkdir -p /etc/default /etc/systemd/system
    printf '%s\n' "ZRAM_SIZE=${ZRAM_SIZE:-}" "SWAP_SIZE=${SWAP_SIZE:-}" > "$SYSCONF_PATH"
    cat > "$UNIT_PATH" <<EOF
[Unit]
Description=Configure zram compressed swap
After=local-fs.target
Before=swap.target
[Service]
Type=oneshot
EnvironmentFile=-$SYSCONF_PATH
ExecStart=$SCRIPT_PATH --apply
ExecStop=$SCRIPT_PATH --stop
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable zram-swap.service >/dev/null
    # A oneshot unit remains active after completion; start would therefore
    # skip reapplying a changed size on a repeated install.
    systemctl restart zram-swap.service
}

write_openrc() {
    mkdir -p /etc/conf.d
    printf '%s\n' "ZRAM_SIZE=${ZRAM_SIZE:-}" "SWAP_SIZE=${SWAP_SIZE:-}" > /etc/conf.d/zram-swap
    cat > "$OPENRC_PATH" <<EOF
#!/sbin/openrc-run
description="Configure zram compressed swap"
command="$SCRIPT_PATH"
command_args="--apply"
depend() { need localmount; after bootmisc; }
start_pre() { . /etc/conf.d/zram-swap; export ZRAM_SIZE SWAP_SIZE; }
stop() { $SCRIPT_PATH --stop; }
EOF
    chmod 0755 "$OPENRC_PATH"
    rc-update add zram-swap boot >/dev/null 2>&1 || true
    "$OPENRC_PATH" restart 2>/dev/null || "$OPENRC_PATH" start
}

install_config() {
    require_root
    check_platform
    have install || die "install command is required"
    confirm_install
    install_dependencies
    install -m 0755 "$0" "$SCRIPT_PATH"
    if [ "$INIT" = systemd ]; then
        write_systemd; log "enabled systemd startup"
    elif [ "$INIT" = openrc ]; then
        write_openrc; log "enabled OpenRC startup"
    else
        die "unsupported init system: use systemd or OpenRC"
    fi
    swapon --show 2>/dev/null || cat /proc/swaps
}

show_usage() {
    if [ ! -r /sys/block/zram0/mm_stat ]; then
        log "zram device is not available"
        return 0
    fi
    set -- $(cat /sys/block/zram0/mm_stat)
    original=${1:-0}
    compressed=${2:-0}
    memory=${3:-0}
    disksize=$(cat /sys/block/zram0/disksize 2>/dev/null || printf '0')
    if [ "$disksize" -gt 0 ]; then
        logical_pct=$(awk -v used="$original" -v size="$disksize" 'BEGIN { printf "%.2f", used * 100 / size }')
    else
        logical_pct=0
    fi
    if [ "$original" -gt 0 ]; then
        ratio=$(awk -v raw="$original" -v packed="$compressed" 'BEGIN { printf "%.2f", packed * 100 / raw }')
    else
        ratio=0
    fi
    ram=$(mem_bytes)
    ram_pct=$(awk -v used="$memory" -v total="$ram" 'BEGIN { printf "%.2f", used * 100 / total }')
    printf '%s\n' "zram usage:"
    printf '  device             %s\n' "$ZRAM_DEV"
    printf '  logical capacity   %s\n' "$(human_size "$disksize")"
    printf '  original data      %s (%s%% of capacity)\n' "$(human_size "$original")" "$logical_pct"
    printf '  compressed data    %s\n' "$(human_size "$compressed")"
    printf '  memory used        %s (%s%% of physical RAM)\n' "$(human_size "$memory")" "$ram_pct"
    printf '  compressed/raw     %s%%\n' "$ratio"
    printf '  compression saving %s%%\n' "$(awk -v r="$ratio" 'BEGIN { printf "%.2f", 100 - r }')"
}

show_status() {
    printf '%s\n' '=== zram-swap status ==='
    if [ -e "$ZRAM_DEV" ]; then
        zramctl 2>/dev/null || true
    else
        printf '%s\n' 'zram: not configured'
    fi
    printf '\n%s\n' '--- usage ---'
    show_usage
    printf '\n%s\n' '--- active swap ---'
    if have swapon; then swapon --show 2>/dev/null || cat /proc/swaps; else cat /proc/swaps; fi
    printf '\n%s\n' '--- startup ---'
    if have systemctl && [ -f "$UNIT_PATH" ]; then
        systemctl is-enabled zram-swap.service 2>/dev/null || true
        systemctl is-active zram-swap.service 2>/dev/null || true
    elif [ -f "$OPENRC_PATH" ]; then
        rc-status 2>/dev/null | grep -E 'zram-swap|Runlevel' || true
    else
        printf '%s\n' 'not installed'
    fi
}

usage() {
    cat <<EOF
Usage: $0 COMMAND [OPTIONS]

Commands:
  install             Install, configure, and enable zram plus disk swap
  status              Show zram, compression, swap, and startup status
  help                Show this help (default)

Install options:
  --zram-size SIZE    zram logical size (default: 50% of physical RAM)
  --swap-size SIZE    disk swap size (default: 100% of physical RAM)

Sizes accept bytes or K/M/G suffixes, for example 512M or 1G.

Examples:
  $0 install --zram-size 512M --swap-size 1G
  $0 status
EOF
}

if [ "$#" -gt 0 ]; then
    ACTION=$1
    shift
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --zram-size) [ "$#" -gt 1 ] || die "missing value for --zram-size"; ZRAM_SIZE=$2; shift 2 ;;
        --swap-size) [ "$#" -gt 1 ] || die "missing value for --swap-size"; SWAP_SIZE=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

case "$ACTION" in
    help) usage ;;
    install) require_root; install_config ;;
    status) show_status ;;
    # These flags are used only by the generated init-service definitions.
    --apply) require_root; apply_config ;;
    --stop) require_root; stop_zram ;;
    *) die "unknown command: $ACTION (try: $0 help)" ;;
esac
