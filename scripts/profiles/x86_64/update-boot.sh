#!/bin/sh
# trinity-pull.sh  TRINITY boot self-healing controller
#
# Detects dom0/domU via /proc/xen/capabilities
# Queries GitHub Releases for latest versions
# Verifies presence + SHA256 of every managed file
# Downloads/deploys ONLY what is missing or outdated
# Fails fast  no retry  on unrecoverable errors
#
# Partition rebuild from EMPTY (domU only):
#   boot/  apks/x86_64/  .alpine-release  .boot_repository
#
# dom0 (XEN-BOOT): cannot start empty (grub/syslinux required)
#   but recreates any missing managed file
#
# File repair strategy:
#   Needs download   vmlinuz initramfs modloop config System.map xen*.gz xen*.config APKs
#   Written inline   .alpine-release (version known) .boot_repository (empty marker)
#
# .alpine-release placement:
#   dom0: BOOT_MNT/.alpine-release  +  /opt/vm/base/apks/ (if exists)
#   domU: BOOT_MNT/.alpine-release
#
# Performance:
#   GitHub index.json always refreshed  release JSON cached until invalidated
#   SHA256 check before download  skip if local cache valid
#   SHA256 check before write  skip if dest already matches source
#   Kernel backup: 1 generation in /var/tmp/trinity-pull/backup/
#
set -e

###############################################################################
# CONFIGURATION
###############################################################################

GH_REPO="trinity-labs/trinity-boot"
GH_API="https://api.github.com/repos/${GH_REPO}/releases"
FLAVORS="lts"
ARCH="x86_64"
LOG_FILE="/var/log/trinity-pull.log"
DOWNLOAD_TMP="/var/tmp/trinity-pull"
CACHE_TMP="$DOWNLOAD_TMP/cache"
GH_TOKEN_FILE="/root/.config/gh/token"
DOMU_KERNEL_DIRS="/var/lib/xen/boot/kernel /opt/vm/base/boot"
DOM0_APK_MIN_FREE_KB=1048576
SCRIPT_MODE="${SCRIPT_MODE:-auto}"
DDM_REBUILD_NEEDED=0
DOM0_KERNEL_ARTIFACT_CHANGED=0
BAREMETAL_KERNEL_ARTIFACT_CHANGED=0
DOCKER_STOPPED_BY_UPDATE_BOOT=0
DOCKER_WAS_RUNNING=0
CONTAINERD_WAS_RUNNING=0
STATE_DIR="/var/lib/trinity/update-boot"
STATE_FILE="$STATE_DIR/status.env"
LOCK_FILE="/run/trinity-boot-update.flock"

###############################################################################
# LOGGING
###############################################################################

_log_print() {
    _color="$1" ; shift
    COLS=$(tput cols 2>/dev/null || echo 80) ; PAD=$((COLS - 4))
    MSG="$*" ; [ ${#MSG} -gt $PAD ] && MSG=$(printf '%.*s...' $((PAD - 3)) "$MSG")
    printf " ${_color}*\033[0m %s\n" "$MSG" | tee -a "$LOG_FILE" >&2
}
ebegin() {
    COLS=$(tput cols 2>/dev/null || echo 80) ; PAD=$((COLS - 10))
    MSG=$(printf '%s ...' "$*")
    [ ${#MSG} -gt $PAD ] && MSG=$(printf '%.*s...' $((PAD - 3)) "$MSG")
    printf ' \033[1;32m*\033[0m %-*s' "$PAD" "$MSG" | tee -a "$LOG_FILE" >&2
}
eend() {
    if [ "$1" -eq 0 ]; then
        printf '\033[34;1m[\033[0m \033[32;1mok\033[0m \033[34;1m]\033[0m\n' | tee -a "$LOG_FILE" >&2
    else
        printf '\033[34;1m[\033[0m \033[31;1m!!\033[0m \033[34;1m]\033[0m\n' | tee -a "$LOG_FILE" >&2
    fi
}
ok() {
    COLS=$(tput cols 2>/dev/null || echo 80) ; PAD=$((COLS - 10))
    MSG=$(printf '%s ...' "$*")
    [ ${#MSG} -gt $PAD ] && MSG=$(printf '%.*s...' $((PAD - 3)) "$MSG")
    printf ' \033[1;32m*\033[0m %-*s' "$PAD" "$MSG" | tee -a "$LOG_FILE" >&2
    printf '\033[34;1m[\033[0m \033[32;1mok\033[0m \033[34;1m]\033[0m\n' | tee -a "$LOG_FILE" >&2
}
log()  { _log_print "\033[1;32m" "$*"; }
info() { _log_print "\033[1;32m" "$*"; }
warn() { _log_print "\033[1;33m" "$*"; }
die()  {
    STATE_MESSAGE="$*"
    [ "${_LOCK_HELD:-0}" = "1" ] && command -v write_state >/dev/null 2>&1 && write_state "failed" || true
    _log_print "\033[1;31m" "FATAL: $*"
    exit 1
}

###############################################################################
# TRAP  remount RO on exit if script completed successfully
###############################################################################

_SCRIPT_OK=0
_LOCK_HELD=0
_cleanup() {
    local _exit_status=$?
    [ "$_LOCK_HELD" = "1" ] || return "$_exit_status"
    if [ "$_exit_status" -ne 0 ]; then
        case "${STATE_MESSAGE:-}" in
            ""|starting|completed) STATE_MESSAGE="Command failed (exit $_exit_status); see $LOG_FILE" ;;
        esac
        write_state "failed" || true
        warn "$STATE_MESSAGE" || true
    fi
    [ "${ROLE:-}" = "domU" ] && command -v reattach_modloop >/dev/null 2>&1 \
        && [ -n "${BOOT_MNT:-}" ] && [ -d "${BOOT_MNT:-/}" ] \
        && reattach_modloop "$BOOT_MNT" >/dev/null 2>&1 || true
    [ "${DOCKER_STOPPED_BY_UPDATE_BOOT:-0}" = "1" ] && command -v restart_docker_services >/dev/null 2>&1 \
        && restart_docker_services >/dev/null 2>&1 || true
    [ "$_SCRIPT_OK" = "1" ] && mountpoint -q "$BOOT_MNT" 2>/dev/null \
        && mount -o remount,ro "$BOOT_MNT" 2>/dev/null || true
    # Keep the lock inode: the kernel releases flock when descriptor 9 closes.
    return "$_exit_status"
}
trap _cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

###############################################################################
# LOCAL LOCK + STATE
###############################################################################

acquire_lock() {
    mkdir -p "$(dirname "$LOCK_FILE")"
    command -v flock >/dev/null 2>&1 || die "flock is required"
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        warn "Another boot/kernel update is running; leaving its state unchanged"
        exit 75
    fi
    _LOCK_HELD=1
}

write_state() {
    _state_result="$1"
    mkdir -p "$STATE_DIR"
    {
        printf 'HOST=%s\n' "$(hostname 2>/dev/null || echo unknown)"
        printf 'ROLE=%s\n' "${ROLE:-unknown}"
        printf 'MODE=%s\n' "${SCRIPT_MODE_RESOLVED:-unknown}"
        printf 'RESULT=%s\n' "$_state_result"
        printf 'RUN_DATE=%s\n' "$(date -u +%F)"
        printf 'START_EPOCH=%s\n' "${START_EPOCH:-$(date -u +%s)}"
        printf 'END_EPOCH=%s\n' "$(date -u +%s)"
        printf 'TARGET_ALPINE_TAG=%s\n' "${STATE_TARGET_ALPINE_TAG:-}"
        printf 'TARGET_ALPINE_VER=%s\n' "${STATE_TARGET_ALPINE_VER:-}"
        printf 'TARGET_KERNEL_TAG=%s\n' "${STATE_TARGET_KERNEL_TAG:-}"
        printf 'TARGET_KERNEL_VER=%s\n' "${STATE_TARGET_KERNEL_VER:-}"
        printf 'NEED_ALPINE=%s\n' "${NEED_ALPINE:-0}"
        printf 'NEED_KERNEL=%s\n' "${NEED_KERNEL:-0}"
        printf 'NEED_DOMU_KERNEL=%s\n' "${NEED_DOMU_KERNEL:-0}"
        printf 'NEED_DOMU_APKS=%s\n' "${NEED_DOMU_APKS:-0}"
        printf 'MESSAGE=%s\n' "${STATE_MESSAGE:-}"
    } > "${STATE_FILE}.tmp" || { warn "Cannot write update state: $STATE_FILE (check disk space and mount)"; return 1; }
    mv "${STATE_FILE}.tmp" "$STATE_FILE"
}

# Read the actual boot partition exported to each managed PVH guest. A cron
# timestamp or a delegated request is not proof that its modules are installed.
# mtools reads the image without mounting/writing a filesystem owned by a guest.
domu_boot_configs() (
    local _cfg _name _names _list
    _list="$1"
    : > "$_list" || return 1
    for _cfg in /etc/xen/auto/*.cfg; do
        [ -e "$_cfg" ] || { [ ! -L "$_cfg" ] || return 1; continue; }
        printf '%s\n' "$_cfg" >> "$_list"
    done
    _names=$(xl list 2>/dev/null) || return 1
    for _name in $(printf '%s\n' "$_names" | awk 'NR>1 && $1!="Domain-0" {print $1}'); do
        case "$_name" in *[!a-zA-Z0-9_.-]*) return 1 ;; esac
        _cfg="/etc/xen/configs/$_name.cfg"
        [ -r "$_cfg" ] || { warn "Missing Xen config for running guest $_name"; return 1; }
        printf '%s\n' "$_cfg" >> "$_list"
    done
)

domu_image_modloop_matches() (
    local _disk _target _expected _table _sector _start _offset _copy _rc
    _disk="$1"; _target="$2"; _expected="$3"
    [ -r "$_disk" ] || { warn "Guest boot disk unreadable: $_disk"; return 1; }
    _offset=0
    if ! printf '%s\n' "$_target" | grep -q '[0-9]$'; then
        _table=$(sfdisk -d "$_disk" 2>/dev/null) || return 1
        _sector=$(printf '%s\n' "$_table" | awk '/^sector-size:/{print $2; exit}')
        _start=$(printf '%s\n' "$_table" | sed -n 's/.* : start= *\([0-9][0-9]*\),.*/\1/p' | head -n1)
        case "$_sector:$_start" in *[!0-9:]*|:*|*:) return 1 ;; esac
        [ "$_sector" -gt 0 ] && [ "$_start" -gt 0 ] || return 1
        _offset=$((_sector * _start))
    fi
    _copy="$DOWNLOAD_TMP/domu-modloop-check.$$"
    rm -f "$_copy"
    if ! mcopy -i "$_disk@@$_offset" "::/boot/modloop-$FLAVORS" "$_copy"; then
        rm -f "$_copy"
        warn "Cannot read guest modloop from $_disk"
        return 1
    fi
    _rc=0
    sha256_check "$_copy" "$_expected" || _rc=1
    rm -f "$_copy"
    return "$_rc"
)

domu_sync_ready() (
    local _list _cfg _kernel _entry _disk _target _expected _seen _key _shared _mode _phase
    _phase=${1:-final}
    [ "$ROLE" = "dom0" ] || return 0
    # This compatibility check cannot be bypassed by the old cron-state override.
    command -v xl >/dev/null 2>&1 || return 1
    command -v mcopy >/dev/null 2>&1 || return 1
    command -v sfdisk >/dev/null 2>&1 || return 1
    _expected=$(gh_asset_sha256 "$DOMU_SYNC_EXPECTED_KERNEL_TAG" "modloop-$FLAVORS")
    case "$_expected" in ''|*[!a-f0-9]*) warn "Missing release modloop digest"; return 1 ;; esac
    [ "${#_expected}" = 64 ] || return 1
    _list="$DOWNLOAD_TMP/domu-boot-configs.$$"
    trap 'rm -f "$_list" "$DOWNLOAD_TMP/domu-modloop-check.$$"' EXIT
    domu_boot_configs "$_list" || return 1
    _seen=' '
    while IFS= read -r _cfg; do
        _kernel=$(tr '"' "'" < "$_cfg" | awk -F"'" '/^[[:space:]]*kernel[[:space:]]*=/ {print $2; exit}')
        case "$_kernel" in /var/lib/xen/boot/kernel/vmlinuz-*|/opt/vm/base/boot/vmlinuz-*) ;; *) continue ;; esac
        # Only images owned by our DDM publisher may be rebuilt by this Dom0.
        # A read-only data disk alone is not evidence of shared boot ownership.
        _shared=$(tr '"' "'" < "$_cfg" | awk -F"'" '
            /^[[:space:]]*#/ {next}
            {for(i=2;i<=NF;i+=2)
                if($i ~ /^file:\/(var\/lib\/xen|opt\/vm\/base)\/images\/modloop-boot\.img,xvd[a-z]+(1)?,(r|ro)$/) print $i}')
        _mode=owned
        if [ -n "$_shared" ]; then
            _entry=$_shared
            _mode=shared
        else
            _entry=$(tr '"' "'" < "$_cfg" | awk -F"'" '
                /^[[:space:]]*#/ {next}
                {for(i=2;i<=NF;i+=2) if($i ~ /^(file|phy):[^,]+,xvda(1)?,(w|rw|r|ro)$/) print $i}')
        fi
        # Refuse ambiguous or unsupported disk syntax instead of silently skipping it.
        [ "$(printf '%s\n' "$_entry" | wc -l)" -eq 1 ] && [ -n "$_entry" ] || {
            warn "Cannot identify guest boot disk in $_cfg"; return 1;
        }
        _disk=${_entry#*:}; _disk=${_disk%%,*}
        _target=${_entry#*,}; _target=${_target%%,*}
        case "$_disk" in /*) ;; *) return 1 ;; esac
        case "$_disk" in *[!a-zA-Z0-9_/.-]*) return 1 ;; esac
        _key="$_disk:$_target"
        case "$_seen" in *" $_key "*) continue ;; esac
        _seen="$_seen$_key "
        # During preflight only, the existing publisher may repair its own image.
        # Owned guest disks must already match, regardless of rebuild flags.
        if [ "$_mode" = shared ] && [ "$_phase" = preflight ] \
            && [ "${HAS_VM_BASE:-0}" = 1 ] \
            && [ -f /etc/xen/install/domu-ddm-boot.sh ] \
            && { [ "${NEED_DOMU_KERNEL:-0}" = 1 ] || [ "${DDM_REBUILD_NEEDED:-0}" = 1 ]; }; then
            info "Shared modloop managed by Dom0: $_cfg ($_disk); verification required after rebuild"
            continue
        fi
        if ! domu_image_modloop_matches "$_disk" "$_target" "$_expected"; then
            warn "Guest modloop does not match $DOMU_SYNC_EXPECTED_KERNEL_TAG: $_cfg ($_disk)"
            return 1
        fi
        info "Verified $_mode modloop: $_cfg ($_disk) -> $DOMU_SYNC_EXPECTED_KERNEL_TAG"
    done < "$_list"
)

###############################################################################
# SHA256
###############################################################################

sha256_file()  { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
sha256_check() { [ "$(sha256_file "$1")" = "$2" ]; }
sha256_match() {
    _s=$(sha256_file "$1") ; _d=$(sha256_file "$2")
    [ -n "$_s" ] && [ "$_s" = "$_d" ]
}

# Check file presence + optional SHA256 vs cache
# $1=target  $2=cache_source (optional)
file_intact() {
    [ -f "$1" ] || return 1
    [ -f "$2" ] && { sha256_match "$2" "$1" || return 1; }
    return 0
}

###############################################################################
# KERNEL BACKUP  1 generation, only if version differs
###############################################################################

backup_kernel() {
    _role="$1"
    _src="$DOWNLOAD_TMP/kernel-${_role}"
    _bak="$DOWNLOAD_TMP/backup/kernel-${_role}"
    [ -d "$_src" ] || return 0
    find "$_src" -maxdepth 1 -name "config-*-$FLAVORS" 2>/dev/null | grep -q . || return 0
    _cached_ver=$(find "$_src" -maxdepth 1 -name "config-*-$FLAVORS" 2>/dev/null \
        | head -n1 | sed 's/.*config-//')
    [ "$_cached_ver" = "$_kver" ] && return 0
    rm -rf "$_bak"
    mkdir -p "$DOWNLOAD_TMP/backup"
    cp -rf "$_src" "$_bak"
    info "  backup kernel-${_role} ${_cached_ver} -> $DOWNLOAD_TMP/backup/"
}

###############################################################################
# GITHUB API  index always fresh, release JSON cached until invalidated
###############################################################################

gh_wget() {
    if [ -n "$GH_TOKEN" ]; then
        wget -q -O- -T 15 --header "Cache-Control: no-cache" --header "Authorization: token $GH_TOKEN" "$@" 2>/dev/null
    else
        wget -q -O- -T 15 --header "Cache-Control: no-cache" "$@" 2>/dev/null
    fi
}

gh_release_cache() {
    _tag="$1"
    _cache="$CACHE_TMP/release-${_tag}.json"
    mkdir -p "$CACHE_TMP"
    [ -s "$_cache" ] && { echo "$_cache"; return 0; }
    gh_wget "${GH_API}/tags/${_tag}" > "${_cache}.tmp" \
        || { rm -f "${_cache}.tmp"; return 1; }
    [ -s "${_cache}.tmp" ] || { rm -f "${_cache}.tmp"; return 1; }
    mv "${_cache}.tmp" "$_cache"
    echo "$_cache"
}

gh_asset_sha256() {
    _cache=$(gh_release_cache "$1") || return 0
    awk -v n="$2" '$0~"\"" n "\""{found=1} found && /digest/{print; exit}' "$_cache" \
        | sed 's/.*sha256:\([a-f0-9]*\)".*/\1/'
}

gh_asset_updated_at() {
    _cache=$(gh_release_cache "$1") || return 0
    awk -v n="$2" '$0~"\"name\": *\"" n "\""{found=1} found && /"updated_at"/{print; exit}' "$_cache" \
        | sed 's/.*"updated_at": *"\([^"]*\)".*/\1/'
}

compact_utc_ts() {
    printf '%s' "$1" | sed 's/[^0-9]//g' | cut -c1-14
}

gh_asset_mtime_compact() {
    _ts=$(gh_asset_updated_at "$1" "$2")
    compact_utc_ts "$_ts"
}

file_mtime_compact() {
    [ -f "$1" ] || { echo ""; return; }
    date -u -r "$1" '+%Y%m%d%H%M%S' 2>/dev/null && return 0

    _epoch=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || true)
    [ -n "$_epoch" ] || { echo ""; return; }
    date -u -d "@$_epoch" '+%Y%m%d%H%M%S' 2>/dev/null \
        || date -u -D '%s' -d "$_epoch" '+%Y%m%d%H%M%S' 2>/dev/null \
        || echo ""
}

gh_asset_list() {
    _cache=$(gh_release_cache "$1") || die "Cannot fetch release: $1"
    grep '"name"' "$_cache" \
        | sed 's/.*"name": *"\([^"]*\)".*/\1/' \
        | grep -v '^$'
}

gh_latest_tag() {
    local _prefix _idx _page _body _tags _count
    _prefix="$1"
    _idx="$CACHE_TMP/index.tags"
    mkdir -p "$CACHE_TMP"
    if [ ! -s "$_idx" ]; then
        _page=1
        _body="${_idx}.page"
        : > "${_idx}.tmp"
        while :; do
            if ! gh_wget "${GH_API}?per_page=100&page=${_page}" > "$_body"; then
                rm -f "$_body" "${_idx}.tmp"
                return 1
            fi
            # Keep only tags; the release order must not determine which role exists.
            _tags=$(grep '"tag_name"' "$_body" \
                | sed 's/.*"tag_name": *"\([^"]*\)".*/\1/')
            _count=$(printf '%s\n' "$_tags" | grep -c . || true)
            [ -z "$_tags" ] || printf '%s\n' "$_tags" >> "${_idx}.tmp"
            [ "$_count" -lt 100 ] && break
            _page=$(( _page + 1 ))
        done
        rm -f "$_body"
        mv "${_idx}.tmp" "$_idx"
    fi
    grep "^${_prefix}" "$_idx" \
        | grep -v -- '-candidate$' \
        | sort -V | tail -n1
}

# Invalidate release JSON + index (called before upgrade)
gh_invalidate_cache() {
    rm -f "$CACHE_TMP/release-${1}.json" "$CACHE_TMP/index.json" "$CACHE_TMP/index.tags"
}

tag_alpine_ver() { printf '%s' "$1" | sed 's/alpine-dom[0U]*-//'; }
tag_kernel_ver() { printf '%s' "$1" | sed 's/kernel-dom[0U]*-//; s/-candidate$//'; }

###############################################################################
# ROLE + BOOT PARTITION
###############################################################################

detect_role() {
    case "$(hostname 2>/dev/null || true)" in
        TRINITY-XEN|ALPINE-XEN|TRINITY-LABS)
            echo "dom0"
            return 0
            ;;
    esac
    if [ -d /proc/xen ]; then
        [ -f /proc/xen/capabilities ] \
            && grep -q "control_d" /proc/xen/capabilities \
            && echo "dom0" || echo "domU"
        return 0
    fi
    echo "baremetal"
}

resolve_script_mode() {
    case "${SCRIPT_MODE:-auto}" in
        domu|dom0|dom0-vm|domu-kernel)
            printf '%s\n' "$SCRIPT_MODE"
            return 0
            ;;
        auto)
            if [ "$ROLE" = "domU" ]; then
                echo "domu"
            elif [ "$ROLE" = "baremetal" ]; then
                echo "domu-kernel"
            elif [ -d /opt/vm ] || [ -d /var/lib/xen/boot/kernel ]; then
                echo "dom0-vm"
            else
                echo "dom0"
            fi
            return 0
            ;;
    esac
    die "Unknown SCRIPT_MODE: ${SCRIPT_MODE:-}"
}

validate_script_mode() {
    case "$SCRIPT_MODE_RESOLVED" in
        domu) [ "$ROLE" = "domU" ] || die "domU script can only run inside a domU" ;;
        domu-kernel)
            [ "$ROLE" = "baremetal" ] || die "domU-kernel script can only run on bare metal"
            ;;
        dom0) [ "$ROLE" = "dom0" ] || die "dom0 script can only run inside a dom0" ;;
        dom0-vm)
            [ "$ROLE" = "dom0" ] || die "dom0-vm script can only run inside a dom0"
            [ -d /opt/vm ] || [ -d /var/lib/xen/boot/kernel ] \
                || die "dom0-vm script requires /opt/vm or /var/lib/xen/boot/kernel"
            ;;
    esac
}

run_domu_ddm_boot_if_needed() {
    [ "$ROLE" = "dom0" ] || return 0
    [ -d "/opt/vm" ] || return 0
    [ -f "/etc/xen/install/domu-ddm-boot.sh" ] || return 0

    ebegin "Running domu-ddm-boot.sh"
    sh /etc/xen/install/domu-ddm-boot.sh
    eend $?
}

# FAT32 fsck helper  umount, check, remount rw
# Returns 1 if partition cannot be mounted rw after fsck
_fat32_fsck() {
    _dev="$1" ; _mnt="$2"
    # Detach modloop if held from this partition
    detach_boot_loops "$_mnt"
    _lfsck=$(losetup -a 2>/dev/null | grep "$_mnt" | sed 's|:.*||' | head -n1)
    umount /.modloop 2>/dev/null || true
    if [ -n "$_lfsck" ]; then
        losetup -d "$_lfsck" 2>/dev/null || true
        _MODLOOP_DETACHED=1
    fi
    umount "$_mnt" 2>/dev/null || true
    ebegin "FAT32 check $_dev"
    fsck.fat -a "$_dev" >/dev/null 2>&1
    eend $?
    mkdir -p "$_mnt"
    force_block_rw "$_dev" >/dev/null 2>&1 || true
    mount -o rw,noatime,errors=continue "$_dev" "$_mnt" >/dev/null 2>&1 \
        || mount -o rw,noatime "$_dev" "$_mnt" >/dev/null 2>&1 \
        || return 1
    # Remove fsck recovery files  can be 270+ MB
    for _rec in "$_mnt"/FSCK*.REC "$_mnt"/fsck*.rec; do
        [ -f "$_rec" ] || continue
        info "  removing fsck recovery: $(basename "$_rec") ($(du -sh "$_rec" | cut -f1))"
        rm -f "$_rec" 2>/dev/null || true
    done
    sync
    return 0
}

resolve_block_device() {
    _src="$1"
    [ -n "$_src" ] || return 1

    _src=$(printf '%s' "$_src" | head -n1 | sed 's/\[[^]]*\]//g')

    case "$_src" in
        LABEL=*|UUID=*|PARTUUID=*|PARTLABEL=*)
            _resolved=$(blkid -l -t "$_src" -o device 2>/dev/null | head -n1)
            [ -n "$_resolved" ] && _src="$_resolved"
            ;;
    esac

    if [ -L "$_src" ]; then
        _resolved=$(readlink -f "$_src" 2>/dev/null)
        [ -n "$_resolved" ] && _src="$_resolved"
    fi

    [ -b "$_src" ] || return 1
    printf '%s\n' "$_src"
    return 0
}

is_exact_mountpoint() {
    _mnt="$1"
    [ -n "$_mnt" ] || return 1
    mountpoint -q "$_mnt" 2>/dev/null && return 0
    awk -v m="$_mnt" '$2 == m { found = 1 } END { exit found ? 0 : 1 }' /proc/mounts
}

block_parent_device() {
    _dev="$1"
    _dev=$(resolve_block_device "$_dev" 2>/dev/null || true)
    [ -n "$_dev" ] || return 1

    _parent=""
    if command -v lsblk >/dev/null 2>&1; then
        _parent=$(lsblk -no PKNAME "$_dev" 2>/dev/null | head -n1 | tr -d ' ')
    fi

    _name=$(basename "$_dev")
    if [ -z "$_parent" ] && [ -r "/sys/class/block/$_name/partition" ]; then
        _real=$(readlink -f "/sys/class/block/$_name" 2>/dev/null || true)
        [ -n "$_real" ] && _parent=$(basename "$(dirname "$_real")")
    fi

    [ -n "$_parent" ] || return 1
    [ -b "/dev/$_parent" ] || return 1
    printf '%s\n' "/dev/$_parent"
}

same_disk_mounted_partitions() {
    _dev="$1"
    _dev=$(resolve_block_device "$_dev" 2>/dev/null || true)
    [ -n "$_dev" ] || return 1

    _parent=$(block_parent_device "$_dev" 2>/dev/null || true)
    [ -n "$_parent" ] || return 1
    _parent_name=$(basename "$_parent")

    awk -v p="/dev/$_parent_name" -v self="$_dev" '
        $1 ~ "^" p "[0-9]+$" && $1 != self { print }
    ' /proc/mounts
}

can_live_format_boot_device() {
    _dev="$1"
    [ "$ROLE" = "domU" ] || return 0
    if same_disk_mounted_partitions "$_dev" 2>/dev/null | grep -q .; then
        return 1
    fi
    return 0
}

force_block_rw() {
    _dev="$1"
    _dev=$(resolve_block_device "$_dev" 2>/dev/null || true)
    [ -n "$_dev" ] || return 1

    _parent=$(block_parent_device "$_dev" 2>/dev/null || true)
    _candidates=""
    [ -n "$_parent" ] && _candidates="$_parent "
    _candidates="${_candidates}${_dev}"

    for _probe in $_candidates; do
        [ -b "$_probe" ] || continue
        if command -v blockdev >/dev/null 2>&1; then
            blockdev --setrw "$_probe" >/dev/null 2>&1 || true
        fi
        _name=$(basename "$_probe")
        if [ -w "/sys/class/block/$_name/ro" ]; then
            printf '0\n' > "/sys/class/block/$_name/ro" 2>/dev/null || true
        fi
    done

    if command -v blockdev >/dev/null 2>&1; then
        [ "$(blockdev --getro "$_dev" 2>/dev/null)" = "0" ] && return 0
    fi

    _name=$(basename "$_dev")
    [ "$(cat "/sys/class/block/$_name/ro" 2>/dev/null)" = "0" ] && return 0
    return 1
}

unmount_device_everywhere() {
    _dev="$1"
    [ -n "$_dev" ] || return 1

    _pass=0
    while [ "$_pass" -lt 3 ]; do
        for _target in /.modloop "$BOOT_MNT" /media/ALPINE-BOOT; do
            mountpoint -q "$_target" 2>/dev/null || continue
            _src=$(findmnt -n -o SOURCE "$_target" 2>/dev/null)
            _src_resolved=$(resolve_block_device "$_src" 2>/dev/null || true)
            [ -n "$_src_resolved" ] && _src="$_src_resolved"
            [ "$_src" = "$_dev" ] || continue
            umount "$_target" 2>/dev/null || umount -l "$_target" 2>/dev/null || true
        done

        findmnt -rn -S "$_dev" -o TARGET 2>/dev/null | while read _target; do
            [ -n "$_target" ] || continue
            umount "$_target" 2>/dev/null || umount -l "$_target" 2>/dev/null || true
        done

        ! findmnt -rn -S "$_dev" >/dev/null 2>&1 && return 0
        _pass=$(( _pass + 1 ))
        sleep 1
    done

    return 1
}

detach_boot_loops() {
    _mnt="$1"
    [ -n "$_mnt" ] || return 0

    _detach_pass=0
    while [ "$_detach_pass" -lt 3 ]; do
        [ -x /etc/init.d/modloop ] && /etc/init.d/modloop stop >/dev/null 2>&1 || true
        for _detach_target in /lib/modules /.modoverlayfs /.modloop; do
            mountpoint -q "$_detach_target" 2>/dev/null || continue
            umount "$_detach_target" 2>/dev/null || umount -l "$_detach_target" 2>/dev/null || true
        done

        modloop_loop_devices "$_mnt" | while read _detach_loop; do
            [ -n "$_detach_loop" ] || continue
            losetup -d "$_detach_loop" 2>/dev/null || true
        done

        modloop_holders_present "$_mnt" || return 0
        _detach_pass=$(( _detach_pass + 1 ))
        sleep 1
    done
    return 0
}

busy_device_details() {
    _dev="$1"
    [ -n "$_dev" ] || return 0

    _parent=$(block_parent_device "$_dev" 2>/dev/null || true)
    echo "blockdev:"
    for _probe in $_parent "$_dev"; do
        [ -n "$_probe" ] || continue
        [ -b "$_probe" ] || continue
        _name=$(basename "$_probe")
        _ro="unknown"
        if command -v blockdev >/dev/null 2>&1; then
            _ro=$(blockdev --getro "$_probe" 2>/dev/null || echo "unknown")
        elif [ -r "/sys/class/block/$_name/ro" ]; then
            _ro=$(cat "/sys/class/block/$_name/ro" 2>/dev/null || echo "unknown")
        fi
        echo "  $_probe ro=$_ro"
    done
    echo "findmnt:"
    findmnt -rn -S "$_dev" -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null || true
    echo "losetup:"
    losetup -a 2>/dev/null || true
    if command -v fuser >/dev/null 2>&1; then
        echo "fuser:"
        fuser "$_dev" 2>&1 || true
    fi
}

root_free_kb() {
    df -Pk / 2>/dev/null | awk 'NR==2{print $4}'
}

apk_cache_manifest() {
    LC_ALL=C awk -F: -v mode="${2:-all}" '
    function emit(    b,a,c,d,e,f,g,h) {
        if (p == "" || (mode == "payload" && size == "0")) return
        if (v == "" || substr(sum,1,2) != "Q1") { bad=1; return }
        b="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        h=substr(sum,3,6)
        if (length(h)!=6) { bad=1; return }
        for (g=1;g<=6;g++) if (!index(b,substr(h,g,1))) { bad=1; return }
        a=index(b,substr(h,1,1))-1; c=index(b,substr(h,2,1))-1
        d=index(b,substr(h,3,1))-1; e=index(b,substr(h,4,1))-1
        f=index(b,substr(h,5,1))-1; g=index(b,substr(h,6,1))-1
        printf "%s=%s %s %02x%02x%02x%02x\n",p,v,sum,a*4+int(c/16),(c%16)*16+int(d/4),(d%4)*64+e,f*4+int(g/16)
    }
    /^P:/{p=$2} /^V:/{v=$2} /^C:/{sum=$2} /^I:/{size=$2}
    /^$/{emit();p=v=sum=size=""}
    END{emit();if(bad)exit 1}' "$1"
}

# Preserve exact installed archives from the boot repository before replacing it.
# Only missing cache entries are added; existing archives are never overwritten.
seed_installed_apk_cache() (
    _root=${1:-/}
    _cache=$(readlink -f "${_root%/}/etc/apk/cache") || return 1
    [ -d "$_cache" ] || return 1
    _stage=$(mktemp -d "$_cache/.installed-apk.XXXXXX") || return 1
    trap 'rm -rf "$_stage"' EXIT
    trap 'exit 1' HUP INT TERM
    apk_cache_manifest "${_root%/}/lib/apk/db/installed" payload > "$_stage/expected" || return 1
    _arch=$(apk --print-arch) || return 1
    while read -r _pin _sum _hex; do
        _name=${_pin%=*}; _ver=${_pin#*=}
        _dest="$_cache/$_name-$_ver.$_hex.apk"
        [ ! -e "$_dest" ] || continue
        for _src in "$_cache/$_name-$_ver.apk" "${_root%/}"/media/*-BOOT/apks/"$_arch/$_name-$_ver.apk"; do
            [ -s "$_src" ] || continue
            cp "$_src" "$_stage/package.apk" || return 1
            apk --keys-dir "${_root%/}/etc/apk/keys" verify "$_stage/package.apk" >/dev/null 2>&1 || continue
            apk index --no-warnings -o "$_stage/index.tar.gz" "$_stage/package.apk" >/dev/null 2>&1 || continue
            tar -xOf "$_stage/index.tar.gz" APKINDEX > "$_stage/index" || return 1
            _actual=$(apk_cache_manifest "$_stage/index" payload) || return 1
            [ "$_actual" = "$_pin $_sum $_hex" ] || continue
            # Hard link publishes atomically without replacing a concurrent file.
            if ln "$_stage/package.apk" "$_dest"; then
                rm -f "$_stage/package.apk"
                echo "Preserved installed APK in persistent cache: $_pin"
            elif [ ! -e "$_dest" ]; then
                return 1
            fi
            break
        done
    done < "$_stage/expected"
)

# Read-only proof that installed packages can be restored from the DDM cache.
verify_installed_apk_cache() (
    _root=${1:-/}
    _db="${_root%/}/lib/apk/db/installed"
    _world="${_root%/}/etc/apk/world"
    _keys="${_root%/}/etc/apk/keys"
    _cache=$(readlink -f "${_root%/}/etc/apk/cache") || return 1
    [ -s "$_db" ] && [ -f "$_world" ] && [ -d "$_cache" ] || {
        echo "APK cache check: missing installed database, world or persistent cache" >&2
        return 1
    }
    if [ "$_root" = / ]; then
        _fs=$(stat -f -c %T "$_cache") || return 1
        case "$_fs" in tmpfs|ramfs) echo "APK cache is volatile: $_cache" >&2; return 1 ;; esac
    fi
    _check=$(mktemp -d /tmp/apk-coherence.XXXXXX) || return 1
    trap 'rm -rf "$_check"' EXIT
    trap 'exit 1' HUP INT TERM
    cp "$_db" "$_check/installed" || return 1
    cp "$_world" "$_check/world" || return 1
    apk_cache_manifest "$_check/installed" all > "$_check/all-expected" || return 1
    apk_cache_manifest "$_check/installed" payload > "$_check/unsorted" || return 1
    LC_ALL=C sort "$_check/unsorted" > "$_check/expected" || return 1
    [ -s "$_check/all-expected" ] || return 1
    set --
    _missing=0
    while read -r _pin _sum _hex; do
        _pkg=${_pin%=*}; _ver=${_pin#*=}
        _file="$_cache/$_pkg-$_ver.$_hex.apk"
        [ "$_root" = / ] || { [ -f "$_file" ] || _file="$_cache/$_pkg-$_ver.apk"; }
        if [ ! -s "$_file" ]; then
            echo "APK cache missing exact installed archive: $_pin ($_sum)" >&2
            _missing=1
        else
            set -- "$@" "$_file"
        fi
    done < "$_check/expected"
    [ "$_missing" = 0 ] || return 1
    apk --keys-dir "$_keys" verify "$@" >"$_check/verify.log" 2>&1 || {
        cat "$_check/verify.log" >&2; return 1;
    }
    apk index --no-warnings -o "$_check/index.tar.gz" "$@" >"$_check/index.log" 2>&1 || {
        cat "$_check/index.log" >&2; return 1;
    }
    tar -xOf "$_check/index.tar.gz" APKINDEX > "$_check/index" || return 1
    apk_cache_manifest "$_check/index" payload > "$_check/unsorted" || return 1
    LC_ALL=C sort "$_check/unsorted" > "$_check/actual" || return 1
    cmp -s "$_check/expected" "$_check/actual" || {
        echo "APK cache differs from installed package identities" >&2
        diff -u "$_check/expected" "$_check/actual" >&2 || true
        return 1
    }
    # Empty database: the live installation must not satisfy missing dependencies.
    mkdir -p "$_check/root/etc/apk" "$_check/root/lib/apk/db" || return 1
    : > "$_check/root/lib/apk/db/installed"
    cp "$_check/world" "$_check/root/etc/apk/world" || return 1
    # Metadata-only packages need their cached repository records, not an archive.
    _repos="${_root%/}/etc/apk/repositories"
    [ -f "$_repos" ] || _repos=/dev/null
    while read -r _pin _sum _hex; do set -- "$@" "$_pin"; done < "$_check/all-expected"
    apk --root "$_check/root" --keys-dir "$_keys" --repositories-file "$_repos" \
        --no-network --cache-dir "$_cache" add --initdb --simulate "$@" >"$_check/solve.log" 2>&1 || {
        cat "$_check/solve.log" >&2; return 1;
    }
    if grep -q '^ERROR:' "$_check/solve.log"; then
        cat "$_check/solve.log" >&2
        return 1
    fi
    cmp -s "$_db" "$_check/installed" && cmp -s "$_world" "$_check/world" || {
        echo "Installed APK state changed during cache verification; retry required" >&2
        return 1
    }
    echo "APK cache verified: $(wc -l < "$_check/all-expected") installed packages, offline dependencies OK"
)

ensure_installed_apk_cache() (
    verify_installed_apk_cache && return 0
    _cache=$(readlink -f /etc/apk/cache) || return 1
    _cache_fs=$(stat -f -c %T "$_cache") || return 1
    case "$_cache_fs" in
        tmpfs|ramfs) echo "Refusing to repair a volatile APK cache" >&2; return 1 ;;
    esac
    _cache_mount=$(findmnt -n -o TARGET -T "$_cache") || return 1
    _cache_opts=$(findmnt -n -o OPTIONS -T "$_cache") || return 1
    _restore_ro=0
    _index_backup=
    _finish_cache_repair() {
        _rc=$?
        if [ -n "$_index_backup" ]; then
            _rollback_ok=1
            if [ "$_rc" -ne 0 ]; then
                for _saved in "$_index_backup/"*; do
                    [ ! -f "$_saved" ] || cp -p "$_saved" "$_cache/" || _rollback_ok=0
                done
            fi
            if [ "$_rollback_ok" = 1 ]; then
                rm -rf "$_index_backup" || _rc=1
            else
                echo "APK index rollback failed; backup retained: $_index_backup" >&2
                _rc=1
            fi
        fi
        if [ "$_restore_ro" = 1 ]; then
            mount -o remount,ro "$_cache_mount" || _rc=1
        fi
        exit "$_rc"
    }
    trap _finish_cache_repair EXIT
    trap 'exit 1' HUP INT TERM
    case ",$_cache_opts," in
        *,ro,*) mount -o remount,rw "$_cache_mount" || return 1; _restore_ro=1 ;;
    esac
    seed_installed_apk_cache || return 1
    verify_installed_apk_cache && return 0
    # Download only: never clean/purge a DDM cache to repair it.
    echo "Downloading missing installed APKs without deleting the cache" >&2
    _pins=$(awk -F: '/^P:/{p=$2} /^V:/{print p "=" $2}' /lib/apk/db/installed) || return 1
    [ -n "$_pins" ] || return 1
    set -f
    set -- $_pins
    set +f
    _index_backup=$(mktemp -d "$_cache/.apk-index-backup.XXXXXX") || return 1
    for _index in "$_cache"/APKINDEX.* "$_cache"/installed; do
        [ ! -f "$_index" ] || cp -p "$_index" "$_index_backup/" || return 1
    done
    apk update || return 1
    apk cache download --add-dependencies "$@" || return 1
    verify_installed_apk_cache
)

assert_apk_cache_separate() (
    _cache=$(readlink -f /etc/apk/cache) || return 1
    _repo=$(readlink -f "$1") || return 1
    case "$_cache/" in "$_repo/"*) echo "Refusing to replace persistent APK cache: $_repo" >&2; return 1 ;; esac
    case "$_repo/" in "$_cache/"*) echo "Refusing to replace repository inside APK cache: $_repo" >&2; return 1 ;; esac
)

preflight_apk_upgrade() {

    if [ "$ROLE" = "dom0" ]; then
        _root_free=$(root_free_kb)
        [ -n "$_root_free" ] || _root_free=0
        if [ "$_root_free" -lt "$DOM0_APK_MIN_FREE_KB" ]; then
            warn "Skipping APK upgrade on dom0: only ${_root_free}k free on / (need at least ${DOM0_APK_MIN_FREE_KB}k)"
            return 1
        fi
    fi
    return 0
}

detect_boot_mnt() {
    _found=$(find /media -maxdepth 1 -type d -name '*-BOOT' 2>/dev/null | head -n1)
    [ -n "$_found" ] || die "No *-BOOT partition under /media"
    _mounted=0
    is_exact_mountpoint "$_found" && _mounted=1
    if [ "$_mounted" = "0" ]; then
        _label=$(basename "$_found")
        mkdir -p "$_found"
        _dev=$(blkid -L "$_label" 2>/dev/null || true)
        [ -z "$_dev" ] && _dev=$(blkid -t "LABEL=$_label" -o device 2>/dev/null | head -n1)
        _dev_resolved=$(resolve_block_device "$_dev" 2>/dev/null || true)
        [ -n "$_dev_resolved" ] && _dev="$_dev_resolved"
        [ -n "$_dev" ] || die "$_found not mounted and no device found for label $_label"
        _fstype_probe=$(blkid -o value -s TYPE "$_dev" 2>/dev/null | head -n1)
        _existing_target=$(findmnt -rn -S "$_dev" -o TARGET 2>/dev/null | head -n1)
        if [ -n "$_existing_target" ] && is_exact_mountpoint "$_existing_target"; then
            info "Using existing mount for $_dev at $_existing_target"
            _found="$_existing_target"
            _mounted=1
        fi
        force_block_rw "$_dev" >/dev/null 2>&1 || true
    fi

    if [ "$_mounted" = "0" ]; then
        ebegin "Mount $_label"
        if mount -o rw,noatime "$_dev" "$_found" >/dev/null 2>&1 \
            || mount -o rw,noatime "LABEL=$_label" "$_found" >/dev/null 2>&1 \
            || mount -o ro,noatime "$_dev" "$_found" >/dev/null 2>&1 \
            || mount -o ro,noatime "LABEL=$_label" "$_found" >/dev/null 2>&1 \
            || { [ -n "$_fstype_probe" ] && mount -t "$_fstype_probe" -o rw,noatime "$_dev" "$_found" >/dev/null 2>&1; }; then
            eend 0
        elif is_exact_mountpoint "$_found"; then
            eend 0
        else
            _mounted=0
            if [ "$_fstype_probe" = "vfat" ] && command -v fsck.fat >/dev/null 2>&1; then
                _fat32_fsck "$_dev" "$_found" >/dev/null 2>&1 && is_exact_mountpoint "$_found" && _mounted=1
            fi
            if [ "$_mounted" = "0" ]; then
                unmount_device_everywhere "$_dev" >/dev/null 2>&1 || true
                mount -o rw,noatime "$_dev" "$_found" >/dev/null 2>&1 \
                    || mount -o rw,noatime "LABEL=$_label" "$_found" >/dev/null 2>&1 \
                    || mount -o ro,noatime "$_dev" "$_found" >/dev/null 2>&1 \
                    || mount -o ro,noatime "LABEL=$_label" "$_found" >/dev/null 2>&1 \
                    || { [ -n "$_fstype_probe" ] && mount -t "$_fstype_probe" -o rw,noatime "$_dev" "$_found" >/dev/null 2>&1; } \
                    || { [ -n "$_fstype_probe" ] && mount -t "$_fstype_probe" -o ro,noatime "$_dev" "$_found" >/dev/null 2>&1; } \
                    || true
                is_exact_mountpoint "$_found" && _mounted=1
            fi
            if [ "$_mounted" = "1" ]; then
                eend 0
            else
                eend 1
                busy_device_details "$_dev" >>"$LOG_FILE" 2>&1 || true
                die "$_found not mounted from $_dev"
            fi
        fi
    fi

    force_block_rw "$_dev" >/dev/null 2>&1 || true
    mount -o remount,rw "$_found" >/dev/null 2>&1 || true

    _dev=$(findmnt -n -o SOURCE "$_found" 2>/dev/null)
    _dev_resolved=$(resolve_block_device "$_dev" 2>/dev/null || true)
    [ -n "$_dev_resolved" ] && _dev="$_dev_resolved"
    _fstype=$(findmnt -n -o FSTYPE "$_found" 2>/dev/null)

    if [ "$_fstype" = "vfat" ] && [ "$ROLE" = "domU" ] \
        && [ -n "$_dev" ] && command -v fsck.fat >/dev/null 2>&1; then
        if ! can_live_format_boot_device "$_dev"; then
            info "FAT32 fsck skipped  live domU has sibling partitions mounted"
            echo "$_found"
            return 0
        fi
        _modloop_held=0
        mountpoint -q /.modloop 2>/dev/null \
            && losetup -a 2>/dev/null | grep -q "$_found" \
            && _modloop_held=1
        if [ "$_modloop_held" = "0" ]; then
            _fat32_fsck "$_dev" "$_found" \
                || die "Cannot remount $_found rw after fsck"
        else
            info "FAT32 fsck skipped  /.modloop held from $_found"
        fi
    fi

    echo "$_found"
}

ensure_rw() {
    _mnt="$1"
    mount -o remount,rw "$_mnt" >/dev/null 2>&1 && return 0
    detach_modloop_for_mount "$_mnt"
    mount -o remount,rw "$_mnt" >/dev/null 2>&1 && return 0

    _dev=$(findmnt -n -o SOURCE "$_mnt" 2>/dev/null)
    _dev_resolved=$(resolve_block_device "$_dev" 2>/dev/null || true)
    [ -n "$_dev_resolved" ] && _dev="$_dev_resolved"
    _fstype=$(findmnt -n -o FSTYPE "$_mnt" 2>/dev/null)
    _label=$(basename "$_mnt")
    force_block_rw "$_dev" >/dev/null 2>&1 || true

    mount_boot_rw "$_mnt" "$_dev" "$_label" && return 0

    if [ "$ROLE" = "domU" ] && [ "$_fstype" = "vfat" ] \
        && [ -n "$_dev" ] && command -v fsck.fat >/dev/null 2>&1; then
        _fat32_fsck "$_dev" "$_mnt" && return 0
        mount_boot_rw "$_mnt" "$_dev" "$_label" && return 0
    fi

    die "Cannot remount $_mnt read-write"
}

###############################################################################
# MODLOOP REATTACH
###############################################################################

_MODLOOP_DETACHED=0
detach_modloop_for_mount() {
    _mnt="$1"
    _loop=$(modloop_loop_devices "$_mnt" | head -n1)
    [ -n "$_loop" ] || return 0
    info "  detaching loop $_loop for $_mnt"
    detach_boot_loops "$_mnt" >/dev/null 2>&1 || true
    sync
    _MODLOOP_DETACHED=1
}

modloop_backing_file() {
    _loopdev="$1"
    [ -n "$_loopdev" ] || return 1
    losetup "$_loopdev" 2>/dev/null \
        | sed -n 's|.*(\(.*\)).*|\1|p' | head -n1 \
        | sed 's/ (deleted)$//'
}

modloop_loop_devices() {
    _mnt="$1"
    losetup -a 2>/dev/null | while IFS= read -r _line; do
        _loop=$(printf '%s\n' "$_line" | sed 's|:.*||')
        _backing=$(printf '%s\n' "$_line" | sed -n 's|^[^:]*:.*(\(.*\)).*$|\1|p' | sed 's/ (deleted)$//')
        [ -n "$_loop" ] || continue
        case "$_line" in
            *modloop*)
                printf '%s\n' "$_loop"
                continue
                ;;
        esac
        [ -n "$_backing" ] || continue
        _base=$(basename "$_backing")
        case "$_backing" in
            "$_mnt"/boot/modloop-*|"$BOOT_MNT"/boot/modloop-*|/boot/modloop-*|*/boot/modloop-*)
                printf '%s\n' "$_loop"
                continue
                ;;
        esac
        case "$_base" in
            modloop-$FLAVORS|modloop-*-$FLAVORS)
                printf '%s\n' "$_loop"
                ;;
        esac
    done | sort -u
}

modloop_holders_present() {
    _mnt="$1"
    modloop_loop_devices "$_mnt" | grep -q .
}

openrc_service_running() {
    _svc="$1"
    [ -x "/etc/init.d/$_svc" ] || return 1
    rc-service "$_svc" status >/dev/null 2>&1
}

restart_docker_services() {
    [ "$DOCKER_STOPPED_BY_UPDATE_BOOT" = "1" ] || return 0
    command -v rc-service >/dev/null 2>&1 || return 0

    if [ "$CONTAINERD_WAS_RUNNING" = "1" ] && [ -x /etc/init.d/containerd ]; then
        ebegin "containerd start"
        rc-service containerd start 9>&- >/dev/null 2>&1 || true
        eend 0
    fi
    if [ "$DOCKER_WAS_RUNNING" = "1" ] && [ -x /etc/init.d/docker ]; then
        ebegin "Docker start"
        rc-service docker start 9>&- >/dev/null 2>&1 || true
        eend 0
    fi
    DOCKER_STOPPED_BY_UPDATE_BOOT=0
}

stop_docker_modloop_users() {
    _mnt="$1"
    warn "Stopping Docker/containerd to release modloop"

    _docker_release_pass=0
    while :; do
        if command -v rc-service >/dev/null 2>&1; then
            if [ -x /etc/init.d/docker ] || command -v docker >/dev/null 2>&1; then
                openrc_service_running docker && DOCKER_WAS_RUNNING=1
                ebegin "Docker stop"
                rc-service docker stop >/dev/null 2>&1 || true
                eend 0
                DOCKER_STOPPED_BY_UPDATE_BOOT=1
            fi
            if [ -x /etc/init.d/containerd ]; then
                openrc_service_running containerd && CONTAINERD_WAS_RUNNING=1
                ebegin "containerd stop"
                rc-service containerd stop >/dev/null 2>&1 || true
                eend 0
                DOCKER_STOPPED_BY_UPDATE_BOOT=1
            fi
        fi

        if mount | awk '$3 ~ "^/var/lib/docker/rootfs/overlayfs/" {found=1} END{exit found ? 0 : 1}'; then
            ebegin "Unmount Docker overlays"
            mount | awk '$3 ~ "^/var/lib/docker/rootfs/overlayfs/" {print $3}' | sort -r | while read _docker_mnt; do
                [ -n "$_docker_mnt" ] || continue
                umount "$_docker_mnt" 2>/dev/null || umount -l "$_docker_mnt" 2>/dev/null || true
            done
            eend 0
        fi

        [ -x /etc/init.d/modloop ] && /etc/init.d/modloop stop >/dev/null 2>&1 || true
        umount /lib/modules 2>/dev/null || umount -l /lib/modules 2>/dev/null || true
        umount /.modloop 2>/dev/null || umount -l /.modloop 2>/dev/null || true

        losetup -d /dev/loop/0 2>/dev/null || true
        sync

        if ! losetup -a 2>/dev/null | grep -q modloop; then
            info "modloop loop released"
            return 0
        fi

        _docker_release_pass=$(( _docker_release_pass + 1 ))
        warn "modloop loop still active after Docker stop; retry ${_docker_release_pass}"
        sleep 2
    done
}

modloop_mounted_from() {
    _expected="$1"
    mountpoint -q /.modloop 2>/dev/null || return 1
    _src=$(findmnt -n -o SOURCE /.modloop 2>/dev/null | head -n1)
    [ -n "$_src" ] || return 1
    [ "$_src" = "$_expected" ] && return 0
    case "$_src" in
        /dev/loop*|/dev/block/loop*)
            _backing=$(modloop_backing_file "$_src")
            [ "$_backing" = "$_expected" ] && return 0
            [ "$(basename "$_backing")" = "$(basename "$_expected")" ] && return 0
            ;;
    esac
    return 1
}

mount_boot_rw() {
    _mnt="$1"
    _dev="$2"
    _label="$3"
    [ -n "$_label" ] || _label="$(basename "$_mnt")"
    force_block_rw "$_dev" >/dev/null 2>&1 || true
    mount -o remount,rw "$_mnt" >/dev/null 2>&1 && return 0
    umount "$_mnt" >/dev/null 2>&1 || true
    mount -o rw,noatime "LABEL=$_label" "$_mnt" >/dev/null 2>&1 && return 0
    [ -n "$_dev" ] && mount -o rw,noatime "$_dev" "$_mnt" >/dev/null 2>&1 && return 0
    detach_modloop_for_mount "$_mnt"
    force_block_rw "$_dev" >/dev/null 2>&1 || true
    mount -o remount,rw "$_mnt" >/dev/null 2>&1 && return 0
    umount "$_mnt" >/dev/null 2>&1 || true
    mount -o rw,noatime "LABEL=$_label" "$_mnt" >/dev/null 2>&1 && return 0
    [ -n "$_dev" ] && mount -o rw,noatime "$_dev" "$_mnt" >/dev/null 2>&1 && return 0
    return 1
}

reattach_modloop() {
    _mnt="$1"
    _f="$_mnt/boot/modloop-$FLAVORS"
    [ -f "$_f" ] || { warn "Cannot reattach /.modloop  file not found"; return 1; }
    if modloop_mounted_from "$_f"; then
        _MODLOOP_DETACHED=0
        return 0
    fi

    mkdir -p /.modloop
    if mountpoint -q /.modloop 2>/dev/null; then
        umount /.modloop 2>/dev/null || umount -l /.modloop 2>/dev/null || true
    fi

    _loop=$(losetup -j "$_f" 2>/dev/null | sed 's|:.*||' | head -n1)
    if [ -z "$_loop" ] && [ -b /dev/loop0 ]; then
        _loop0_backing=$(modloop_backing_file /dev/loop0)
        case "$_loop0_backing" in
            ""|"$_f")
                _loop="/dev/loop0"
                ;;
            "$_mnt"/boot/modloop-*|"$_mnt"/modloop-*|"$BOOT_MNT"/boot/modloop-*)
                losetup -d /dev/loop0 2>/dev/null || true
                _loop="/dev/loop0"
                ;;
        esac
    fi
    [ -n "$_loop" ] || _loop=$(losetup -f 2>/dev/null || true)
    [ -n "$_loop" ] || _loop="/dev/loop0"

    _loop_backing=$(modloop_backing_file "$_loop")
    if [ -z "$_loop_backing" ]; then
        losetup "$_loop" "$_f" 2>/dev/null || true
    elif [ "$_loop_backing" != "$_f" ]; then
        _free_loop=$(losetup -f 2>/dev/null || true)
        [ -n "$_free_loop" ] || _free_loop="$_loop"
        _loop="$_free_loop"
        losetup "$_loop" "$_f" 2>/dev/null || true
    fi

    ebegin "Reattach /.modloop"
    mount -t squashfs -o ro "$_loop" /.modloop 2>/dev/null \
        || mount -o loop,ro "$_f" /.modloop 2>/dev/null
    _rc=$?
    if [ "$_rc" -eq 0 ] && modloop_mounted_from "$_f"; then
        eend 0
        _MODLOOP_DETACHED=0
        return 0
    fi
    eend 1
    warn "Cannot confirm /.modloop reattached from $_f"
    return 1
}

refresh_modloop_runtime() {
    _mnt="$1"
    _f="$_mnt/boot/modloop-$FLAVORS"
    modloop_mounted_from "$_f" || return 0

    _running_kver=$(uname -r 2>/dev/null || true)
    [ -n "$_running_kver" ] || return 0

    if [ ! -d "/.modloop/modules/$_running_kver" ]; then
        warn "Mounted modloop does not contain running kernel $_running_kver; skip runtime modloop remount until reboot"
        return 0
    fi

    [ -x /etc/init.d/modloop ] || return 0

    ebegin "Refresh modloop runtime"
    /etc/init.d/modloop restart >/dev/null 2>&1
    _rc=$?
    if [ "$_rc" -ne 0 ]; then
        /etc/init.d/modloop stop >/dev/null 2>&1 || true
        /etc/init.d/modloop start >/dev/null 2>&1
        _rc=$?
    fi
    if [ "$_rc" -eq 0 ] && modloop_mounted_from "$_f"; then
        eend 0
        return 0
    fi
    eend 1
    warn "modloop runtime refresh failed; reboot will still pick new boot assets"
    return 1
}

restore_modloop_backup() {
    _backup="$1"
    _dst="$2"
    _label="$3"
    [ -s "$_backup" ] || return 1
    [ -n "$_label" ] || _label="$(basename "$_dst")"
    ebegin "$_label"
    mkdir -p "$(dirname "$_dst")"
    cp -f "$_backup" "$_dst" || { eend 1; return 1; }
    sha256_match "$_backup" "$_dst" || { eend 1; return 1; }
    eend 0
    return 0
}

backup_modloop_file() {
    _src="$1"
    _dst="$2"
    _label="$3"
    [ -f "$_src" ] || return 1
    [ -n "$_label" ] || _label="Backup $(basename "$_src")"
    rm -f "$_dst"
    ebegin "$_label"
    mkdir -p "$(dirname "$_dst")"
    sync
    cp -f "$_src" "$_dst" 2>/dev/null \
        || dd if="$_src" of="$_dst" bs=4M iflag=fullblock conv=fsync 2>/dev/null \
        || cat "$_src" > "$_dst" 2>/dev/null
    _rc=$?
    if [ "$_rc" -ne 0 ]; then
        rm -f "$_dst"
        eend 1
        warn "Backup failed: $_src"
        return 1
    fi
    sha256_match "$_src" "$_dst" || {
        rm -f "$_dst"
        eend 1
        warn "Backup verification failed: $_src"
        return 1
    }
    eend 0
    return 0
}

sync_base_vm_cache() {
    _src_dir="/opt/vm/base/apks/$ARCH"
    [ -d "$_src_dir" ] || return 0

    for _cache_dir in /opt/vm/base/cache /opt/vm/base/apkovl/cache; do
        mkdir -p "$_cache_dir"
        ebegin "Sync $(basename "$_cache_dir")"
        rm -f "$_cache_dir"/*.apk "$_cache_dir"/APKINDEX.tar.gz 2>/dev/null || true
        for _f in "$_src_dir"/*.apk "$_src_dir"/APKINDEX.tar.gz; do
            [ -f "$_f" ] || continue
            cp -f "$_f" "$_cache_dir/" || { eend 1; die "Copy failed: $_cache_dir/$(basename "$_f")"; }
        done
        eend 0
    done
}

purge_base_vm_shell_history() {
    _src_dir="/opt/vm/base/apkovl/apkovl"
    [ -d "$_src_dir" ] || return 0

    find "$_src_dir" -type f \( \
        -name ".ash_history" -o \
        -name ".bash_history" -o \
        -name ".sh_history" -o \
        -name "*_history" \
    \) -exec sh -c ': > "$1"' sh {} \; 2>/dev/null || true
}

repack_base_apkovl() {
    _src_dir="/opt/vm/base/apkovl/apkovl"
    _dst="/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz"
    [ -d "$_src_dir" ] || return 0

    purge_base_vm_shell_history
    ebegin "Repack ALPINE.apkovl.tar.gz"
    tar -czf "${_dst}.tmp" -C "$_src_dir" . \
        || { rm -f "${_dst}.tmp"; eend 1; die "Cannot repack ALPINE.apkovl.tar.gz"; }
    mv "${_dst}.tmp" "$_dst" || { rm -f "${_dst}.tmp"; eend 1; die "Cannot install ALPINE.apkovl.tar.gz"; }
    eend 0
}

clean_base_vm_disk_image() {
    _img="/opt/vm/base/images/Domain-vm.img"
    [ -f "$_img" ] || return 0
    command -v losetup >/dev/null 2>&1 || return 0
    command -v kpartx >/dev/null 2>&1 || return 0

    _root_mnt="/var/tmp/trinity-domain-root.$$"
    _data_mnt="/var/tmp/trinity-domain-data.$$"
    mkdir -p "$_root_mnt" "$_data_mnt"

    ebegin "Cleaning Domain-vm.img stale cache/apkovl/history"
    _loop=$(losetup -f --show "$_img" 2>/dev/null) || {
        rm -rf "$_root_mnt" "$_data_mnt"
        eend 1
        warn "Cannot attach $_img for cleanup"
        return 0
    }

    if ! kpartx -a "$_loop" 2>/dev/null; then
        losetup -d "$_loop" 2>/dev/null || true
        rm -rf "$_root_mnt" "$_data_mnt"
        eend 1
        warn "Cannot map $_img partitions for cleanup"
        return 0
    fi
    sleep 1

    _map="/dev/mapper/$(basename "$_loop")"
    if mount "${_map}p1" "$_root_mnt" 2>/dev/null; then
        rm -rf "$_root_mnt/cache"/* "$_root_mnt/cache"/.[!.]* "$_root_mnt/cache"/..?* 2>/dev/null || true
        rm -f "$_root_mnt"/*.apkovl.tar.gz "$_root_mnt"/vm-*.tar.gz 2>/dev/null || true
        find "$_root_mnt" -type f \( \
            -name ".ash_history" -o \
            -name ".bash_history" -o \
            -name ".sh_history" -o \
            -name "*_history" \
        \) -exec sh -c ': > "$1"' sh {} \; 2>/dev/null || true
        umount "$_root_mnt" 2>/dev/null || true
    else
        warn "Cannot mount ${_map}p1 for cleanup"
    fi

    if mount "${_map}p2" "$_data_mnt" 2>/dev/null; then
        find "$_data_mnt" -type f \( \
            -name ".ash_history" -o \
            -name ".bash_history" -o \
            -name ".sh_history" -o \
            -name "*_history" \
        \) -exec sh -c ': > "$1"' sh {} \; 2>/dev/null || true
        umount "$_data_mnt" 2>/dev/null || true
    else
        warn "Cannot mount ${_map}p2 for cleanup"
    fi

    sync
    kpartx -d "$_loop" 2>/dev/null || true
    losetup -d "$_loop" 2>/dev/null || true
    rm -rf "$_root_mnt" "$_data_mnt"
    eend 0
}

ddm_image_current() {
    _img="$1"
    [ -f "$_img" ] || return 1
    [ -f "/opt/vm/base/boot/modloop-$FLAVORS" ] || return 1
    [ -f "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" ] || return 1
    [ -d "/opt/vm/base/apks/$ARCH" ] || return 1
    command -v losetup >/dev/null 2>&1 || return 1
    command -v kpartx >/dev/null 2>&1 || return 1

    _mnt="/var/tmp/trinity-ddm-check.$$"
    mkdir -p "$_mnt" || return 1
    _loop=$(losetup -r -f --show "$_img" 2>/dev/null) || {
        rm -rf "$_mnt"
        return 1
    }
    if ! kpartx -a "$_loop" 2>/dev/null; then
        losetup -d "$_loop" 2>/dev/null || true
        rm -rf "$_mnt"
        return 1
    fi
    sleep 1

    _map="/dev/mapper/$(basename "$_loop")p1"
    _ok=1
    if mount -o ro "$_map" "$_mnt" 2>/dev/null; then
        sha256_match "/opt/vm/base/boot/modloop-$FLAVORS" "$_mnt/boot/modloop-$FLAVORS" || _ok=0
        sha256_match "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" "$_mnt/ALPINE.apkovl.tar.gz" || _ok=0

        _base_apk_manifest=$(managed_apk_manifest "/opt/vm/base/apks/$ARCH" 2>/dev/null || true)
        _img_apk_manifest=$(managed_apk_manifest "$_mnt/apks/$ARCH" 2>/dev/null || true)
        [ -n "$_base_apk_manifest" ] && [ "$_base_apk_manifest" = "$_img_apk_manifest" ] || _ok=0

        [ -f "$_mnt/.alpine-release" ] || _ok=0
        [ -f "$_mnt/apks/.alpine-release" ] || _ok=0
        [ -f "$_mnt/apks/.boot_repository" ] || _ok=0
        umount "$_mnt" 2>/dev/null || true
    else
        _ok=0
    fi

    kpartx -d "$_loop" 2>/dev/null || true
    losetup -d "$_loop" 2>/dev/null || true
    rm -rf "$_mnt"
    [ "$_ok" = "1" ]
}

ddm_published_image_current() {
    _img="$1"
    [ -f "$_img" ] || return 1
    [ -f "/opt/vm/base/boot/modloop-$FLAVORS" ] || return 1
    [ -d "/opt/vm/base/apks/$ARCH" ] || return 1
    command -v losetup >/dev/null 2>&1 || return 1
    command -v kpartx >/dev/null 2>&1 || return 1

    _mnt="/var/tmp/trinity-ddm-published-check.$$"
    mkdir -p "$_mnt" || return 1
    _loop=$(losetup -r -f --show "$_img" 2>/dev/null) || {
        rm -rf "$_mnt"
        return 1
    }
    if ! kpartx -a "$_loop" 2>/dev/null; then
        losetup -d "$_loop" 2>/dev/null || true
        rm -rf "$_mnt"
        return 1
    fi
    sleep 1

    _map="/dev/mapper/$(basename "$_loop")p1"
    _ok=1
    if mount -o ro "$_map" "$_mnt" 2>/dev/null; then
        sha256_match "/opt/vm/base/boot/modloop-$FLAVORS" "$_mnt/boot/modloop-$FLAVORS" || _ok=0

        _base_apk_manifest=$(managed_apk_manifest "/opt/vm/base/apks/$ARCH" 2>/dev/null || true)
        _img_apk_manifest=$(managed_apk_manifest "$_mnt/apks/$ARCH" 2>/dev/null || true)
        [ -n "$_base_apk_manifest" ] && [ "$_base_apk_manifest" = "$_img_apk_manifest" ] || _ok=0

        [ -f "$_mnt/.alpine-release" ] || _ok=0
        [ -f "$_mnt/apks/.alpine-release" ] || _ok=0
        [ -f "$_mnt/apks/.boot_repository" ] || _ok=0
        [ ! -f "$_mnt/ALPINE.apkovl.tar.gz" ] || _ok=0
        umount "$_mnt" 2>/dev/null || true
    else
        _ok=0
    fi

    kpartx -d "$_loop" 2>/dev/null || true
    losetup -d "$_loop" 2>/dev/null || true
    rm -rf "$_mnt"
    [ "$_ok" = "1" ]
}

rebuild_domu_boot_partition() {
    _dev="$1"
    _mnt="$2"
    _modloop_src="$3"
    _kernel_stage="$DOWNLOAD_TMP/kernel-domU"
    _base_boot="/opt/vm/base/boot"
    _base_apks="/opt/vm/base/apks"
    _base_apks_arch="$_base_apks/$ARCH"
    _rebuild_stage="$DOWNLOAD_TMP/rebuild-domu-boot-$$"
    _apk_stage="$_rebuild_stage/apks/$ARCH"
    _meta_stage="$_rebuild_stage/meta"

    command -v mkfs.vfat >/dev/null 2>&1 || die "mkfs.vfat required for ALPINE-BOOT rebuild"
    _dev=$(resolve_block_device "$_dev") || die "Invalid ALPINE-BOOT device: $_dev"
    [ -f "$_modloop_src" ] || die "Missing modloop source: $_modloop_src"
    [ -d "$_kernel_stage" ] || die "Missing domU kernel cache: $_kernel_stage"

    rm -rf "$_rebuild_stage"
    mkdir -p "$_apk_stage" "$_meta_stage"

    if [ -d "$_base_apks_arch" ]; then
        for _f in "$_base_apks_arch"/*.apk "$_base_apks_arch/APKINDEX.tar.gz"; do
            [ -f "$_f" ] || continue
            cp -f "$_f" "$_apk_stage/" || die "Cannot stage domU base APK: $(basename "$_f")"
        done
        [ -f "$_base_apks/.boot_repository" ] && \
            cp -f "$_base_apks/.boot_repository" "$_meta_stage/.boot_repository"
        [ -f "$_base_apks/.alpine-release" ] && \
            cp -f "$_base_apks/.alpine-release" "$_meta_stage/.alpine-release"
    elif mountpoint -q "$_mnt"; then
        [ -d "$_mnt/apks/$ARCH" ] || die "Missing APK tree on $_mnt for rebuild"
        for _f in "$_mnt/apks/$ARCH"/*.apk "$_mnt/apks/$ARCH/APKINDEX.tar.gz"; do
            [ -f "$_f" ] || continue
            cp -f "$_f" "$_apk_stage/" || die "Cannot stage ALPINE-BOOT APK: $(basename "$_f")"
        done
        [ -f "$_mnt/apks/.boot_repository" ] && \
            cp -f "$_mnt/apks/.boot_repository" "$_meta_stage/.boot_repository"
        [ -f "$_mnt/.alpine-release" ] && \
            cp -f "$_mnt/.alpine-release" "$_meta_stage/.alpine-release"
    else
        die "Missing domU APK source for ALPINE-BOOT rebuild"
    fi

    [ -f "$_apk_stage/APKINDEX.tar.gz" ] || die "Missing staged APKINDEX for ALPINE-BOOT rebuild"

    umount /.modloop 2>/dev/null || true
    if ! unmount_device_everywhere "$_dev"; then
        _still_mounted=$(findmnt -rn -S "$_dev" -o TARGET 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
        [ -n "$_still_mounted" ] || _still_mounted="unknown target"
        die "Cannot fully unmount ALPINE-BOOT device: $_dev (still mounted on: $_still_mounted)"
    fi
    detach_boot_loops "$_mnt" >/dev/null 2>&1 || true
    if modloop_holders_present "$_mnt"; then
        busy_device_details "$_dev" >>"$LOG_FILE" 2>&1 || true
        die "Cannot reformat ALPINE-BOOT while a modloop loop holder is still active"
    fi

    ebegin "Reformat ALPINE-BOOT"
    _mkfs_log="$DOWNLOAD_TMP/mkfs-vfat.log"
    if ! mkfs.vfat -F32 -n ALPINE-BOOT "$_dev" >"$_mkfs_log" 2>&1; then
        {
            echo
            echo "--- busy-device-details ---"
            busy_device_details "$_dev"
        } >>"$_mkfs_log" 2>&1
        eend 1
        _mkfs_err=$(head -n1 "$_mkfs_log" 2>/dev/null | sed 's/^ *//; s/ *$//')
        [ -n "$_mkfs_err" ] || _mkfs_err="unknown mkfs.vfat error"
        die "ALPINE-BOOT format failed: $_mkfs_err (full log: $_mkfs_log)"
    fi
    rm -f "$_mkfs_log"
    eend 0

    mkdir -p "$_mnt"
    mount -o rw,noatime "$_dev" "$_mnt" \
        || mount -o rw,noatime "LABEL=ALPINE-BOOT" "$_mnt" \
        || die "Cannot remount ALPINE-BOOT after reformat"

    mkdir -p "$_mnt/boot" "$_mnt/apks/$ARCH"

    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS"; do
        [ -f "$_kernel_stage/$_name" ] || continue
        deploy_file "$_kernel_stage/$_name" "$_mnt/boot/$_name"
    done
    find "$_kernel_stage" -maxdepth 1 \( -name "config-*-$FLAVORS" -o -name "System.map-*-$FLAVORS" \) \
        | while read _f; do
            [ -f "$_f" ] || continue
            deploy_file "$_f" "$_mnt/boot/$(basename "$_f")"
        done
    deploy_file "$_modloop_src" "$_mnt/boot/modloop-$FLAVORS"

    ebegin "Reinstall domU APKs to ALPINE-BOOT"
    rm -f "$_mnt/apks/$ARCH"/*.apk "$_mnt/apks/$ARCH/APKINDEX.tar.gz"
    for _f in "$_apk_stage"/*.apk "$_apk_stage/APKINDEX.tar.gz"; do
        [ -f "$_f" ] || continue
        cp -f "$_f" "$_mnt/apks/$ARCH/" || { eend 1; die "ALPINE-BOOT APK restore failed: $(basename "$_f")"; }
    done
    [ -f "$_meta_stage/.boot_repository" ] && cp -f "$_meta_stage/.boot_repository" "$_mnt/apks/.boot_repository"
    [ -f "$_meta_stage/.alpine-release" ] && cp -f "$_meta_stage/.alpine-release" "$_mnt/.alpine-release"
    [ -f "$_mnt/apks/.boot_repository" ] || touch "$_mnt/apks/.boot_repository"
    eend 0

    sync
    reattach_modloop "$_mnt"
    rm -rf "$_rebuild_stage"
}

###############################################################################
# DOWNLOAD  cache-aware, SHA256 verified
###############################################################################

gh_download_asset() {
    _tag="$1" ; _name="$2" ; _dest="$3"
    _sha=$(gh_asset_sha256 "$_tag" "$_name")
    if [ -s "$_dest" ] && [ -n "$_sha" ]; then
        sha256_check "$_dest" "$_sha" && { info "  cached: $_name"; return 0; }
        info "  stale  re-dl: $_name" ; rm -f "$_dest"
    elif [ -s "$_dest" ]; then
        info "  cached: $_name" ; return 0
    fi
    _url="https://github.com/${GH_REPO}/releases/download/${_tag}/${_name}"
    ebegin "Download $_name"
    wget -q -O "${_dest}.tmp" -T 120 "$_url" \
        || { rm -f "${_dest}.tmp" ; eend 1 ; die "Download failed: $_name"; }
    if [ -n "$_sha" ]; then
        sha256_check "${_dest}.tmp" "$_sha" \
            || { rm -f "${_dest}.tmp" ; eend 1 ; die "SHA256 mismatch: $_name"; }
    fi
    mv "${_dest}.tmp" "$_dest"
    eend 0
}

gh_download_asset_optional() {
    _tag="$1" ; _name="$2" ; _dest="$3"
    _sha=$(gh_asset_sha256 "$_tag" "$_name")
    if [ -s "$_dest" ] && [ -n "$_sha" ]; then
        sha256_check "$_dest" "$_sha" && { info "  cached: $_name" ; return 0; }
        rm -f "$_dest"
    elif [ -s "$_dest" ]; then
        info "  cached: $_name" ; return 0
    fi
    _url="https://github.com/${GH_REPO}/releases/download/${_tag}/${_name}"
    ebegin "Download $_name (optional)"
    wget -q -O "${_dest}.tmp" -T 120 "$_url" 2>/dev/null \
        || { rm -f "${_dest}.tmp" ; eend 1 ; return 1; }
    if [ -n "$_sha" ]; then
        sha256_check "${_dest}.tmp" "$_sha" \
            || { rm -f "${_dest}.tmp" ; eend 1 ; warn "SHA256 mismatch: $_name" ; return 1; }
    fi
    mv "${_dest}.tmp" "$_dest"
    eend 0
}

###############################################################################
# DEPLOY  skip if dest already matches source SHA256
###############################################################################

deploy_file() {
    _src="$1" ; _dst="$2"
    [ -f "$_src" ] || die "Source missing: $_src"
    if [ -f "$_dst" ] && sha256_match "$_src" "$_dst"; then return 0; fi
    ebegin "Deploy $(basename "$_dst")"
    mkdir -p "$(dirname "$_dst")"
    cp -f "$_src" "$_dst" || { eend 1 ; die "Copy failed: $_dst"; }
    sha256_match "$_src" "$_dst" || { eend 1 ; die "SHA256 mismatch after copy: $_dst"; }
    eend 0
}

try_deploy_file() {
    _src="$1" ; _dst="$2" ; _label="$3"
    [ -f "$_src" ] || return 1
    if [ -f "$_dst" ] && sha256_match "$_src" "$_dst"; then return 0; fi
    [ -n "$_label" ] || _label="Deploy $(basename "$_dst")"
    ebegin "$_label"
    mkdir -p "$(dirname "$_dst")"
    cp -f "$_src" "$_dst" || { eend 1; return 1; }
    sha256_match "$_src" "$_dst" || { eend 1; return 1; }
    eend 0
    return 0
}

atomic_replace_file() {
    _src="$1" ; _dst="$2" ; _label="$3"
    [ -f "$_src" ] || return 1
    if [ -f "$_dst" ] && sha256_match "$_src" "$_dst"; then return 0; fi
    [ -n "$_label" ] || _label="Atomic deploy $(basename "$_dst")"
    _tmp="$(dirname "$_dst")/.tmp-$(basename "$_dst").$$"
    ebegin "$_label"
    mkdir -p "$(dirname "$_dst")"
    cp -f "$_src" "$_tmp" || { rm -f "$_tmp"; eend 1; return 1; }
    sha256_match "$_src" "$_tmp" || { rm -f "$_tmp"; eend 1; return 1; }
    mv -f "$_tmp" "$_dst" || { rm -f "$_tmp"; eend 1; return 1; }
    sha256_match "$_src" "$_dst" || { eend 1; return 1; }
    eend 0
    return 0
}

###############################################################################
# WRITE .alpine-release
###############################################################################

write_alpine_release() {
    _ver="$1"
    [ -n "$_ver" ] || { warn "write_alpine_release: version empty  skip"; return 1; }
    if [ "$ROLE" = "domU" ] || [ "$ROLE" = "baremetal" ]; then
        printf '%s\n' "$_ver" > "$BOOT_MNT/.alpine-release"
        ok ".alpine-release -> $BOOT_MNT ($_ver)"
    fi
    if [ "$ROLE" = "dom0" ]; then
        printf '%s\n' "$_ver" > "$BOOT_MNT/.alpine-release"
        ok ".alpine-release -> $BOOT_MNT ($_ver)"
    fi
    if [ "$ROLE" = "dom0" ] && [ -d "/opt/vm/base/apks" ]; then
        printf '%s\n' "$_ver" > "/opt/vm/base/apks/.alpine-release"
        ok ".alpine-release -> /opt/vm/base/apks ($_ver)"
    fi
}

###############################################################################
# VERSION DETECTION
###############################################################################

alpine_release_version() {
    # Both TRINITY's plain version and Alpine ISO identification are valid.
    sed -nE 's/^(alpine-[a-zA-Z0-9_-]+-)?([0-9]+\.[0-9]+\.[0-9]+)([[:space:]].*)?$/\2/p' "$1" | head -n1
}

local_alpine_ver_dir() {
    local _dir _repo_dir _boot_dir _ver _f
    _dir="$1"
    _repo_dir=$(dirname "$_dir")
    _boot_dir=$(dirname "$_repo_dir")

    if [ -f "$_boot_dir/.alpine-release" ]; then
        _ver=$(alpine_release_version "$_boot_dir/.alpine-release")
        [ -z "$_ver" ] || { printf '%s\n' "$_ver"; return; }
    fi
    if [ -f "$_repo_dir/.alpine-release" ]; then
        _ver=$(alpine_release_version "$_repo_dir/.alpine-release")
        [ -z "$_ver" ] || { printf '%s\n' "$_ver"; return; }
    fi

    _f=$(find "$_dir" -maxdepth 1 -name "alpine-base-*.apk" 2>/dev/null | sort | tail -n1)
    [ -n "$_f" ] || { echo "" ; return; }
    basename "$_f" | sed 's/alpine-base-//; s/-r[0-9]*\.apk$//'
}

kernel_to_apk_version() {
    _kver="$1"
    _pkgver=${_kver%-${FLAVORS}}
    case "$_pkgver" in
        *-r[0-9]*) printf '%s\n' "$_pkgver" ;;
        *-[0-9]*)  printf '%s-r%s\n' "${_pkgver%-*}" "${_pkgver##*-}" ;;
        *)         printf '%s\n' "$_pkgver" ;;
    esac
}

apk_pkg_version() {
    _dir="$1"
    _pkg="$2"
    [ -f "$_dir/APKINDEX.tar.gz" ] || { echo ""; return; }
    tar -xOzf "$_dir/APKINDEX.tar.gz" APKINDEX 2>/dev/null \
        | awk -v p="$_pkg" '
            $0 == "P:" p { found = 1; next }
            found && /^V:/ { sub(/^V:/, ""); print; exit }
            /^$/ { found = 0 }
        '
}

local_kernel_ver_dir() {
    _dir="$1"
    [ -d "$_dir" ] || { echo "" ; return; }
    # Purge versioned parasites (vmlinuz-lts-6.x.x style)
    for _f in "$_dir"/vmlinuz-"$FLAVORS"-* \
               "$_dir"/initramfs-"$FLAVORS"-* \
               "$_dir"/modloop-"$FLAVORS"-*; do
        [ -f "$_f" ] || continue
        rm -f "$_f" && info "  purged parasite: $(basename "$_f")"
    done
    _ver=$(find "$_dir" -maxdepth 1 -type f -name "config-*-$FLAVORS" 2>/dev/null \
        | head -n1 | sed 's/.*config-//')
    [ -n "$_ver" ] && [ -f "$_dir/vmlinuz-$FLAVORS" ] && { echo "$_ver" ; return; }
    echo ""
}

local_domu_modloop_ver_dir() {
    _dir="$1"
    [ -d "$_dir" ] || { echo "" ; return; }
    file_mtime_compact "$_dir/modloop-$FLAVORS"
}

managed_kernel_manifest() {
    _dir="$1"
    _with_modloop="$2"
    [ -d "$_dir" ] || return 1

    {
        for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS"; do
            [ -f "$_dir/$_name" ] || continue
            printf '%s  %s\n' "$(sha256_file "$_dir/$_name")" "$_name"
        done
        if [ "$_with_modloop" = "1" ] && [ -f "$_dir/modloop-$FLAVORS" ]; then
            printf '%s  %s\n' "$(sha256_file "$_dir/modloop-$FLAVORS")" "modloop-$FLAVORS"
        fi
        find "$_dir" -maxdepth 1 -type f \( -name "config-*-$FLAVORS" -o -name "System.map-*-$FLAVORS" \) 2>/dev/null \
            | sort | while read _f; do
                [ -f "$_f" ] || continue
                printf '%s  %s\n' "$(sha256_file "$_f")" "$(basename "$_f")"
            done
    } | sort
}

managed_apk_manifest() {
    _dir="$1"
    [ -d "$_dir" ] || return 1

    find "$_dir" -maxdepth 1 -type f \( -name "*.apk" -o -name "APKINDEX.tar.gz" \) 2>/dev/null \
        | sort | while read _f; do
            [ -f "$_f" ] || continue
            printf '%s  %s\n' "$(sha256_file "$_f")" "$(basename "$_f")"
        done
}

apk_file_count() {
    _dir="$1"
    [ -d "$_dir" ] || { echo 0; return; }
    find "$_dir" -maxdepth 1 -type f -name "*.apk" 2>/dev/null | wc -l
}

apk_index_pkg_count() {
    _dir="$1"
    [ -f "$_dir/APKINDEX.tar.gz" ] || { echo 0; return; }
    tar -xOzf "$_dir/APKINDEX.tar.gz" APKINDEX 2>/dev/null \
        | grep -c '^P:' 2>/dev/null || echo 0
}

apk_index_signed() {
    _dir="$1"
    [ -f "$_dir/APKINDEX.tar.gz" ] || return 1
    tar -tzf "$_dir/APKINDEX.tar.gz" 2>/dev/null \
        | grep -q '^\.SIGN\.RSA\.'
}

apk_file_pkgname() {
    _apk="$1"
    tar -xOzf "$_apk" .PKGINFO 2>/dev/null \
        | awk -F' = ' '$1 == "pkgname" { print $2; exit }'
}

apk_index_matches_repo() {
    _dir="$1"
    [ -d "$_dir" ] || return 1
    [ -f "$_dir/APKINDEX.tar.gz" ] || return 1
    _idx_names="$(mktemp)"
    _apk_names="$(mktemp)"
    tar -xOzf "$_dir/APKINDEX.tar.gz" APKINDEX 2>/dev/null \
        | sed -n 's/^P://p' | sort -u > "$_idx_names" || {
            rm -f "$_idx_names" "$_apk_names"
            return 1
        }

    for _apk in "$_dir"/*.apk; do
        [ -f "$_apk" ] || continue
        _pkg="$(apk_file_pkgname "$_apk")"
        [ -n "$_pkg" ] || {
            rm -f "$_idx_names" "$_apk_names"
            return 1
        }
        printf '%s\n' "$_pkg"
    done | sort -u > "$_apk_names"

    comm -23 "$_apk_names" "$_idx_names" | grep -q . && {
        rm -f "$_idx_names" "$_apk_names"
        return 1
    }
    rm -f "$_idx_names" "$_apk_names"
    return 0
}

apk_index_valid_for_repo() {
    _dir="$1"
    apk_index_signed "$_dir" && apk_index_matches_repo "$_dir"
}

signed_apk_index_source() {
    for _idx in \
        "$DOWNLOAD_TMP/apks-domU/APKINDEX.tar.gz" \
        "$DOWNLOAD_TMP/apks-dom0/APKINDEX.tar.gz" \
        "$BOOT_MNT/apks/$ARCH/APKINDEX.tar.gz" \
        "/media/XEN-BOOT/apks/$ARCH/APKINDEX.tar.gz"; do
        [ -f "$_idx" ] || continue
        tar -tzf "$_idx" 2>/dev/null | grep -q '^\.SIGN\.RSA\.' || continue
        printf '%s\n' "$_idx"
        return 0
    done
    return 1
}

refresh_signed_apk_index_dir() {
    _dir="$1"
    [ -d "$_dir" ] || return 1
    _idx="$(signed_apk_index_source 2>/dev/null || true)"
    [ -n "$_idx" ] || return 1
    cp -f "$_idx" "$_dir/APKINDEX.tar.gz"
    apk_index_matches_repo "$_dir"
}

apkovl_tree_manifest() {
    _dir="$1"
    [ -d "$_dir" ] || return 1

    (
        cd "$_dir" || exit 1
        find . \( -type f -o -type l \) | sort | while read _f; do
            _rel=$(printf '%s' "$_f" | sed 's#^\\./##')
            if [ -L "$_rel" ]; then
                printf 'L %s  %s\n' "$(readlink "$_rel")" "$_rel"
            else
                printf 'F %s  %s\n' "$(sha256_file "$_rel")" "$_rel"
            fi
        done
    )
}

apkovl_archive_manifest() {
    _archive="$1"
    [ -f "$_archive" ] || return 1

    _tmp="/var/tmp/trinity-apkovl-manifest.$$"
    rm -rf "$_tmp"
    mkdir -p "$_tmp" || return 1
    if ! tar -xzf "$_archive" -C "$_tmp" 2>/dev/null; then
        rm -rf "$_tmp"
        return 1
    fi
    apkovl_tree_manifest "$_tmp"
    _rc=$?
    rm -rf "$_tmp"
    return "$_rc"
}

###############################################################################
# SANITIZE  remove versioned kernel files left by update-kernel
###############################################################################

sanitize_boot() {
    _mnt="$1" ; _dirty=0
    for _f in "$_mnt/boot"/vmlinuz-"$FLAVORS"-* \
               "$_mnt/boot"/initramfs-"$FLAVORS"-* \
               "$_mnt/boot"/modloop-"$FLAVORS"-*; do
        [ -f "$_f" ] || continue
        ensure_rw "$_mnt"
        rm -f "$_f" && info "  purged: $(basename "$_f")"
        _dirty=1
    done
    [ "$_dirty" = "1" ] && sync || true
}

cache_current_xen_assets() (
    # Only current release assets may drive boot integrity checks or deployment.
    [ "$ROLE" = "dom0" ] || return 0
    [ -n "$1" ] || return 1
    _xen_tag="$1"
    _xen_assets=$(gh_asset_list "$_xen_tag") || return 1
    printf '%s\n' "$_xen_assets" | grep -Fxq 'xen.gz' || return 1
    for _xen_name in $_xen_assets; do
        case "$_xen_name" in
            xen*.gz|xen*.config)
                gh_download_asset "$_xen_tag" "$_xen_name" "$DOWNLOAD_TMP/xen-$_xen_name" || return 1 ;;
        esac
    done
    # Remove obsolete download references only after the current set is ready.
    for _xen_cached in "$DOWNLOAD_TMP"/xen-xen*.gz "$DOWNLOAD_TMP"/xen-xen*.config; do
        [ -f "$_xen_cached" ] || continue
        _xen_name=${_xen_cached##*/xen-}
        printf '%s\n' "$_xen_assets" | grep -Fxq "$_xen_name" && continue
        rm -f "$_xen_cached" || return 1
    done
)

purge_old_xen_boot() (
    # Isolate cleanup variables from the calling update.
    _bootdir="$1"
    [ -s "$_bootdir/xen.gz" ] || return 0
    gzip -t "$_bootdir/xen.gz" 2>/dev/null || return 1

    # Identify the installed version by content, never by stale download names.
    _current=
    for _image in "$_bootdir"/xen-[0-9]*.gz; do
        [ -f "$_image" ] || continue
        cmp -s "$_bootdir/xen.gz" "$_image" || continue
        _version=${_image##*/xen-}
        _version=${_version%.gz}
        case "$_version" in
            *.*.*) _current="$_current $_version" ;;
        esac
    done
    [ -n "$_current" ] || return 0

    _dirty=0
    for _old in "$_bootdir"/xen-[0-9]*.gz "$_bootdir"/xen-[0-9]*.config; do
        [ -f "$_old" ] || [ -L "$_old" ] || continue
        case "$_old" in
            *.gz) cmp -s "$_bootdir/xen.gz" "$_old" && continue ;;
            *.config)
                _version=${_old##*/xen-}
                _version=${_version%.config}
                case " $_current " in *" $_version "*) continue ;; esac ;;
        esac
        if [ "$_dirty" = "0" ]; then
            mount -o remount,rw "${_bootdir%/boot}" || return 1
        fi
        rm -f "$_old" || return 1
        info "  purged old xen: ${_old##*/}"
        _dirty=1
    done
    [ "$_dirty" = "0" ] || sync
)

boot_reclaimable_modloop_kb() {
    _mnt="$1"
    _sum=0

    for _f in "$_mnt/boot/modloop-$FLAVORS" "$_mnt/boot"/modloop-*"-$FLAVORS"; do
        [ -f "$_f" ] || continue
        _kb=$(du -k "$_f" 2>/dev/null | awk 'NR==1{print $1}')
        [ -n "$_kb" ] || _kb=0
        _sum=$(( _sum + _kb ))
    done

    echo "$_sum"
}

###############################################################################
# UPDATE ALPINE
###############################################################################

update_alpine() {
    _role="$1" ; _atag="$2"
    _aver=$(tag_alpine_ver "$_atag")
    log "Update Alpine ${_role} -> ${_aver}"

    gh_invalidate_cache "$_atag"
    gh_release_cache "$_atag" > /dev/null

    sanitize_boot "$BOOT_MNT"
    ensure_rw "$BOOT_MNT"
    rm -rf "$DOWNLOAD_TMP/apks-${_role}"
    mkdir -p "$DOWNLOAD_TMP/apks-${_role}"

    _assets=$(gh_asset_list "$_atag")
    echo "$_assets" | while read _name; do
        [ -n "$_name" ] || continue
        case "$_name" in
            *.apk|APKINDEX.tar.gz)
                gh_download_asset "$_atag" "$_name" \
                    "$DOWNLOAD_TMP/apks-${_role}/$_name" ;;
            *.rsa.pub)
                [ "$_role" = "dom0" ] || continue
                gh_download_asset "$_atag" "$_name" \
                    "$DOWNLOAD_TMP/apks-${_role}/$_name" ;;
            xen*.gz|xen*.config)
                [ "$_role" = "dom0" ] || continue
                gh_download_asset "$_atag" "$_name" \
                    "$DOWNLOAD_TMP/xen-$_name" ;;
        esac
    done

    _release_kernel_apk=$(apk_pkg_version "$DOWNLOAD_TMP/apks-${_role}" "linux-$FLAVORS")
    [ -n "$_release_kernel_apk" ] \
        || die "${_atag} incoherent: missing linux-$FLAVORS APK"
    _expected_kernel_apk=$(kernel_to_apk_version "$LATEST_KERNEL")
    [ "$_release_kernel_apk" = "$_expected_kernel_apk" ] \
        || die "${_atag} incoherent: linux-$FLAVORS APK=$_release_kernel_apk expected=$_expected_kernel_apk"
    if [ "$_role" = "dom0" ]; then
        for _key in "$DOWNLOAD_TMP/apks-${_role}"/*.rsa.pub; do
            [ -f "$_key" ] || continue
            mkdir -p /etc/apk/keys
            cp -f "$_key" "/etc/apk/keys/$(basename "$_key")" \
                || die "Cannot install APK repository public key: $(basename "$_key")"
        done
    fi

    mkdir -p "$BOOT_MNT/boot" "$BOOT_MNT/apks/$ARCH"

    if [ "$_role" = "dom0" ]; then
        apk_index_signed "$DOWNLOAD_TMP/apks-${_role}" \
            || die "${_atag} incoherent: unsigned dom0 APKINDEX"
        apk_index_matches_repo "$DOWNLOAD_TMP/apks-${_role}" \
            || die "${_atag} incoherent: APKINDEX does not match dom0 APK files"
    fi
    if [ "$_role" = "domU" ]; then
        _apk_need=$(du -sk "$DOWNLOAD_TMP/apks-${_role}" 2>/dev/null | awk 'NR==1{print $1}')
        _apk_avail=$(df -k "$BOOT_MNT" | awk 'NR==2{print $4}')
        _apk_current=$(du -sk "$BOOT_MNT/apks/$ARCH" 2>/dev/null | awk 'NR==1{print $1}')
        [ -n "$_apk_need" ] || _apk_need=0
        [ -n "$_apk_avail" ] || _apk_avail=0
        [ -n "$_apk_current" ] || _apk_current=0
        if [ $((_apk_avail + _apk_current)) -lt "$_apk_need" ]; then
            die "Cannot safely refresh domU APK repo on $BOOT_MNT: ${_apk_avail}k avail, ${_apk_current}k reclaimable, ${_apk_need}k needed"
        fi
    fi
    ebegin "Deploying APKs"
    assert_apk_cache_separate "$BOOT_MNT/apks/$ARCH" || die "Boot repository overlaps installed APK cache"
    rm -f "$BOOT_MNT/apks/$ARCH"/*.apk "$BOOT_MNT/apks/$ARCH/APKINDEX.tar.gz"
    for _f in "$DOWNLOAD_TMP/apks-${_role}"/*.apk \
              "$DOWNLOAD_TMP/apks-${_role}/APKINDEX.tar.gz"; do
        [ -f "$_f" ] || continue
        cp -f "$_f" "$BOOT_MNT/apks/$ARCH/" || { eend 1; die "Copy failed: $(basename "$_f")"; }
    done
    sha256_match "$DOWNLOAD_TMP/apks-${_role}/APKINDEX.tar.gz" \
                 "$BOOT_MNT/apks/$ARCH/APKINDEX.tar.gz" \
        || { eend 1; die "SHA256 mismatch: APKINDEX"; }
    if [ "$_role" = "dom0" ]; then
        apk_index_signed "$BOOT_MNT/apks/$ARCH" \
            || { eend 1; die "Deployed dom0 APKINDEX is unsigned"; }
        apk_index_matches_repo "$BOOT_MNT/apks/$ARCH" \
            || { eend 1; die "Deployed dom0 APKINDEX does not match APK files"; }
    fi
    eend 0

    touch "$BOOT_MNT/apks/.boot_repository"
    write_alpine_release "$_aver"

    if [ "$_role" = "dom0" ]; then
        for _f in "$DOWNLOAD_TMP"/xen-xen*.gz "$DOWNLOAD_TMP"/xen-xen*.config; do
            [ -f "$_f" ] || continue
            _name=$(basename "$_f" | sed 's/^xen-//')
            deploy_file "$_f" "$BOOT_MNT/boot/$_name"
        done
        purge_old_xen_boot "$BOOT_MNT/boot" || die "Xen boot cleanup failed"
    fi

    sync
    ok "Alpine ${_aver} deployed"
}

###############################################################################
# UPDATE KERNEL dom0
###############################################################################

update_kernel_dom0() {
    _ktag="$1"
    _kver=$(tag_kernel_ver "$_ktag")
    log "Update kernel dom0 -> ${_kver}"
    DOM0_KERNEL_ARTIFACT_CHANGED=1

    backup_kernel "dom0"
    gh_invalidate_cache "$_ktag"
    gh_release_cache "$_ktag" > /dev/null

    sanitize_boot "$BOOT_MNT"
    ensure_rw "$BOOT_MNT"
    rm -rf "$DOWNLOAD_TMP/kernel-dom0"
    mkdir -p "$DOWNLOAD_TMP/kernel-dom0" "$BOOT_MNT/boot"

    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        gh_download_asset "$_ktag" "$_name" "$DOWNLOAD_TMP/kernel-dom0/$_name"
    done
    gh_download_asset_optional "$_ktag" "alpine-release" \
        "$DOWNLOAD_TMP/kernel-dom0/alpine-release" \
        || gh_download_asset_optional "$_ktag" "default.alpine-release" \
            "$DOWNLOAD_TMP/kernel-dom0/alpine-release" \
        || true

    rm -f "$BOOT_MNT/boot/vmlinuz-$FLAVORS" \
          "$BOOT_MNT/boot/initramfs-$FLAVORS" \
          "$BOOT_MNT/boot/modloop-$FLAVORS"
    rm -f "$BOOT_MNT/boot"/config-*-"$FLAVORS" \
          "$BOOT_MNT/boot"/System.map-*-"$FLAVORS"

    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        deploy_file "$DOWNLOAD_TMP/kernel-dom0/$_name" "$BOOT_MNT/boot/$_name"
    done

    if [ -s "$DOWNLOAD_TMP/kernel-dom0/alpine-release" ]; then
        _ar=$(cat "$DOWNLOAD_TMP/kernel-dom0/alpine-release")
    else
        _ar=$(tag_alpine_ver "$(gh_latest_tag "alpine-dom0-")")
    fi
    write_alpine_release "${_ar:-$LATEST_ALPINE}"

    sync
    ok "Kernel dom0 ${_kver} deployed"
}

###############################################################################
# UPDATE KERNEL domU
###############################################################################

update_kernel_domu() {
    _ktag="$1"
    _kver=$(tag_kernel_ver "$_ktag")
    log "Update kernel domU -> ${_kver}"

    backup_kernel "domU"
    gh_invalidate_cache "$_ktag"
    gh_release_cache "$_ktag" > /dev/null

    rm -rf "$DOWNLOAD_TMP/kernel-domU"
    mkdir -p "$DOWNLOAD_TMP/kernel-domU"

    if [ "$ROLE" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
        for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                     "config-${_kver}" "System.map-${_kver}"; do
            gh_download_asset "$_ktag" "$_name" "$DOWNLOAD_TMP/kernel-domU/$_name"
        done
    else
        gh_download_asset "$_ktag" "modloop-$FLAVORS" \
            "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS"
    fi
    gh_download_asset_optional "$_ktag" "alpine-release" \
        "$DOWNLOAD_TMP/kernel-domU/alpine-release" \
        || gh_download_asset_optional "$_ktag" "default.alpine-release" \
            "$DOWNLOAD_TMP/kernel-domU/alpine-release" \
        || true

    if [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
        BAREMETAL_KERNEL_ARTIFACT_CHANGED=1

        _domu_boot="$BOOT_MNT"
        [ -n "$_domu_boot" ] && [ -d "$_domu_boot" ] || _domu_boot="/media/ALPINE-BOOT"
        [ -d "$_domu_boot" ] || die "ALPINE-BOOT directory not found"
        is_exact_mountpoint "$_domu_boot" || die "ALPINE-BOOT not mounted for kernel deploy"

        _domu_dev=$(findmnt -n -o SOURCE "$_domu_boot" 2>/dev/null)
        _domu_dev_resolved=$(resolve_block_device "$_domu_dev" 2>/dev/null || true)
        [ -n "$_domu_dev_resolved" ] && _domu_dev="$_domu_dev_resolved"
        _domu_fstype=$(findmnt -n -o FSTYPE "$_domu_boot" 2>/dev/null)

        if [ "$_domu_fstype" = "vfat" ] && [ -n "$_domu_dev" ] \
            && command -v fsck.fat >/dev/null 2>&1; then
            if can_live_format_boot_device "$_domu_dev" && ! modloop_holders_present "$_domu_boot"; then
                _fat32_fsck "$_domu_dev" "$_domu_boot" \
                    || die "Cannot remount $_domu_boot rw after fsck"
            else
                info "FAT32 fsck skipped  live baremetal boot is still in use"
                mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" \
                    || die "Cannot remount $_domu_boot rw for kernel deploy"
            fi
        else
            ensure_rw "$_domu_boot"
        fi

        if ! touch "$_domu_boot/.rw_test" 2>/dev/null; then
            die "ALPINE-BOOT mounted read-only"
        fi
        rm -f "$_domu_boot/.rw_test"

        sanitize_boot "$_domu_boot"
        mkdir -p "$_domu_boot/boot"

        _need=$(du -ck \
            "$DOWNLOAD_TMP/kernel-domU/vmlinuz-$FLAVORS" \
            "$DOWNLOAD_TMP/kernel-domU/initramfs-$FLAVORS" \
            "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
            "$DOWNLOAD_TMP/kernel-domU/config-${_kver}" \
            "$DOWNLOAD_TMP/kernel-domU/System.map-${_kver}" \
            2>/dev/null | awk 'END{print $1}')
        _avail=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
        [ -n "$_need" ] || _need=0
        [ -n "$_avail" ] || _avail=0
        if [ "$_avail" -lt "$_need" ]; then
            die "Cannot atomically refresh $_domu_boot: ${_avail}k available, ${_need}k needed"
        fi

        atomic_replace_file "$DOWNLOAD_TMP/kernel-domU/vmlinuz-$FLAVORS" \
            "$_domu_boot/boot/vmlinuz-$FLAVORS" "Atomic deploy vmlinuz-$FLAVORS" \
            || die "Atomic deploy failed: $_domu_boot/boot/vmlinuz-$FLAVORS"
        atomic_replace_file "$DOWNLOAD_TMP/kernel-domU/initramfs-$FLAVORS" \
            "$_domu_boot/boot/initramfs-$FLAVORS" "Atomic deploy initramfs-$FLAVORS" \
            || die "Atomic deploy failed: $_domu_boot/boot/initramfs-$FLAVORS"
        atomic_replace_file "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
            "$_domu_boot/boot/modloop-$FLAVORS" "Atomic deploy modloop-$FLAVORS" \
            || die "Atomic deploy failed: $_domu_boot/boot/modloop-$FLAVORS"
        atomic_replace_file "$DOWNLOAD_TMP/kernel-domU/config-${_kver}" \
            "$_domu_boot/boot/config-${_kver}" "Atomic deploy config-${_kver}" \
            || die "Atomic deploy failed: $_domu_boot/boot/config-${_kver}"
        atomic_replace_file "$DOWNLOAD_TMP/kernel-domU/System.map-${_kver}" \
            "$_domu_boot/boot/System.map-${_kver}" "Atomic deploy System.map-${_kver}" \
            || die "Atomic deploy failed: $_domu_boot/boot/System.map-${_kver}"

        for _old in "$_domu_boot/boot"/config-*-"$FLAVORS" \
                    "$_domu_boot/boot"/System.map-*-"$FLAVORS"; do
            [ -f "$_old" ] || continue
            case "$(basename "$_old")" in
                "config-${_kver}"|"System.map-${_kver}") continue ;;
            esac
            rm -f "$_old" && info "  purged old kernel metadata: $(basename "$_old")"
        done

        if [ -s "$DOWNLOAD_TMP/kernel-domU/alpine-release" ]; then
            _ar=$(cat "$DOWNLOAD_TMP/kernel-domU/alpine-release")
        else
            _ar=$(tag_alpine_ver "$(gh_latest_tag "alpine-domU-")")
        fi
        printf '%s\n' "${_ar:-$LATEST_ALPINE}" > "$_domu_boot/.alpine-release"

        sync
        ok "domU kernel ${_kver} -> $_domu_boot"
        ok "domU kernel ${_kver} deployed"
        return 0
    fi

    if [ "$ROLE" = "dom0" ]; then
        DOM0_KERNEL_ARTIFACT_CHANGED=1
        _opt_vm_base_boot_updated=0
        for _dir in $DOMU_KERNEL_DIRS; do
            [ -d "$_dir" ] || continue
            info "  deploy domU kernel -> $_dir"

            rm -f "$_dir"/vmlinuz-"$FLAVORS"-* "$_dir"/initramfs-"$FLAVORS"-*
            rm -f "$_dir"/System.map-*-"$FLAVORS" "$_dir"/config-*-"$FLAVORS"

            for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" \
                         "config-${_kver}" "System.map-${_kver}"; do
                deploy_file "$DOWNLOAD_TMP/kernel-domU/$_name" "$_dir/$_name"
            done

            if [ "$_dir" = "/opt/vm/base/boot" ]; then
                rm -f "$_dir/modloop-$FLAVORS" "$_dir"/modloop-*-"$FLAVORS"
                deploy_file "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                            "$_dir/modloop-$FLAVORS"
                ok "domU modloop ${_kver} -> $_dir"
                _opt_vm_base_boot_updated=1
            fi

            if [ "$_dir" = "/var/lib/xen/boot/kernel" ]; then
                ok "domU kernel ${_kver} -> /var/lib/xen/boot/kernel"
            fi

            ok "domU kernel ${_kver} -> $_dir"
        done

        [ "$_opt_vm_base_boot_updated" = "1" ] && DDM_REBUILD_NEEDED=1

        ok "domU kernel ${_kver} deployed"
        return 0
    fi

    _domu_boot="$BOOT_MNT"
    [ -n "$_domu_boot" ] && [ -d "$_domu_boot" ] || _domu_boot="/media/ALPINE-BOOT"
    [ -d "$_domu_boot" ] || die "ALPINE-BOOT directory not found"
    is_exact_mountpoint "$_domu_boot" || die "ALPINE-BOOT not mounted for modloop deploy"

    _domu_dev=$(findmnt -n -o SOURCE "$_domu_boot" 2>/dev/null)
    _domu_dev_resolved=$(resolve_block_device "$_domu_dev" 2>/dev/null || true)
    [ -n "$_domu_dev_resolved" ] && _domu_dev="$_domu_dev_resolved"
    _domu_fstype=$(findmnt -n -o FSTYPE "$_domu_boot" 2>/dev/null)

    if [ "$_domu_fstype" = "vfat" ] && [ -n "$_domu_dev" ] \
        && command -v fsck.fat >/dev/null 2>&1; then
        if can_live_format_boot_device "$_domu_dev" && ! modloop_holders_present "$_domu_boot"; then
            _MODLOOP_DETACHED=1
            _fat32_fsck "$_domu_dev" "$_domu_boot" \
                || die "Cannot remount $_domu_boot rw for modloop deployment"
        else
            info "FAT32 fsck skipped  live domU boot is still in use"
            mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" \
                || die "Cannot remount $_domu_boot rw for modloop deployment"
        fi
    else
        ensure_rw "$_domu_boot"
    fi

    if ! touch "$_domu_boot/.rw_test" 2>/dev/null; then
        die "ALPINE-BOOT is not writable; modloop deployment failed"
    fi
    rm -f "$_domu_boot/.rw_test"

    sanitize_boot "$_domu_boot"
    mkdir -p "$_domu_boot/boot"

    _loop=$(modloop_loop_devices "$_domu_boot" | head -n1)
    if [ -n "$_loop" ]; then
        info "  detaching loop $_loop before purge"
        detach_boot_loops "$_domu_boot" >/dev/null 2>&1 || true
        _MODLOOP_DETACHED=1
        sync
    fi
    _old_modloop_copy="$DOWNLOAD_TMP/modloop-prev-$$"
    _old_space=$(boot_reclaimable_modloop_kb "$_domu_boot")
    [ -z "$_old_space" ] && _old_space=0

    if ! mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT"; then
        if [ -n "$_domu_dev" ] && command -v mkfs.vfat >/dev/null 2>&1; then
            warn "Cannot remount $_domu_boot rw; forcing ALPINE-BOOT rebuild"
            rebuild_domu_boot_partition \
                "$_domu_dev" \
                "$_domu_boot" \
                "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                || die "Cannot rebuild $_domu_boot after remount failure"
            sync
            reattach_modloop "$_domu_boot"
            ok "domU modloop ${_kver} forced rebuild"
            ok "domU kernel ${_kver} deployed"
            return 0
        fi
        die "Cannot remount $_domu_boot after purge"
    fi

    _avail=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
    _need=$(du -k "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" | awk '{print $1}')
    _can_atomic_modloop=0
    [ "$_avail" -ge "$_need" ] && _can_atomic_modloop=1
    if [ "$_can_atomic_modloop" != "1" ]; then
        warn "Atomic modloop replace not possible on $_domu_boot (${_avail}k avail, ${_need}k needed)"
        warn "Attempting to release any remaining modloop holders before fallback"
        detach_boot_loops "$_domu_boot" >/dev/null 2>&1 || true
        umount /.modloop 2>/dev/null || true
        sync
        mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" >/dev/null 2>&1 || true
        _avail_after_release=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
        [ -n "$_avail_after_release" ] || _avail_after_release="$_avail"
        if [ "$_avail_after_release" -gt "$_avail" ]; then
            info "  boot space recovered after holder release: ${_avail}k -> ${_avail_after_release}k"
            _avail="$_avail_after_release"
            [ "$_avail" -ge "$_need" ] && _can_atomic_modloop=1
        fi
        if [ "$_can_atomic_modloop" != "1" ] && modloop_holders_present "$_domu_boot"; then
            stop_docker_modloop_users "$_domu_boot"
            mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" >/dev/null 2>&1 || true
            _avail_after_docker=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
            [ -n "$_avail_after_docker" ] || _avail_after_docker="$_avail"
            info "  boot space after Docker stop: ${_avail}k -> ${_avail_after_docker}k"
            _avail="$_avail_after_docker"
            [ "$_avail" -ge "$_need" ] && _can_atomic_modloop=1
        fi
    fi
    if [ $((_avail + _old_space)) -lt "$_need" ]; then
        warn "Not enough space on $_domu_boot (${_avail}k avail, ${_old_space}k reclaimable, ${_need}k needed)"
        if [ -n "$_domu_dev" ] && command -v mkfs.vfat >/dev/null 2>&1; then
            if modloop_holders_present "$_domu_boot"; then
                stop_docker_modloop_users "$_domu_boot"
                mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" >/dev/null 2>&1 || true
                _avail_after_docker=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
                [ -n "$_avail_after_docker" ] || _avail_after_docker="$_avail"
                info "  boot space after Docker stop: ${_avail}k -> ${_avail_after_docker}k"
                _avail="$_avail_after_docker"
                if [ "$_avail" -ge "$_need" ]; then
                    atomic_replace_file \
                        "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                        "$_domu_boot/boot/modloop-$FLAVORS" \
                        "Atomic deploy modloop-$FLAVORS" \
                        || {
                            reattach_modloop "$_domu_boot"
                            die "Atomic deploy failed: $_domu_boot/boot/modloop-$FLAVORS"
                        }
                else
                    warn "Last resort: reformatting and rebuilding full ALPINE-BOOT"
                    rebuild_domu_boot_partition \
                        "$_domu_dev" \
                        "$_domu_boot" \
                        "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS"
                fi
            else
                warn "Last resort: reformatting and rebuilding full ALPINE-BOOT"
                rebuild_domu_boot_partition \
                    "$_domu_dev" \
                    "$_domu_boot" \
                    "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS"
            fi
        else
            reattach_modloop "$_domu_boot"
            die "Cannot safely refresh $_domu_boot: insufficient space and no rebuild path available"
        fi
    else
        _rebuilt_after_purge=0
        if [ "$_can_atomic_modloop" = "1" ]; then
            atomic_replace_file \
                "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                "$_domu_boot/boot/modloop-$FLAVORS" \
                "Atomic deploy modloop-$FLAVORS" \
                || {
                    reattach_modloop "$_domu_boot"
                    die "Atomic deploy failed: $_domu_boot/boot/modloop-$FLAVORS"
                }
            rm -f "$_domu_boot/boot"/modloop-*-"$FLAVORS" 2>/dev/null || true
            _rebuilt_after_purge=1
        fi
        if [ "$_rebuilt_after_purge" != "1" ]; then
        if [ -f "$_domu_boot/boot/modloop-$FLAVORS" ]; then
            if ! backup_modloop_file \
                "$_domu_boot/boot/modloop-$FLAVORS" \
                "$_old_modloop_copy" \
                "Backup existing modloop-$FLAVORS"; then
                warn "Cannot back up existing modloop; continuing without rollback backup"
                rm -f "$_old_modloop_copy"
            fi
        fi
        rm -f "$_domu_boot/boot/modloop-$FLAVORS"
        rm -f "$_domu_boot/boot"/modloop-*"-$FLAVORS"
        sync

        if ! mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT"; then
            if [ -n "$_domu_dev" ] && command -v mkfs.vfat >/dev/null 2>&1; then
                warn "Cannot remount $_domu_boot after modloop purge; forcing ALPINE-BOOT rebuild"
                rebuild_domu_boot_partition \
                    "$_domu_dev" \
                    "$_domu_boot" \
                    "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                    || {
                        restore_modloop_backup \
                            "$_old_modloop_copy" \
                            "$_domu_boot/boot/modloop-$FLAVORS" \
                            "Restore previous modloop-$FLAVORS"
                        die "Cannot rebuild $_domu_boot after modloop purge"
                    }
                rm -f "$_old_modloop_copy"
                _rebuilt_after_purge=1
            else
                die "Cannot remount $_domu_boot after modloop purge"
            fi
        fi

        _avail_after_purge=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
        if [ "$_avail_after_purge" -lt "$_need" ]; then
            warn "Space still insufficient after modloop purge (${_avail_after_purge}k avail, ${_need}k needed)"
            if [ -n "$_domu_dev" ] && command -v mkfs.vfat >/dev/null 2>&1; then
                if modloop_holders_present "$_domu_boot"; then
                    stop_docker_modloop_users "$_domu_boot"
                    mount_boot_rw "$_domu_boot" "$_domu_dev" "ALPINE-BOOT" >/dev/null 2>&1 || true
                    _avail_after_purge=$(df -k "$_domu_boot" | awk 'NR==2{print $4}')
                    [ -n "$_avail_after_purge" ] || _avail_after_purge=0
                    info "  boot space after Docker stop: ${_avail_after_purge}k"
                fi
                if [ "$_avail_after_purge" -ge "$_need" ]; then
                    try_deploy_file \
                        "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                        "$_domu_boot/boot/modloop-$FLAVORS" \
                        "Retry modloop-$FLAVORS" \
                        || restore_modloop_backup \
                            "$_old_modloop_copy" \
                            "$_domu_boot/boot/modloop-$FLAVORS" \
                            "Restore previous modloop-$FLAVORS" \
                        || die "Unable to restore any bootable modloop after forced holder release"
                    rm -f "$_old_modloop_copy"
                    _rebuilt_after_purge=1
                else
                    warn "Last resort: purge did not free enough space; reformatting and rebuilding full ALPINE-BOOT"
                    rebuild_domu_boot_partition \
                        "$_domu_dev" \
                        "$_domu_boot" \
                        "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                        || {
                            try_deploy_file \
                                "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                                "$_domu_boot/boot/modloop-$FLAVORS" \
                                "Retry modloop-$FLAVORS" \
                                || restore_modloop_backup \
                                    "$_old_modloop_copy" \
                                    "$_domu_boot/boot/modloop-$FLAVORS" \
                                    "Restore previous modloop-$FLAVORS" \
                                || die "Unable to restore any bootable modloop after failed rebuild"
                            rm -f "$_old_modloop_copy"
                            reattach_modloop "$_domu_boot"
                            die "ALPINE-BOOT rebuild failed after modloop purge"
                        }
                    rm -f "$_old_modloop_copy"
                    _rebuilt_after_purge=1
                fi
            else
                try_deploy_file \
                    "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                    "$_domu_boot/boot/modloop-$FLAVORS" \
                    "Retry modloop-$FLAVORS" \
                    || restore_modloop_backup \
                        "$_old_modloop_copy" \
                        "$_domu_boot/boot/modloop-$FLAVORS" \
                        "Restore previous modloop-$FLAVORS" \
                    || die "Unable to restore any bootable modloop after failed purge"
                rm -f "$_old_modloop_copy"
                reattach_modloop "$_domu_boot"
                die "Aborting boot update: insufficient usable space on $_domu_boot"
            fi
        fi

        if [ "$_rebuilt_after_purge" != "1" ]; then
            ebegin "Deploy modloop-$FLAVORS"
            cp -f "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                "$_domu_boot/boot/modloop-$FLAVORS"
            _cp_rc=$?
            if [ "$_cp_rc" -ne 0 ] \
                || ! sha256_match "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                                  "$_domu_boot/boot/modloop-$FLAVORS"; then
                eend 1
                try_deploy_file \
                    "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                    "$_domu_boot/boot/modloop-$FLAVORS" \
                    "Retry modloop-$FLAVORS" \
                    || restore_modloop_backup \
                        "$_old_modloop_copy" \
                        "$_domu_boot/boot/modloop-$FLAVORS" \
                        "Restore previous modloop-$FLAVORS" \
                    || die "Unable to restore any bootable modloop after failed deploy"
                rm -f "$_old_modloop_copy"
                reattach_modloop "$_domu_boot"
                die "Copy failed: $_domu_boot/boot/modloop-$FLAVORS"
            fi
            eend 0
            rm -f "$_old_modloop_copy"
        fi
        fi
    fi

    if [ -s "$DOWNLOAD_TMP/kernel-domU/alpine-release" ]; then
        _ar=$(cat "$DOWNLOAD_TMP/kernel-domU/alpine-release")
    else
        _ar=$(tag_alpine_ver "$(gh_latest_tag "alpine-domU-")")
    fi
    printf '%s\n' "${_ar:-$LATEST_ALPINE}" > "$_domu_boot/.alpine-release"

    sync
    reattach_modloop "$_domu_boot"
    ok "domU modloop ${_kver} deployed"
    ok "domU boot ${_kver} -> $_domu_boot"

    ok "domU kernel ${_kver} deployed"
}

###############################################################################
# UPDATE DOMU APKS
###############################################################################

update_domu_apks() {
    _atag="$1"
    _aver=$(tag_alpine_ver "$_atag")
    _base_apks="/opt/vm/base/apks/$ARCH"
    log "Update domU APKs -> ${_aver}"

    gh_invalidate_cache "$_atag"
    gh_release_cache "$_atag" > /dev/null

    rm -rf "$DOWNLOAD_TMP/apks-domU-base"
    mkdir -p "$DOWNLOAD_TMP/apks-domU-base" "$_base_apks"

    gh_asset_list "$_atag" | while read _name; do
        [ -n "$_name" ] || continue
        case "$_name" in
            *.apk|APKINDEX.tar.gz)
                gh_download_asset "$_atag" "$_name" \
                    "$DOWNLOAD_TMP/apks-domU-base/$_name" ;;
        esac
    done
    _base_download_kernel=$(apk_pkg_version "$DOWNLOAD_TMP/apks-domU-base" "linux-$FLAVORS")
    [ -n "$EXPECTED_DOMU_KERNEL_APK" ] && [ "$_base_download_kernel" = "$EXPECTED_DOMU_KERNEL_APK" ] \
        || die "domU base release kernel APK does not match target kernel"
    apk_index_matches_repo "$DOWNLOAD_TMP/apks-domU-base" \
        || die "domU base APKINDEX does not match downloaded APK files"

    ebegin "Deploying domU APKs"
    rm -f "$_base_apks"/*.apk "$_base_apks/APKINDEX.tar.gz"
    for _f in "$DOWNLOAD_TMP/apks-domU-base"/*.apk \
              "$DOWNLOAD_TMP/apks-domU-base/APKINDEX.tar.gz"; do
        [ -f "$_f" ] || continue
        cp -f "$_f" "$_base_apks/" || { eend 1; die "Copy failed: $(basename "$_f")"; }
    done
    sha256_match "$DOWNLOAD_TMP/apks-domU-base/APKINDEX.tar.gz" \
                 "$_base_apks/APKINDEX.tar.gz" \
        || { eend 1; die "SHA256 mismatch: domU APKINDEX"; }
    eend 0

    touch "/opt/vm/base/apks/.boot_repository"
    printf '%s\n' "$_aver" > "/opt/vm/base/apks/.alpine-release"
    sync_base_vm_cache
    repack_base_apkovl
    DDM_REBUILD_NEEDED=1
    ok "domU APKs ${_aver} deployed"
}

###############################################################################
# PRECHECKS
###############################################################################

[ "$(id -u)" = "0" ] || die "root required"
mkdir -p "$DOWNLOAD_TMP" "$CACHE_TMP"
START_EPOCH=$(date -u +%s)
acquire_lock
command -v wget >/dev/null 2>&1 || die "wget is required"

GH_TOKEN=""
[ -f "$GH_TOKEN_FILE" ] && GH_TOKEN=$(cat "$GH_TOKEN_FILE")
[ -n "$GH_TOKEN" ] && info "GitHub token loaded" \
    || warn "No GitHub token  API limit 60/hr"

###############################################################################
# STEP 1  ROLE + BOOT PARTITION
###############################################################################

log "TRINITY pull  boot self-healing controller"

ensure_installed_apk_cache || die "Installed APK cache incomplete; update refused"

ROLE=$(detect_role)
info "Role: $ROLE"
SCRIPT_MODE_RESOLVED=$(resolve_script_mode)
validate_script_mode
info "Mode: $SCRIPT_MODE_RESOLVED"
STATE_MESSAGE="starting"
write_state "running"

BOOT_MNT=$(detect_boot_mnt)
info "Boot partition: $BOOT_MNT"

case "$ROLE" in
    dom0) ALPINE_PREFIX="alpine-dom0-" ; KERNEL_PREFIX="kernel-dom0-" ;;
    domU) ALPINE_PREFIX="alpine-domU-" ; KERNEL_PREFIX="kernel-domU-" ;;
    baremetal) ALPINE_PREFIX="alpine-domU-" ; KERNEL_PREFIX="kernel-domU-" ;;
esac

###############################################################################
# STEP 2  QUERY GITHUB (index always fresh)
###############################################################################

rm -f "$CACHE_TMP/index.json" "$CACHE_TMP/index.tags" "$CACHE_TMP"/release-*.json

log "Querying GitHub Releases"
LATEST_ALPINE_TAG=$(gh_latest_tag "$ALPINE_PREFIX") || die "Cannot fetch complete GitHub release index"
LATEST_KERNEL_TAG=$(gh_latest_tag "$KERNEL_PREFIX") || die "Cannot fetch complete GitHub release index"
[ -n "$LATEST_ALPINE_TAG" ] || die "No ${ALPINE_PREFIX}* release on GitHub"
[ -n "$LATEST_KERNEL_TAG" ] || die "No ${KERNEL_PREFIX}* release on GitHub"

LATEST_ALPINE=$(tag_alpine_ver "$LATEST_ALPINE_TAG")
LATEST_KERNEL=$(tag_kernel_ver "$LATEST_KERNEL_TAG")
info "GitHub: Alpine=${LATEST_ALPINE}  kernel=${LATEST_KERNEL}"
STATE_TARGET_ALPINE_TAG="$LATEST_ALPINE_TAG"
STATE_TARGET_ALPINE_VER="$LATEST_ALPINE"
STATE_TARGET_KERNEL_TAG="$LATEST_KERNEL_TAG"
STATE_TARGET_KERNEL_VER="$LATEST_KERNEL"
write_state "running"

###############################################################################
# STEP 3  VERSION ASSESSMENT
###############################################################################

LOCAL_ALPINE=$(local_alpine_ver_dir "$BOOT_MNT/apks/$ARCH")
LOCAL_KERNEL=""
LATEST_KERNEL_FILE_DATE=""
if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ] \
    || [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    LOCAL_KERNEL=$(local_kernel_ver_dir "$BOOT_MNT/boot")
fi
if [ "$SCRIPT_MODE_RESOLVED" = "domu" ]; then
    LOCAL_KERNEL=$(local_domu_modloop_ver_dir "$BOOT_MNT/boot")
    LATEST_KERNEL_FILE_DATE=$(gh_asset_mtime_compact "$LATEST_KERNEL_TAG" "modloop-$FLAVORS")
fi
info "Local : Alpine=${LOCAL_ALPINE:-none}  kernel=${LOCAL_KERNEL:-none}"
[ "$SCRIPT_MODE_RESOLVED" = "domu" ] \
    && info "modloop date: local=${LOCAL_KERNEL:-none}  github=${LATEST_KERNEL_FILE_DATE:-none}"

NEED_ALPINE=0 ; NEED_KERNEL=0 ; NEED_DOMU_KERNEL=0 ; NEED_DOMU_APKS=0
HAS_DOMU_KERNEL_DIR=0
HAS_VM_BASE=0

[ -d "/opt/vm/base" ] && HAS_VM_BASE=1
for _dir in $DOMU_KERNEL_DIRS; do
    if [ -d "$_dir" ]; then
        HAS_DOMU_KERNEL_DIR=1
        break
    fi
done

[ "$LOCAL_ALPINE" != "$LATEST_ALPINE" ] && NEED_ALPINE=1

EXPECTED_KERNEL_APK=$(kernel_to_apk_version "$LATEST_KERNEL")
LOCAL_BOOT_KERNEL_APK=$(apk_pkg_version "$BOOT_MNT/apks/$ARCH" "linux-$FLAVORS")
if [ -z "$LOCAL_BOOT_KERNEL_APK" ]; then
    warn "  missing: boot linux-$FLAVORS APK -> NEED_ALPINE=1"
    NEED_ALPINE=1
elif [ "$LOCAL_BOOT_KERNEL_APK" != "$EXPECTED_KERNEL_APK" ]; then
    warn "  stale: boot linux-$FLAVORS APK=$LOCAL_BOOT_KERNEL_APK expected=$EXPECTED_KERNEL_APK -> NEED_ALPINE=1"
    NEED_ALPINE=1
fi

case "$SCRIPT_MODE_RESOLVED" in
    dom0|dom0-vm|domu-kernel)
        [ "$LOCAL_KERNEL" != "$LATEST_KERNEL" ] && NEED_KERNEL=1
        ;;
    domu)
        # FAT copy dates and an old download cache do not identify kernel modules.
        DOMU_MODLOOP_SHA=$(gh_asset_sha256 "$LATEST_KERNEL_TAG" "modloop-$FLAVORS")
        case "$DOMU_MODLOOP_SHA" in ''|*[!a-f0-9]*) die "Missing release modloop digest" ;; esac
        [ "${#DOMU_MODLOOP_SHA}" = 64 ] || die "Invalid release modloop digest"
        sha256_check "$BOOT_MNT/boot/modloop-$FLAVORS" "$DOMU_MODLOOP_SHA" || NEED_KERNEL=1
        ;;
esac

if [ "$ROLE" = "dom0" ] && [ "$HAS_DOMU_KERNEL_DIR" = "1" ]; then
    LATEST_DOMU_KERNEL_TAG=$(gh_latest_tag "kernel-domU-")
    LATEST_DOMU_KERNEL=$(tag_kernel_ver "$LATEST_DOMU_KERNEL_TAG")

    for _dir in $DOMU_KERNEL_DIRS; do
        [ -d "$_dir" ] || continue
        _lk=$(local_kernel_ver_dir "$_dir")
        [ "$_lk" != "$LATEST_DOMU_KERNEL" ] && NEED_DOMU_KERNEL=1
    done
fi

if [ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ]; then
        LATEST_DOMU_ALPINE_TAG=$(gh_latest_tag "alpine-domU-")
        LATEST_DOMU_ALPINE=$(tag_alpine_ver "$LATEST_DOMU_ALPINE_TAG")
        LOCAL_DOMU_APKS=$(local_alpine_ver_dir "/opt/vm/base/apks/$ARCH")
        info "domU APKs: local=${LOCAL_DOMU_APKS:-none}  github=${LATEST_DOMU_ALPINE}"
        [ "$LOCAL_DOMU_APKS" != "$LATEST_DOMU_ALPINE" ] && NEED_DOMU_APKS=1

    if [ -z "${LATEST_DOMU_KERNEL:-}" ]; then
        LATEST_DOMU_KERNEL_TAG=$(gh_latest_tag "kernel-domU-")
        LATEST_DOMU_KERNEL=$(tag_kernel_ver "$LATEST_DOMU_KERNEL_TAG")
    fi
    EXPECTED_DOMU_KERNEL_APK=$(kernel_to_apk_version "$LATEST_DOMU_KERNEL")
    [ -n "$EXPECTED_DOMU_KERNEL_APK" ] || die "Missing target kernel for domU base APKs"
    BASE_DOMU_KERNEL_APK=$(apk_pkg_version "/opt/vm/base/apks/$ARCH" "linux-$FLAVORS")
    if [ "$BASE_DOMU_KERNEL_APK" != "$EXPECTED_DOMU_KERNEL_APK" ]; then
        warn "  stale: domU base linux-$FLAVORS APK=${BASE_DOMU_KERNEL_APK:-missing} expected=$EXPECTED_DOMU_KERNEL_APK -> NEED_DOMU_APKS=1"
        NEED_DOMU_APKS=1
    fi

    if [ -n "$LOCAL_DOMU_APKS" ] && [ "$LOCAL_ALPINE" != "$LOCAL_DOMU_APKS" ]; then
        warn "  version drift: BOOT_MNT Alpine=${LOCAL_ALPINE:-none} /opt/vm/base/apks Alpine=${LOCAL_DOMU_APKS:-none} -> NEED_DOMU_APKS=1"
        NEED_DOMU_APKS=1
    fi

    if [ -d "/opt/vm/base/boot" ] && [ -d "/var/lib/xen/boot/kernel" ]; then
        _base_kernel_manifest=$(managed_kernel_manifest "/opt/vm/base/boot" 0)
        _xen_kernel_manifest=$(managed_kernel_manifest "/var/lib/xen/boot/kernel" 0)
        if [ -n "$_base_kernel_manifest" ] && [ "$_base_kernel_manifest" != "$_xen_kernel_manifest" ]; then
            warn "  drift: /var/lib/xen/boot/kernel != /opt/vm/base/boot -> NEED_DOMU_KERNEL=1"
            NEED_DOMU_KERNEL=1
        fi
    fi

    if [ -d "/opt/vm/base/apks/$ARCH" ]; then
        _base_apk_manifest=$(managed_apk_manifest "/opt/vm/base/apks/$ARCH")
        for _mirror in "/opt/vm/base/cache" "/opt/vm/base/apkovl/cache"; do
            [ -d "$_mirror" ] || continue
            _mirror_apk_manifest=$(managed_apk_manifest "$_mirror")
            if [ -n "$_base_apk_manifest" ] && [ "$_base_apk_manifest" != "$_mirror_apk_manifest" ]; then
                warn "  drift: $_mirror != /opt/vm/base/apks/$ARCH -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            fi
            _mirror_ver=$(local_alpine_ver_dir "$_mirror")
            if [ -n "$_mirror_ver" ] && [ "$_mirror_ver" != "$LOCAL_DOMU_APKS" ]; then
                warn "  version drift: $_mirror Alpine=${_mirror_ver:-none} /opt/vm/base/apks Alpine=${LOCAL_DOMU_APKS:-none} -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            fi
        done
    fi

    if [ -d "/opt/vm/base/apkovl/apkovl" ] && [ -f "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" ]; then
        _apkovl_tree_manifest=$(apkovl_tree_manifest "/opt/vm/base/apkovl/apkovl")
        _apkovl_archive_manifest=$(apkovl_archive_manifest "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz")
        if [ -n "$_apkovl_tree_manifest" ] && [ "$_apkovl_tree_manifest" != "$_apkovl_archive_manifest" ]; then
            warn "  drift: /opt/vm/base/apkovl/ALPINE.apkovl.tar.gz != source tree -> NEED_DOMU_APKS=1"
            NEED_DOMU_APKS=1
        fi
    fi

    _db=$(find /media -maxdepth 1 -type d -name 'ALPINE-BOOT' 2>/dev/null | head -n1)
    if [ -n "$_db" ] && mountpoint -q "$_db" \
        && [ -f "/opt/vm/base/boot/modloop-$FLAVORS" ] \
        && [ -f "$_db/boot/modloop-$FLAVORS" ] \
        && ! sha256_match "/opt/vm/base/boot/modloop-$FLAVORS" "$_db/boot/modloop-$FLAVORS"; then
        warn "  drift: ALPINE-BOOT modloop != /opt/vm/base/boot/modloop-$FLAVORS -> NEED_DOMU_KERNEL=1"
        NEED_DOMU_KERNEL=1
    fi
    if [ -n "$_db" ] && mountpoint -q "$_db"; then
        _boot_domu_alpine=$(local_alpine_ver_dir "$_db/apks/$ARCH")
        if [ -n "$_boot_domu_alpine" ] && [ "$_boot_domu_alpine" != "$LOCAL_DOMU_APKS" ]; then
            warn "  version drift: ALPINE-BOOT Alpine=${_boot_domu_alpine:-none} /opt/vm/base/apks Alpine=${LOCAL_DOMU_APKS:-none} -> NEED_DOMU_APKS=1"
            NEED_DOMU_APKS=1
        fi
    fi
fi

if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; then
    DOMU_SYNC_EXPECTED_ALPINE_TAG=$(gh_latest_tag "alpine-domU-")
    DOMU_SYNC_EXPECTED_KERNEL_TAG=$(gh_latest_tag "kernel-domU-")
fi

###############################################################################
# STEP 3b  INTEGRITY CHECK (every managed file, every run)
###############################################################################

log "Integrity check"
if [ "$ROLE" = "dom0" ]; then
    cache_current_xen_assets "$LATEST_ALPINE_TAG" || die "Cannot prepare current Xen release assets"
fi

if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; then
    for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS"; do
        file_intact "$BOOT_MNT/boot/$_f" \
            "$DOWNLOAD_TMP/kernel-dom0/$_f" || {
            warn "  corrupt/missing: boot/$_f -> NEED_KERNEL=1"
            NEED_KERNEL=1
        }
    done
    for _pat in "config-*-$FLAVORS" "System.map-*-$FLAVORS"; do
        find "$BOOT_MNT/boot" -maxdepth 1 -name "$_pat" 2>/dev/null \
            | grep -q . || {
            warn "  missing: boot/$_pat -> NEED_KERNEL=1"
            NEED_KERNEL=1
        }
    done
    find "$BOOT_MNT/boot" -maxdepth 1 -name "xen*.gz" 2>/dev/null \
        | grep -q . || {
        warn "  missing: boot/xen*.gz -> NEED_ALPINE=1"
        NEED_ALPINE=1
    }
    for _xf in "$DOWNLOAD_TMP"/xen-xen*.gz "$DOWNLOAD_TMP"/xen-xen*.config; do
        [ -f "$_xf" ] || continue
        _name=$(basename "$_xf" | sed 's/^xen-//')
        file_intact "$BOOT_MNT/boot/$_name" "$_xf" || {
            warn "  corrupt: boot/$_name -> NEED_ALPINE=1"
            NEED_ALPINE=1
        }
    done
    apk_index_valid_for_repo "$BOOT_MNT/apks/$ARCH" || {
        warn "  invalid: $BOOT_MNT/apks/$ARCH APKINDEX unsigned/missing or does not cover APK files -> NEED_ALPINE=1"
        NEED_ALPINE=1
    }
    if [ "$ROLE" = "dom0" ] && [ "$HAS_DOMU_KERNEL_DIR" = "1" ]; then
        for _dir in $DOMU_KERNEL_DIRS; do
            [ -d "$_dir" ] || continue
            for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS"; do
                file_intact "$_dir/$_f" \
                    "$DOWNLOAD_TMP/kernel-domU/$_f" || {
                    warn "  corrupt/missing: $_dir/$_f -> NEED_DOMU_KERNEL=1"
                    NEED_DOMU_KERNEL=1
                }
            done
            for _pat in "config-*-$FLAVORS" "System.map-*-$FLAVORS"; do
                find "$_dir" -maxdepth 1 -name "$_pat" 2>/dev/null \
                    | grep -q . || {
                    warn "  missing: $_dir/$_pat -> NEED_DOMU_KERNEL=1"
                    NEED_DOMU_KERNEL=1
                    }
            done
        done
    fi
    if [ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ]; then
        _db=$(find /media -maxdepth 1 -type d -name 'ALPINE-BOOT' 2>/dev/null | head -n1)
        if [ -n "$_db" ] && mountpoint -q "$_db"; then
            file_intact "$_db/boot/modloop-$FLAVORS" \
                "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" || {
                warn "  corrupt/missing: ALPINE-BOOT/boot/modloop-$FLAVORS -> NEED_DOMU_KERNEL=1"
                NEED_DOMU_KERNEL=1
            }
        fi
        if [ -d "/opt/vm/base/apks/$ARCH" ]; then
            apk_index_valid_for_repo "/opt/vm/base/apks/$ARCH" || {
                warn "  invalid: /opt/vm/base APKINDEX unsigned/missing or does not cover APK files -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            }
            [ -f "/opt/vm/base/apks/.boot_repository" ] || {
                warn "  missing: /opt/vm/base/apks/.boot_repository -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            }
        fi
        if [ -d "/opt/vm/base/cache" ]; then
            apk_index_valid_for_repo "/opt/vm/base/cache" || {
                warn "  invalid: /opt/vm/base/cache APKINDEX unsigned/missing or does not cover APK files -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            }
        fi
        if [ -d "/opt/vm/base/apkovl/cache" ]; then
            apk_index_valid_for_repo "/opt/vm/base/apkovl/cache" || {
                warn "  invalid: /opt/vm/base/apkovl/cache APKINDEX unsigned/missing or does not cover APK files -> NEED_DOMU_APKS=1"
                NEED_DOMU_APKS=1
            }
        fi
        if [ -d "/opt/vm/base/apkovl" ] && [ ! -f "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" ]; then
            warn "  missing: /opt/vm/base/apkovl/ALPINE.apkovl.tar.gz -> NEED_DOMU_APKS=1"
            NEED_DOMU_APKS=1
        fi
        if [ -d "/opt/vm/base/boot" ]; then
            for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS"; do
                file_intact "/opt/vm/base/boot/$_f" \
                    "$DOWNLOAD_TMP/kernel-domU/$_f" || {
                    warn "  corrupt/missing: /opt/vm/base/boot/$_f -> NEED_DOMU_KERNEL=1"
                    NEED_DOMU_KERNEL=1
                }
            done
            file_intact "/opt/vm/base/boot/modloop-$FLAVORS" \
                "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" || {
                warn "  corrupt/missing: /opt/vm/base/boot/modloop-$FLAVORS -> NEED_DOMU_KERNEL=1"
                NEED_DOMU_KERNEL=1
            }
            for _pat in "config-*-$FLAVORS" "System.map-*-$FLAVORS"; do
                find "/opt/vm/base/boot" -maxdepth 1 -name "$_pat" 2>/dev/null \
                    | grep -q . || {
                    warn "  missing: /opt/vm/base/boot/$_pat -> NEED_DOMU_KERNEL=1"
                    NEED_DOMU_KERNEL=1
                }
            done
        fi
        if [ -d "/opt/vm/base/images" ] && [ ! -f "/opt/vm/base/images/modloop-boot.img" ]; then
            warn "  missing: /opt/vm/base/images/modloop-boot.img -> DDM_REBUILD_NEEDED=1"
            DDM_REBUILD_NEEDED=1
        fi
        if [ -f "/opt/vm/base/images/modloop-boot.img" ] \
            && ! ddm_image_current "/opt/vm/base/images/modloop-boot.img"; then
            warn "  drift: /opt/vm/base/images/modloop-boot.img content != /opt/vm/base -> DDM_REBUILD_NEEDED=1"
            DDM_REBUILD_NEEDED=1
        fi
        if [ -f "/var/lib/xen/images/modloop-boot.img" ] \
            && ! ddm_published_image_current "/var/lib/xen/images/modloop-boot.img"; then
            warn "  drift: /var/lib/xen/images/modloop-boot.img content != published domU boot image -> DDM_REBUILD_NEEDED=1"
            DDM_REBUILD_NEEDED=1
        fi
        if [ -f "/opt/vm/base/images/modloop-boot.img" ] \
            && [ ! -f "/var/lib/xen/images/modloop-boot.img" ]; then
            warn "  missing: /var/lib/xen/images/modloop-boot.img -> DDM_REBUILD_NEEDED=1"
            DDM_REBUILD_NEEDED=1
        fi
    fi
elif [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS"; do
        file_intact "$BOOT_MNT/boot/$_f" \
            "$DOWNLOAD_TMP/kernel-domU/$_f" || {
            warn "  corrupt/missing: boot/$_f -> NEED_KERNEL=1"
            NEED_KERNEL=1
        }
    done
    for _pat in "config-*-$FLAVORS" "System.map-*-$FLAVORS"; do
        find "$BOOT_MNT/boot" -maxdepth 1 -name "$_pat" 2>/dev/null \
            | grep -q . || {
            warn "  missing: boot/$_pat -> NEED_KERNEL=1"
            NEED_KERNEL=1
        }
    done
    apk_index_valid_for_repo "$BOOT_MNT/apks/$ARCH" || {
        warn "  invalid: $BOOT_MNT/apks/$ARCH APKINDEX unsigned/missing or does not cover APK files -> NEED_ALPINE=1"
        NEED_ALPINE=1
    }
else
    # Compare with the selected release, never with a cache from another kernel.
    sha256_check "$BOOT_MNT/boot/modloop-$FLAVORS" "$DOMU_MODLOOP_SHA" || {
        warn "  corrupt/missing: boot/modloop-$FLAVORS -> NEED_KERNEL=1"
        NEED_KERNEL=1
    }
    apk_index_valid_for_repo "$BOOT_MNT/apks/$ARCH" || {
        warn "  invalid: $BOOT_MNT/apks/$ARCH APKINDEX unsigned/missing or does not cover APK files -> NEED_ALPINE=1"
        NEED_ALPINE=1
    }
fi

if [ "$ROLE" = "dom0" ] && ! domu_sync_ready preflight; then
    die "Guest boot modloop not verified; refusing kernel deployment and automatic reboot"
fi

# .alpine-release  inline write, never triggers full update
if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; then
    if [ ! -f "$BOOT_MNT/.alpine-release" ] \
        || [ "$(cat "$BOOT_MNT/.alpine-release" 2>/dev/null)" != "${LOCAL_ALPINE:-$LATEST_ALPINE}" ]; then
        mount -o remount,rw "$BOOT_MNT" 2>/dev/null || true
        write_alpine_release "${LOCAL_ALPINE:-$LATEST_ALPINE}"
    fi
fi
if [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    if [ ! -f "$BOOT_MNT/.alpine-release" ] \
        || [ "$(cat "$BOOT_MNT/.alpine-release" 2>/dev/null)" != "${LOCAL_ALPINE:-$LATEST_ALPINE}" ]; then
        mount -o remount,rw "$BOOT_MNT" 2>/dev/null || true
        write_alpine_release "${LOCAL_ALPINE:-$LATEST_ALPINE}"
    fi
fi
if [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ] && [ -d "/opt/vm/base/apks" ]; then
    if [ ! -f "/opt/vm/base/apks/.alpine-release" ] \
        || [ "$(cat "/opt/vm/base/apks/.alpine-release" 2>/dev/null)" != "${LOCAL_ALPINE:-$LATEST_ALPINE}" ]; then
        printf '%s\n' "${LOCAL_ALPINE:-$LATEST_ALPINE}" > "/opt/vm/base/apks/.alpine-release"
        ok "/opt/vm/base/apks/.alpine-release written"
    fi
fi

# .boot_repository  inline touch
if [ ! -f "$BOOT_MNT/apks/.boot_repository" ]; then
    mount -o remount,rw "$BOOT_MNT" 2>/dev/null || true
    mkdir -p "$BOOT_MNT/apks"
    ebegin "Creating .boot_repository"
    touch "$BOOT_MNT/apks/.boot_repository" 2>/dev/null
    eend $?
fi

info "Needs: alpine=$NEED_ALPINE kernel=$NEED_KERNEL domu_kernel=$NEED_DOMU_KERNEL domu_apks=$NEED_DOMU_APKS ddm=$DDM_REBUILD_NEEDED"

if { [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; } \
    && [ -n "$LATEST_ALPINE_TAG" ]; then
    purge_old_xen_boot "$BOOT_MNT/boot" || die "Xen boot cleanup failed"
fi

if [ "$NEED_ALPINE" = "0" ] && [ "$NEED_KERNEL" = "0" ] \
   && [ "$NEED_DOMU_KERNEL" = "0" ] && [ "$NEED_DOMU_APKS" = "0" ] \
   && [ "$DDM_REBUILD_NEEDED" = "0" ]; then
    STATE_MESSAGE="up-to-date"
    write_state "ok"
    ok "System up to date - nothing to do"
    _SCRIPT_OK=1
    exit 0
fi


# Xen may export a shared boot image read-only. Its Dom0 owns deployment;
# the guest must not detach its modloop or attempt to make that disk writable.
if [ "$SCRIPT_MODE_RESOLVED" = "domu" ]; then
    _boot_source=$(awk -v m="$BOOT_MNT" '$2 == m { print $1; exit }' /proc/mounts)
    _boot_device=$(resolve_block_device "$_boot_source" 2>/dev/null || true)
    if [ -n "$_boot_device" ] && [ "$(cat "/sys/class/block/$(basename "$_boot_device")/ro" 2>/dev/null)" = "1" ]; then
        STATE_MESSAGE="shared-boot-awaiting-dom0"
        write_state "delegated"
        info "Shared read-only boot: deployment delegated to Dom0"
        exit 0
    fi
fi

###############################################################################
# STEP 4  UPDATE
###############################################################################

case "$SCRIPT_MODE_RESOLVED" in
    domu)
        [ "$NEED_KERNEL" = "1" ] && update_kernel_domu "$LATEST_KERNEL_TAG"
        [ "$NEED_ALPINE" = "1" ] && update_alpine "$ROLE" "$LATEST_ALPINE_TAG"
        ;;
    domu-kernel)
        [ "$NEED_KERNEL" = "1" ] && update_kernel_domu "$LATEST_KERNEL_TAG"
        [ "$NEED_ALPINE" = "1" ] && update_alpine "domU" "$LATEST_ALPINE_TAG"
        ;;
    dom0)
        [ "$NEED_DOMU_KERNEL" = "1" ] && [ -n "$LATEST_DOMU_KERNEL_TAG" ] && \
            update_kernel_domu "$LATEST_DOMU_KERNEL_TAG"
        [ "$NEED_ALPINE" = "1" ] && update_alpine "$ROLE" "$LATEST_ALPINE_TAG"
        [ "$NEED_KERNEL" = "1" ] && update_kernel_dom0 "$LATEST_KERNEL_TAG"
        ;;
    dom0-vm)
        [ "$NEED_DOMU_KERNEL" = "1" ] && [ -n "$LATEST_DOMU_KERNEL_TAG" ] && \
            update_kernel_domu "$LATEST_DOMU_KERNEL_TAG"
        [ "$NEED_DOMU_APKS" = "1" ] && [ -n "$LATEST_DOMU_ALPINE_TAG" ] && \
            update_domu_apks "$LATEST_DOMU_ALPINE_TAG"
        [ "$NEED_ALPINE" = "1" ] && update_alpine "$ROLE" "$LATEST_ALPINE_TAG"
        [ "$NEED_KERNEL" = "1" ] && update_kernel_dom0 "$LATEST_KERNEL_TAG"
        ;;
esac

if [ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ] && [ "$DDM_REBUILD_NEEDED" = "1" ]; then
    clean_base_vm_disk_image
    run_domu_ddm_boot_if_needed
fi

if [ "$SCRIPT_MODE_RESOLVED" = "domu" ]; then
    reattach_modloop "$BOOT_MNT"
    refresh_modloop_runtime "$BOOT_MNT"
fi

###############################################################################
# STEP 5  POST-DEPLOY VERIFICATION
###############################################################################

log "Post-deploy verification"
if [ "$ROLE" = "dom0" ] && ! domu_sync_ready; then
    die "Published guest modloop not verified after deployment; refusing success and automatic reboot"
fi
_errors=0

if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; then
    for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS"; do
        [ ! -f "$BOOT_MNT/boot/$_f" ] && \
            warn "MISSING: $BOOT_MNT/boot/$_f" && _errors=$(( _errors + 1 ))
    done
    find "$BOOT_MNT/boot" -maxdepth 1 -name "xen*.gz" 2>/dev/null | grep -q . \
        || { warn "MISSING: xen*.gz" ; _errors=$(( _errors + 1 )); }
elif [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    for _f in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS"; do
        if [ ! -f "$BOOT_MNT/boot/$_f" ]; then
            warn "MISSING: $BOOT_MNT/boot/$_f"
            _errors=$(( _errors + 1 ))
        elif [ -f "$DOWNLOAD_TMP/kernel-domU/$_f" ] \
            && ! sha256_match "$DOWNLOAD_TMP/kernel-domU/$_f" "$BOOT_MNT/boot/$_f"; then
            warn "STALE: $BOOT_MNT/boot/$_f"
            _errors=$(( _errors + 1 ))
        fi
    done
    for _name in "config-${LATEST_KERNEL}" "System.map-${LATEST_KERNEL}"; do
        if [ ! -f "$BOOT_MNT/boot/$_name" ]; then
            warn "MISSING: $BOOT_MNT/boot/$_name"
            _errors=$(( _errors + 1 ))
        elif [ -f "$DOWNLOAD_TMP/kernel-domU/$_name" ] \
            && ! sha256_match "$DOWNLOAD_TMP/kernel-domU/$_name" "$BOOT_MNT/boot/$_name"; then
            warn "STALE: $BOOT_MNT/boot/$_name"
            _errors=$(( _errors + 1 ))
        fi
    done
else
    if [ ! -f "$BOOT_MNT/boot/modloop-$FLAVORS" ]; then
        warn "MISSING: modloop-$FLAVORS"
        _errors=$(( _errors + 1 ))
    elif [ -f "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" ] \
        && ! sha256_match "$DOWNLOAD_TMP/kernel-domU/modloop-$FLAVORS" \
                          "$BOOT_MNT/boot/modloop-$FLAVORS"; then
        warn "STALE: $BOOT_MNT/boot/modloop-$FLAVORS"
        _errors=$(( _errors + 1 ))
    fi
    modloop_mounted_from "$BOOT_MNT/boot/modloop-$FLAVORS" || {
        warn "MISSING: /.modloop reattach from $BOOT_MNT/boot/modloop-$FLAVORS"
        _errors=$(( _errors + 1 ))
    }
    _kdir_found=0
    for _dir in $DOMU_KERNEL_DIRS; do
        [ -d "$_dir" ] && _kdir_found=1 && break
    done
    if [ "$_kdir_found" = "1" ]; then
        _ok=0
        for _dir in $DOMU_KERNEL_DIRS; do
            [ -f "$_dir/vmlinuz-$FLAVORS" ] && [ -f "$_dir/initramfs-$FLAVORS" ] \
                && _ok=1 && break
        done
        [ "$_ok" = "0" ] && \
            warn "MISSING: vmlinuz/initramfs in DOMU_KERNEL_DIRS" \
            && _errors=$(( _errors + 1 ))
    fi
fi

if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ] \
    || [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    [ ! -f "$BOOT_MNT/.alpine-release" ] && \
        warn "MISSING: .alpine-release" && _errors=$(( _errors + 1 ))
fi
[ ! -f "$BOOT_MNT/apks/$ARCH/APKINDEX.tar.gz" ] && \
    warn "MISSING: APKINDEX.tar.gz" && _errors=$(( _errors + 1 ))
[ ! -f "$BOOT_MNT/apks/.boot_repository" ] && \
    warn "MISSING: .boot_repository" && _errors=$(( _errors + 1 ))
if [ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ] && [ -d "/opt/vm/base/apks" ]; then
    [ ! -f "/opt/vm/base/apks/.alpine-release" ] && \
        warn "MISSING: /opt/vm/base/apks/.alpine-release" && _errors=$(( _errors + 1 ))
fi
[ "$ROLE" = "dom0" ] && [ "$HAS_DOMU_KERNEL_DIR" = "1" ] && [ -d "/var/lib/xen/boot/kernel" ] && {
    if [ -f "/var/lib/xen/boot/kernel/vmlinuz-$FLAVORS" ] \
        && [ -f "/var/lib/xen/boot/kernel/initramfs-$FLAVORS" ]; then
        ok "Verified: /var/lib/xen/boot/kernel"
    else
        warn "MISSING: /var/lib/xen/boot/kernel payload"
        _errors=$(( _errors + 1 ))
    fi
}
[ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ] && [ -d "/opt/vm/base/apkovl" ] \
    && [ ! -f "/opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" ] \
    && warn "MISSING: /opt/vm/base/apkovl/ALPINE.apkovl.tar.gz" \
    && _errors=$(( _errors + 1 ))
[ "$ROLE" = "dom0" ] && [ "$HAS_VM_BASE" = "1" ] && [ -d "/opt/vm/base/images" ] \
    && [ ! -f "/opt/vm/base/images/modloop-boot.img" ] \
    && warn "MISSING: /opt/vm/base/images/modloop-boot.img" \
    && _errors=$(( _errors + 1 ))

[ "$_errors" -gt 0 ] && die "Post-deploy: $_errors missing file(s)"
ok "Post-deploy verification passed"

restart_docker_services

###############################################################################
# STEP 6  APK UPGRADE + LBU COMMIT
###############################################################################

if [ "$SCRIPT_MODE_RESOLVED" != "domu" ] && [ "$SCRIPT_MODE_RESOLVED" != "domu-kernel" ] \
    && [ "$NEED_ALPINE" = "1" ]; then
    if preflight_apk_upgrade; then
        ebegin "APK upgrade"
        apk upgrade --no-network 2>/dev/null || apk upgrade || die "APK upgrade failed; reboot refused"
        eend $?
    else
        info "APK upgrade skipped  insufficient free space on /"
    fi
elif [ "$SCRIPT_MODE_RESOLVED" = "domu" ] || [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    info "APK upgrade skipped  domU profile"
else
    info "APK upgrade skipped  no APK payload changed"
fi

ensure_installed_apk_cache || die "Installed APK cache incomplete after update; reboot refused"

command -v lbu >/dev/null 2>&1 && {
    ebegin "LBU commit"
    lbu ci || die "LBU commit failed; reboot refused"
    eend $?
}

_SCRIPT_OK=1
STATE_MESSAGE="completed"
write_state "ok"

log "done  Alpine=${LATEST_ALPINE}  kernel=${LATEST_KERNEL}"

if [ "$SCRIPT_MODE_RESOLVED" = "dom0" ] || [ "$SCRIPT_MODE_RESOLVED" = "dom0-vm" ]; then
    if [ "$DOM0_KERNEL_ARTIFACT_CHANGED" = "1" ]; then
        if [ "${UPDATE_BOOT_AUTO_REBOOT:-1}" != "1" ]; then
            warn "Kernel artifacts changed on dom0  reboot skipped by UPDATE_BOOT_AUTO_REBOOT=0"
            exit 0
        fi
        domu_sync_ready || die "Guest boot modloop changed during update; automatic reboot refused"
        warn "Kernel artifacts changed on dom0  rebooting dom0"
        sync
        reboot
    fi
fi

if [ "$SCRIPT_MODE_RESOLVED" = "domu-kernel" ]; then
    if [ "$BAREMETAL_KERNEL_ARTIFACT_CHANGED" = "1" ]; then
        if [ "${UPDATE_BOOT_AUTO_REBOOT:-1}" != "1" ]; then
            warn "Kernel artifacts changed on baremetal domU profile  reboot skipped by UPDATE_BOOT_AUTO_REBOOT=0"
            exit 0
        fi
        warn "Kernel artifacts changed on baremetal domU profile  rebooting"
        sync
        reboot
    fi
fi
