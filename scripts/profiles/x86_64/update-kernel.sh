#!/bin/sh
# trinity-kernel-update.sh — TRINITY kernel+boot build/publish controller
#
# Runs only on TRINITY-LABS (dedicated kernel build and canary host).
# Detects upstream Alpine + kernel versions
# Builds XFS-patched kernels + ISO caches
# On the canary host, deploys the locally built dom0 kernel to XEN-BOOT and
# reboots. GitHub kernel releases are published only after the reboot validates.
#
# Local cache architecture:
#   /mnt/DATA-LABS/trinity-kernel/{dom0,domU}/backup-alpine/alpine-X.Y.Z/
#       iso/  boot/  apks/x86_64/
#   /mnt/DATA-LABS/trinity-kernel/{dom0,domU}/backup-kernel/X.Y.Z-0-lts/
#       vmlinuz-lts  initramfs-lts  modloop-lts  config-*  System.map-*
# Only the last complete local Alpine/kernel cache is kept; GitHub Releases are
# the long-term archive.
#
# GitHub Releases (trinity-labs/trinity-boot):
#   alpine-dom0-X.Y.Z   → APKs xen + xen files + alpine-release
#   alpine-domU-X.Y.Z   → APKs standard + alpine-release
#   kernel-dom0-X.Y.Z-0-lts → vmlinuz/initramfs/modloop/config/System.map + alpine-release
#   kernel-domU-X.Y.Z-0-lts → vmlinuz/initramfs/modloop/config/System.map + alpine-release
#   Existing release → silent skip
#
set -e

###############################################################################
# CONFIGURATION
###############################################################################

KERNEL_WORK_ROOT="${KERNEL_WORK_ROOT:-/mnt/DATA-LABS/trinity-kernel}"
BOOT_CACHE_ROOT="${BOOT_CACHE_ROOT:-$KERNEL_WORK_ROOT}"
BUILD_TMP_ROOT="${BUILD_TMP_ROOT:-$KERNEL_WORK_ROOT/work}"

DOM0_ALPINE_CACHE="${DOM0_ALPINE_CACHE:-$BOOT_CACHE_ROOT/dom0/backup-alpine}"
DOM0_KERNEL_CACHE="${DOM0_KERNEL_CACHE:-$BOOT_CACHE_ROOT/dom0/backup-kernel}"
DOM0_ISO_FLAVOR="xen"
DOM0_FEATURES="ata base nvme scsi usb xfs"
DOM0_EXTRA_PKGS="linux-firmware xfsprogs openssh nftables nftables-openrc"

DOMU_ALPINE_CACHE="${DOMU_ALPINE_CACHE:-$BOOT_CACHE_ROOT/domU/backup-alpine}"
DOMU_KERNEL_CACHE="${DOMU_KERNEL_CACHE:-$BOOT_CACHE_ROOT/domU/backup-kernel}"
DOMU_ISO_FLAVOR="standard"
DOMU_FEATURES="ata base nvme scsi usb virtio xfs"
DOMU_EXTRA_PKGS="xfsprogs nftables nftables-openrc openssh htop nano wget ca-certificates"

FLAVORS="lts"
ARCH="x86_64"
ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine"
ISO_MNT="${ISO_MNT:-$KERNEL_WORK_ROOT/trinity-iso-mnt}"
LOG_FILE="/var/log/trinity-kernel-update.log"

GH_REPO="trinity-labs/trinity-boot"
GH_SSH_KEY="/root/.ssh/id_ed25519_trinity_bot"
GH_TOKEN_FILE="/root/.config/gh/token"
DOM0_BUILD_MEM_MB="${DOM0_BUILD_MEM_MB:-6144}"
CANARY_HOST="${CANARY_HOST:-TRINITY-LABS}"
CANARY_STATE_DIR="${CANARY_STATE_DIR:-/var/lib/trinity/kernel-canary}"
CANARY_AUTO_REBOOT="${CANARY_AUTO_REBOOT:-1}"
VALIDATE_ONLY=0
case "${1:-}" in
    "") ;;
    --validate-only) VALIDATE_ONLY=1 ;;
    *) printf 'Usage: %s [--validate-only]\n' "$0" >&2; exit 2 ;;
esac

###############################################################################
# LOGGING
###############################################################################

_log_print() {
    local _color COLS PAD MSG
    _color="$1" ; shift
    COLS=$(tput cols 2>/dev/null || echo 80) ; PAD=$((COLS - 4))
    MSG="$*" ; [ ${#MSG} -gt $PAD ] && MSG=$(printf '%.*s...' $((PAD - 3)) "$MSG")
    printf " ${_color}*\033[0m %s\n" "$MSG" | tee -a "$LOG_FILE" >&2
}
ebegin() {
    local COLS PAD MSG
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
    local COLS PAD MSG
    COLS=$(tput cols 2>/dev/null || echo 80) ; PAD=$((COLS - 10))
    MSG=$(printf '%s ...' "$*")
    [ ${#MSG} -gt $PAD ] && MSG=$(printf '%.*s...' $((PAD - 3)) "$MSG")
    printf ' \033[1;32m*\033[0m %-*s' "$PAD" "$MSG" | tee -a "$LOG_FILE" >&2
    printf '\033[34;1m[\033[0m \033[32;1mok\033[0m \033[34;1m]\033[0m\n' | tee -a "$LOG_FILE" >&2
}
log()  { _log_print "\033[1;32m" "$*"; }
info() { _log_print "\033[1;32m" "$*"; }
warn() { _log_print "\033[1;33m" "$*"; }
die()  { _log_print "\033[1;31m" "FATAL: $*"; exit 1; }

apk_fetch_until_success() {
    local _attempt _status
    _attempt=1
    while :; do
        if apk fetch "$@" >>"$LOG_FILE" 2>&1; then
            return 0
        else
            _status=$?
        fi
        printf '%s APK fetch attempt %s failed (exit %s); retry in 30s\n' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_attempt" "$_status" \
            | tee -a "$LOG_FILE" >&2
        sleep 30 || return $?
        _attempt=$((_attempt + 1))
    done
}

lbu_ci() {
    command -v lbu >/dev/null 2>&1 || return 0
    ebegin "LBU commit"
    if lbu ci >/dev/null 2>&1; then
        eend 0
        return 0
    fi
    eend 1
    return 1
}

###############################################################################
# RESOURCE GUARDS
###############################################################################

is_dom0() {
    [ -f /proc/xen/capabilities ] && grep -q "control_d" /proc/xen/capabilities
}

ensure_dom0_build_memory() {
    local _cur _free _need
    is_dom0 || return 0
    command -v xl >/dev/null 2>&1 || return 0

    _cur=$(xl list Domain-0 2>/dev/null | awk 'NR == 2 { print $3 }')
    _free=$(xl info 2>/dev/null | awk '/^free_memory/ { print $3 }')
    [ -n "$_cur" ] && [ -n "$_free" ] || return 0
    [ "$_cur" -ge "$DOM0_BUILD_MEM_MB" ] && return 0

    _need=$(( DOM0_BUILD_MEM_MB - _cur + 256 ))
    [ "$_free" -ge "$_need" ] \
        || die "Not enough Xen free memory to grow dom0 for kernel build: current=${_cur}M target=${DOM0_BUILD_MEM_MB}M free=${_free}M"

    ebegin "Expanding dom0 memory to ${DOM0_BUILD_MEM_MB}M"
    xl mem-set Domain-0 "$DOM0_BUILD_MEM_MB" \
        || { eend 1; die "Cannot expand dom0 memory"; }
    sleep 5
    eend 0
}

###############################################################################
# TRAP
###############################################################################

# Lock before registering cleanup: a rejected second run must not unmount
# the first run's ISO. Never unlink this inode while a descriptor may hold it.
command -v flock >/dev/null 2>&1 || die "flock is required"
exec 9>/run/trinity-boot-update.flock
if ! flock -n 9; then
    warn "Another boot/kernel update is running; skipping"
    exit 75
fi

_cleanup() {
    local _exit_status=$?
    mountpoint -q "$ISO_MNT" 2>/dev/null && umount "$ISO_MNT" 2>/dev/null || true
    if [ "$_exit_status" -ne 0 ]; then
        warn "Kernel update failed (exit $_exit_status); see $LOG_FILE" || true
    fi
    return "$_exit_status"
}
trap _cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

###############################################################################
# SHA256 + FILE HELPERS
###############################################################################

sha256_file() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
sha256_match() {
    local _s _d
    _s=$(sha256_file "$1"); _d=$(sha256_file "$2")
    [ -n "$_s" ] && [ "$_s" = "$_d" ]
}
file_ok() { [ -s "$1" ]; }

ensure_rw_mount() {
    local _path _test
    _path="$1"
    [ -d "$_path" ] || die "Missing mount path: $_path"

    if mountpoint -q "$_path" 2>/dev/null; then
        mount -o remount,rw "$_path" 2>/dev/null \
            || die "Cannot remount $_path read-write"
    fi

    _test="$_path/.rw-test.$$"
    : > "$_test" 2>/dev/null \
        || die "$_path is not writable"
    rm -f "$_test" 2>/dev/null || true
}

copy_delete_before_write() {
    local _src _dst _parent
    _src="$1"
    _dst="$2"
    _parent=$(dirname "$_dst")
    [ -f "$_src" ] || die "Missing copy source: $_src"
    [ -n "$_parent" ] || die "Invalid copy target: $_dst"
    if [ -e "$_parent" ] && [ ! -d "$_parent" ]; then
        rm -rf "$_parent" 2>/dev/null || true
        [ ! -e "$_parent" ] || die "Cannot remove non-directory parent: $_parent"
    fi
    mkdir -p "$_parent" || die "Cannot create copy parent: $_parent"

    if [ -f "$_dst" ] && sha256_match "$_src" "$_dst"; then
        return 0
    fi

    if [ -e "$_dst" ]; then
        rm -rf "$_dst" 2>/dev/null || true
        [ ! -e "$_dst" ] || die "Cannot remove existing target before copy: $_dst"
    fi

    cp "$_src" "$_dst" || die "Copy failed: $_dst"
    sha256_match "$_src" "$_dst" || die "Copy verification failed: $_dst"
}

write_text_delete_before_write() {
    local _text _dst
    _text="$1"
    _dst="$2"

    if [ -f "$_dst" ] && [ "$(sed -n '1p' "$_dst")" = "$_text" ]; then
        return 0
    fi

    if [ -e "$_dst" ]; then
        rm -f "$_dst" 2>/dev/null || true
        [ ! -e "$_dst" ] || die "Cannot remove existing target before write: $_dst"
    fi

    printf '%s\n' "$_text" > "$_dst" || die "Cannot write $_dst"
}

managed_apk_manifest() {
    local _dir _f
    _dir="$1"
    [ -d "$_dir" ] || return 1

    find "$_dir" -maxdepth 1 -type f \( -name "*.apk" -o -name "APKINDEX*.tar.gz" \) 2>/dev/null \
        | sort | while IFS= read -r _f; do
            [ -f "$_f" ] || continue
            printf '%s  %s\n' "$(sha256_file "$_f")" "$(basename "$_f")"
        done
}

apk_index_signed() {
    local _dir
    _dir="$1"
    [ -f "$_dir/APKINDEX.tar.gz" ] || return 1
    tar -tzf "$_dir/APKINDEX.tar.gz" 2>/dev/null \
        | grep -q '^\.SIGN\.RSA\.alpine-devel@lists\.alpinelinux\.org-.*\.rsa\.pub$'
}

apk_index_matches_repo() {
    local _dir _idx_names _apk_names _apk _pkg _rc
    _dir="$1"
    [ -d "$_dir" ] || return 1
    [ -f "$_dir/APKINDEX.tar.gz" ] || return 1

    _idx_names=$(mktemp)
    _apk_names=$(mktemp)
    tar -xOzf "$_dir/APKINDEX.tar.gz" APKINDEX 2>/dev/null \
        | sed -n 's/^P://p' | sort -u > "$_idx_names" || {
            rm -f "$_idx_names" "$_apk_names"
            return 1
        }

    for _apk in "$_dir"/*.apk; do
        [ -f "$_apk" ] || continue
        _pkg=$(tar -xOzf "$_apk" .PKGINFO 2>/dev/null \
            | awk -F' = ' '$1 == "pkgname" { print $2; exit }')
        [ -n "$_pkg" ] || {
            rm -f "$_idx_names" "$_apk_names"
            return 1
        }
        printf '%s\n' "$_pkg"
    done | sort -u > "$_apk_names"

    comm -23 "$_apk_names" "$_idx_names" | grep -q . && _rc=1 || _rc=0
    rm -f "$_idx_names" "$_apk_names"
    return "$_rc"
}

has_apk_index() {
    local _dir
    _dir="$1"
    [ -d "$_dir" ] || return 1
    find "$_dir" -maxdepth 1 -type f -name "APKINDEX*.tar.gz" 2>/dev/null | grep -q .
}

dir_size_k() {
    local _dir
    _dir="$1"
    [ -e "$_dir" ] || { echo 0; return; }
    du -sk "$_dir" 2>/dev/null | awk '{print $1}'
}

fs_avail_k() {
    local _path
    _path="$1"
    df -k "$_path" 2>/dev/null | awk 'NR == 2 {print $4}'
}

ensure_repo_sync_space() {
    local _src _dst _src_k _dst_k _avail_k _need_k _margin_k
    _src="$1"
    _dst="$2"

    _src_k=$(dir_size_k "$_src")
    _dst_k=$(dir_size_k "$_dst")
    _avail_k=$(fs_avail_k "$(dirname "$_dst")")
    _margin_k=32768
    [ -n "$_avail_k" ] || die "Cannot determine free space for $_dst"

    if [ "$_src_k" -gt "$_dst_k" ]; then
        _need_k=$(( _src_k - _dst_k + _margin_k ))
    else
        _need_k=$_margin_k
    fi

    [ "$_avail_k" -ge "$_need_k" ] \
        || die "Not enough space to sync APK repo to $_dst: source=${_src_k}K current=${_dst_k}K free=${_avail_k}K required=${_need_k}K"
}

ensure_repo_full_space_after_empty() {
    local _src _dst _src_k _avail_k _margin_k _need_k
    _src="$1"
    _dst="$2"

    _src_k=$(dir_size_k "$_src")
    _avail_k=$(fs_avail_k "$(dirname "$_dst")")
    _margin_k=32768
    _need_k=$(( _src_k + _margin_k ))
    [ -n "$_avail_k" ] || die "Cannot determine free space for $_dst"
    [ "$_avail_k" -ge "$_need_k" ] \
        || die "Not enough space to sync APK repo to emptied $_dst: source=${_src_k}K free=${_avail_k}K required=${_need_k}K"
}

prune_apk_repo_extras() {
    local _src _dst _f _name
    _src="$1"
    _dst="$2"
    [ -d "$_src" ] && [ -d "$_dst" ] || return 0

    for _f in "$_dst"/*.apk "$_dst"/APKINDEX*.tar.gz; do
        [ -e "$_f" ] || continue
        _name=$(basename "$_f")
        [ -f "$_src/$_name" ] && continue
        rm -rf "$_f" 2>/dev/null || die "Cannot prune stale APK repo entry: $_f"
    done
}

apk_pkg_version() {
    local _dir _pkg _f _base _suffix
    _dir="$1"
    _pkg="$2"
    [ -d "$_dir" ] || { echo ""; return; }
    _f=$(find "$_dir" -maxdepth 1 -type f -name "${_pkg}-*.apk" 2>/dev/null \
        | sort -V | tail -n1)
    [ -n "$_f" ] || { echo ""; return; }
    _base=$(basename "$_f")
    _base=${_base%.apk}
    _suffix=${_base##*.}
    case "$_suffix" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
            _base=${_base%.*} ;;
    esac
    printf '%s\n' "${_base#${_pkg}-}"
}

sync_apk_repo_dir() {
    local _src _dst _stage _f
    _src="$1"
    _dst="$2"
    [ -d "$_src" ] || die "Missing APK source: $_src"
    has_apk_index "$_src" || die "Missing APKINDEX in $_src"
    apk_index_signed "$_src" || die "APKINDEX is not signed by Alpine in $_src"
    apk_index_matches_repo "$_src" || die "APKINDEX does not cover APK files in $_src"
    case "$_dst" in
        *.apk|*.tar.gz) die "Invalid APK repo destination: $_dst" ;;
    esac
    if [ -e "$_dst" ] && [ ! -d "$_dst" ]; then
        rm -rf "$_dst" 2>/dev/null || true
        [ ! -e "$_dst" ] || die "Cannot remove non-directory APK repo target: $_dst"
    fi

    mkdir -p "$_dst" || die "Cannot create APK repo directory: $_dst"
    if has_apk_index "$_dst" \
        && [ "$(managed_apk_manifest "$_src")" = "$(managed_apk_manifest "$_dst")" ]; then
        info "APK repo already in sync: $_dst"
        return 0
    fi
    case "$_dst" in
        /media/XEN-BOOT/apks/*)
            warn "Emptying XEN-BOOT APK repo before repair: $_dst"
            rm -rf "$_dst"/*.apk "$_dst"/APKINDEX*.tar.gz 2>/dev/null || true
            ensure_repo_full_space_after_empty "$_src" "$_dst"
            ;;
        *)
            ensure_repo_sync_space "$_src" "$_dst"
            ;;
    esac

    _stage="$BUILD_TMP_ROOT/.sync-$(basename "$_dst").$$"
    rm -rf "$_stage"
    mkdir -p "$_stage" || die "Cannot create APK repo staging: $_stage"
    for _f in "$_src"/*.apk "$_src"/APKINDEX*.tar.gz; do
        [ -f "$_f" ] || continue
        copy_delete_before_write "$_f" "$_stage/$(basename "$_f")"
    done
    has_apk_index "$_stage" || { rm -rf "$_stage"; die "Staged APK repo missing APKINDEX: $_stage"; }
    [ "$(managed_apk_manifest "$_src")" = "$(managed_apk_manifest "$_stage")" ] \
        || { rm -rf "$_stage"; die "Staged APK repo differs from source: $_stage"; }
    apk_index_signed "$_stage" \
        || { rm -rf "$_stage"; die "Staged APKINDEX is not signed by Alpine: $_stage"; }
    apk_index_matches_repo "$_stage" \
        || { rm -rf "$_stage"; die "Staged APKINDEX does not cover APK files: $_stage"; }

    for _f in "$_stage"/*.apk "$_stage"/APKINDEX*.tar.gz; do
        [ -f "$_f" ] || continue
        copy_delete_before_write "$_f" "$_dst/$(basename "$_f")"
    done
    prune_apk_repo_extras "$_stage" "$_dst"
    rm -rf "$_stage"
    [ "$(managed_apk_manifest "$_src")" = "$(managed_apk_manifest "$_dst")" ] \
        || die "APK repo sync verification failed: $_dst"
    apk_index_signed "$_dst" \
        || die "APKINDEX sync verification failed: not signed by Alpine: $_dst"
    apk_index_matches_repo "$_dst" \
        || die "APKINDEX sync verification failed: index does not cover APK files: $_dst"
}

ensure_cache_pkg_from_repo() {
    local _repo _cache _pkg _src
    _repo="$1"
    _cache="$2"
    _pkg="$3"
    [ -d "$_repo" ] || die "Missing APK repo: $_repo"
    mkdir -p "$_cache"
    _src=$(find "$_repo" -maxdepth 1 -type f -name "${_pkg}-*.apk" 2>/dev/null \
        | sort -V | tail -n1)
    [ -n "$_src" ] || die "Missing $_pkg APK in $_repo"
    copy_delete_before_write "$_src" "$_cache/$(basename "$_src")"
}

# Convert installed/index records once; avoid four external processes per APK.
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

sync_boot_apk_repositories() {
    local _adir _aver _src _boot_apks
    _adir="$1"
    _aver="$2"
    _src="$_adir/apks/$ARCH"
    _boot_apks="/media/XEN-BOOT/apks/$ARCH"

    ensure_installed_apk_cache || die "Installed APK cache incomplete; boot update refused"
    assert_apk_cache_separate "$_boot_apks" || die "Boot repository overlaps installed APK cache"

    rm -rf "/media/XEN-BOOT/apks/.sync-"* 2>/dev/null || true
    sync_apk_repo_dir "$_src" "$_boot_apks"
    write_text_delete_before_write "$_aver" "/media/XEN-BOOT/.alpine-release"
    mkdir -p "/media/XEN-BOOT/apks"
    touch "/media/XEN-BOOT/apks/.boot_repository"
}

read_alpine_release() {
    local _dir _f
    _dir="$1"
    for _f in \
        "$_dir/.alpine-release" \
        "$(dirname "$_dir")/.alpine-release"; do
        [ -f "$_f" ] || continue
        sed -n '1p' "$_f"
        return
    done
    echo ""
}

alpine_release_version() {
    local _release
    _release="$1"
    printf '%s\n' "$_release" \
        | sed -n 's/.*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p'
}

kernel_apk_ver_dir() {
    local _dir _f _pkg _rev _ver
    _dir="$1"
    [ -d "$_dir" ] || { echo ""; return; }
    _f=$(find "$_dir" -maxdepth 1 -type f -name "linux-$FLAVORS-*.apk" 2>/dev/null \
        | sort -V | tail -n1)
    [ -n "$_f" ] || { echo ""; return; }
    _pkg=${_f##*/linux-$FLAVORS-}
    _pkg=${_pkg%.apk}
    _rev=${_pkg##*-r}
    [ "$_rev" != "$_pkg" ] || _rev=0
    _ver=${_pkg%-r*}
    printf '%s-%s-%s\n' "$_ver" "$_rev" "$FLAVORS"
}

kernel_to_apk_version() {
    local _kver _pkgver
    _kver="$1"
    _pkgver=${_kver%-${FLAVORS}}
    case "$_pkgver" in
        *-r[0-9]*) printf '%s\n' "$_pkgver" ;;
        *-[0-9]*)  printf '%s-r%s\n' "${_pkgver%-*}" "${_pkgver##*-}" ;;
        *)         printf '%s\n' "$_pkgver" ;;
    esac
}

running_kernel_matches() {
    local _expected _running
    _expected="$1"
    _running=$(uname -r 2>/dev/null || true)
    [ "$_running" = "$_expected" ]
}

verify_boot_apk_coherence() {
    local _expected_alpine _expected_apks_dir _expected_kernel
    local _boot_apks _boot_rel _boot_ver _boot_linux _boot_manifest _expected_manifest
    _expected_alpine="$1"
    _expected_apks_dir="$2"
    _expected_kernel="$3"
    _boot_apks="/media/XEN-BOOT/apks/$ARCH"

    has_apk_index "$_boot_apks" || die "XEN-BOOT incoherent: missing APKINDEX in $_boot_apks"
    apk_index_signed "$_boot_apks" || die "XEN-BOOT incoherent: APKINDEX is not signed by Alpine in $_boot_apks"
    apk_index_matches_repo "$_boot_apks" \
        || die "XEN-BOOT incoherent: APKINDEX does not cover APK files in $_boot_apks"
    [ -f "/media/XEN-BOOT/.alpine-release" ] \
        || die "XEN-BOOT incoherent: missing /media/XEN-BOOT/.alpine-release"
    _boot_rel=$(sed -n '1p' "/media/XEN-BOOT/.alpine-release")
    _boot_ver=$(alpine_release_version "$_boot_rel")
    [ "$_boot_ver" = "$(alpine_release_version "$_expected_alpine")" ] \
        || die "XEN-BOOT incoherent: Alpine=$_boot_rel expected=$_expected_alpine"
    _boot_linux=$(apk_pkg_version "$_boot_apks" "linux-$FLAVORS")
    [ -n "$_boot_linux" ] || die "XEN-BOOT incoherent: missing linux-$FLAVORS APK in $_boot_apks"

    if [ -n "$_expected_apks_dir" ] && [ -d "$_expected_apks_dir" ]; then
        _boot_manifest=$(managed_apk_manifest "$_boot_apks")
        _expected_manifest=$(managed_apk_manifest "$_expected_apks_dir")
        [ "$_boot_manifest" = "$_expected_manifest" ] \
            || die "XEN-BOOT incoherent: $_boot_apks differs from $_expected_apks_dir"
    fi
}

boot_artifacts_match_cache() {
    local _kcache _boot _kver _name
    _kcache="$1"
    _boot="$2"
    _kver="$3"

    [ -d "$_boot/boot" ] || return 1
    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        file_ok "$_boot/boot/$_name" || return 1
        sha256_match "$_kcache/$_name" "$_boot/boot/$_name" || return 1
    done
}

boot_apks_match_cache() {
    local _boot_apks _expected_apks_dir _expected_alpine _expected_kernel
    local _boot_rel _boot_ver
    _boot_apks="$1"
    _expected_apks_dir="$2"
    _expected_alpine="$3"
    _expected_kernel="$4"

    has_apk_index "$_boot_apks" || return 1
    apk_index_signed "$_boot_apks" || return 1
    apk_index_matches_repo "$_boot_apks" || return 1
    [ "$(managed_apk_manifest "$_boot_apks")" = "$(managed_apk_manifest "$_expected_apks_dir")" ] || return 1
    [ -f "$(dirname "$(dirname "$_boot_apks")")/.alpine-release" ] || return 1
    _boot_rel=$(sed -n '1p' "$(dirname "$(dirname "$_boot_apks")")/.alpine-release")
    _boot_ver=$(alpine_release_version "$_boot_rel")
    [ "$_boot_ver" = "$(alpine_release_version "$_expected_alpine")" ] || return 1
}

boot_publish_complete() {
    local _boot _kcache _acache _kver _alpine_release
    _boot="$1"
    _kcache="$2"
    _acache="$3"
    _kver="$4"
    _alpine_release="$5"

    boot_artifacts_match_cache "$_kcache" "$_boot" "$_kver" || return 1
    xen_boot_artifacts_match_cache "$_acache/boot" "$_boot/boot" || return 1
    file_ok "$_boot/.alpine-release" || return 1
    sha256_match "$_acache/boot/.alpine-release" "$_boot/.alpine-release" || return 1
    boot_apks_match_cache "$_boot/apks/$ARCH" "$_acache/apks/$ARCH" "$_alpine_release" "$_kver" || return 1
}

diagnose_boot_publish() {
    local _boot _kcache _acache _kver _alpine_release _boot_apks _name _boot_rel _boot_ver _boot_linux
    _boot="$1"
    _kcache="$2"
    _acache="$3"
    _kver="$4"
    _alpine_release="$5"
    _boot_apks="$_boot/apks/$ARCH"

    [ -d "$_boot/boot" ] || warn "XEN-BOOT invalid: missing $_boot/boot"
    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        if ! file_ok "$_boot/boot/$_name"; then
            warn "XEN-BOOT incomplete: missing or empty boot/$_name"
        elif ! sha256_match "$_kcache/$_name" "$_boot/boot/$_name"; then
            warn "XEN-BOOT invalid: boot/$_name differs from kernel cache"
        fi
    done
    if ! xen_boot_artifacts_match_cache "$_acache/boot" "$_boot/boot"; then
        warn "XEN-BOOT invalid: Xen boot artifacts differ from Alpine ISO cache"
    fi

    if ! file_ok "$_boot/.alpine-release"; then
        warn "XEN-BOOT incomplete: missing .alpine-release"
    elif ! sha256_match "$_acache/boot/.alpine-release" "$_boot/.alpine-release"; then
        warn "XEN-BOOT invalid: .alpine-release differs from Alpine cache"
    fi

    if [ ! -d "$_boot_apks" ]; then
        warn "XEN-BOOT incomplete: missing $_boot_apks"
    else
        has_apk_index "$_boot_apks" || warn "XEN-BOOT incomplete: missing APKINDEX in $_boot_apks"
        apk_index_signed "$_boot_apks" || warn "XEN-BOOT invalid: APKINDEX is not signed by Alpine in $_boot_apks"
        apk_index_matches_repo "$_boot_apks" \
            || warn "XEN-BOOT invalid: APKINDEX does not cover APK files in $_boot_apks"
        if [ -f "$_boot/.alpine-release" ]; then
            _boot_rel=$(sed -n '1p' "$_boot/.alpine-release")
        else
            _boot_rel=""
        fi
        _boot_ver=$(alpine_release_version "$_boot_rel")
        [ "$_boot_ver" = "$(alpine_release_version "$_alpine_release")" ] \
            || warn "XEN-BOOT invalid: Alpine=$_boot_rel expected=$_alpine_release"
        _boot_linux=$(apk_pkg_version "$_boot_apks" "linux-$FLAVORS")
        [ -n "$_boot_linux" ] || warn "XEN-BOOT invalid: missing linux-$FLAVORS APK in $_boot_apks"
        [ "$(managed_apk_manifest "$_boot_apks")" = "$(managed_apk_manifest "$_acache/apks/$ARCH")" ] \
            || warn "XEN-BOOT invalid: APK repository differs from Alpine cache"
    fi
}

verify_boot_artifacts_coherence() {
    local _kcache _boot _kver _name
    _kcache="$1"
    _boot="$2"
    _kver="$3"

    [ -d "$_boot/boot" ] || die "XEN-BOOT incoherent: missing $_boot/boot"
    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        file_ok "$_boot/boot/$_name" \
            || die "XEN-BOOT incoherent: missing or empty $_boot/boot/$_name"
        sha256_match "$_kcache/$_name" "$_boot/boot/$_name" \
            || die "XEN-BOOT incoherent: $_boot/boot/$_name differs from $_kcache/$_name"
    done
}

xen_boot_artifacts_complete() {
    local _boot
    _boot="$1"
    [ -d "$_boot" ] || return 1
    find "$_boot" -maxdepth 1 -type f -name "xen*.gz" 2>/dev/null | grep -q . || return 1
    find "$_boot" -maxdepth 1 -type f -name "xen*.config" 2>/dev/null | grep -q . || return 1
}

xen_boot_artifacts_match_cache() {
    local _src_boot _dst_boot _src _dst _name
    _src_boot="$1"
    _dst_boot="$2"
    xen_boot_artifacts_complete "$_src_boot" || return 1
    [ -d "$_dst_boot" ] || return 1

    for _src in "$_src_boot"/xen*.gz "$_src_boot"/xen*.config; do
        [ -f "$_src" ] || continue
        _name=$(basename "$_src")
        sha256_match "$_src" "$_dst_boot/$_name" || return 1
    done

    for _dst in "$_dst_boot"/xen*.gz "$_dst_boot"/xen*.config; do
        [ -f "$_dst" ] || continue
        _name=$(basename "$_dst")
        [ -f "$_src_boot/$_name" ] || return 1
    done
}

sync_dom0_xen_boot_artifacts() {
    local _src_boot _dst_boot _src _dst _name
    _src_boot="$1"
    _dst_boot="$2"
    xen_boot_artifacts_complete "$_src_boot" \
        || die "Dom0 Alpine ISO cache missing Xen boot artifacts: $_src_boot"
    mkdir -p "$_dst_boot"

    for _src in "$_src_boot"/xen*.gz "$_src_boot"/xen*.config; do
        [ -f "$_src" ] || continue
        copy_delete_before_write "$_src" "$_dst_boot/$(basename "$_src")"
    done

    for _dst in "$_dst_boot"/xen*.gz "$_dst_boot"/xen*.config; do
        [ -f "$_dst" ] || continue
        _name=$(basename "$_dst")
        [ -f "$_src_boot/$_name" ] && continue
        rm -f "$_dst" 2>/dev/null || die "Cannot prune stale Xen boot artifact: $_dst"
        info "Pruned stale Xen boot artifact: $_dst"
    done
}

prune_old_boot_kernel_metadata() {
    local _boot _kver _f
    _boot="$1"
    _kver="$2"

    [ -d "$_boot/boot" ] || return 0
    for _f in "$_boot/boot"/config-*-"$FLAVORS" "$_boot/boot"/System.map-*-"$FLAVORS"; do
        [ -e "$_f" ] || continue
        case "$(basename "$_f")" in
            "config-${_kver}"|"System.map-${_kver}") continue ;;
        esac
        rm -f "$_f" 2>/dev/null || die "Cannot prune old boot metadata: $_f"
        info "Pruned old boot metadata: $_f"
    done
}

verify_ddm_coherence() {
    local _domu_kver _domu_alpine _expected_apk_kernel _kcache _acache _base
    local _name _base_manifest _expected_manifest _base_rel _base_ver _expected_rel _cache_linux _apks_linux
    _domu_kver="$1"
    _domu_alpine="$2"
    _expected_apk_kernel=$(kernel_to_apk_version "$_domu_kver")
    _kcache=$(kernel_dir "$DOMU_KERNEL_CACHE" "$_domu_kver")
    _acache=$(alpine_dir "$DOMU_ALPINE_CACHE" "$_domu_alpine")
    _base="/opt/vm/base"

    [ -d "$_base" ] || return 0
    kernel_cache_complete "$DOMU_KERNEL_CACHE" "$_domu_kver" \
        || die "DDM incoherent: domU kernel cache incomplete for $_domu_kver"
    alpine_cache_complete "$DOMU_ALPINE_CACHE" "$_domu_alpine" "$DOMU_ISO_FLAVOR" \
        || die "DDM incoherent: domU Alpine cache incomplete for $_domu_alpine"

    if [ -d "$_base/boot" ]; then
        for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                     "config-${_domu_kver}" "System.map-${_domu_kver}"; do
            file_ok "$_base/boot/$_name" \
                || die "DDM incoherent: missing $_base/boot/$_name"
            sha256_match "$_kcache/$_name" "$_base/boot/$_name" \
                || die "DDM incoherent: $_base/boot/$_name differs from $_kcache/$_name"
        done
    fi

    if [ -d "$_base/apks/$ARCH" ]; then
        _base_manifest=$(managed_apk_manifest "$_base/apks/$ARCH")
        _expected_manifest=$(managed_apk_manifest "$_acache/apks/$ARCH")
        [ "$_base_manifest" = "$_expected_manifest" ] \
            || die "DDM incoherent: $_base/apks/$ARCH differs from $_acache/apks/$ARCH"
        _base_rel=$(read_alpine_release "$_base/apks/$ARCH")
        _base_ver=$(alpine_release_version "$_base_rel")
        _expected_rel=$(sed -n '1p' "$_acache/boot/.alpine-release")
        [ "$_base_ver" = "$(alpine_release_version "$_expected_rel")" ] \
            || die "DDM incoherent: $_base/apks Alpine=$_base_rel expected=$_expected_rel"
    fi

    if [ -d "$_base/cache" ]; then
        has_apk_index "$_base/cache" || die "DDM incoherent: missing APKINDEX in $_base/cache"
        _cache_linux=$(apk_pkg_version "$_base/cache" "linux-$FLAVORS")
        _apks_linux=$(apk_pkg_version "$_acache/apks/$ARCH" "linux-$FLAVORS")
        [ -n "$_cache_linux" ] || die "DDM incoherent: missing linux-$FLAVORS APK in $_base/cache"
        [ "$_cache_linux" = "$_apks_linux" ] \
            || die "DDM incoherent: linux-$FLAVORS cache=$_cache_linux expected=$_apks_linux"
        [ "$_cache_linux" = "$_expected_apk_kernel" ] \
            || die "DDM incoherent: linux-$FLAVORS cache=$_cache_linux expected=$_expected_apk_kernel"
    fi

    if [ -d "$_base/apkovl/cache" ]; then
        has_apk_index "$_base/apkovl/cache" || die "DDM incoherent: missing APKINDEX in $_base/apkovl/cache"
        _cache_linux=$(apk_pkg_version "$_base/apkovl/cache" "linux-$FLAVORS")
        _apks_linux=$(apk_pkg_version "$_acache/apks/$ARCH" "linux-$FLAVORS")
        [ -n "$_cache_linux" ] || die "DDM incoherent: missing linux-$FLAVORS APK in $_base/apkovl/cache"
        [ "$_cache_linux" = "$_apks_linux" ] \
            || die "DDM incoherent: linux-$FLAVORS apkovl/cache=$_cache_linux expected=$_apks_linux"
        [ "$_cache_linux" = "$_expected_apk_kernel" ] \
            || die "DDM incoherent: linux-$FLAVORS apkovl/cache=$_cache_linux expected=$_expected_apk_kernel"
    fi

    [ -d "$_base/images" ] && file_ok "$_base/images/modloop-boot.img" \
        || [ ! -d "$_base/images" ] \
        || die "DDM incoherent: missing $_base/images/modloop-boot.img"

    [ -d "$_base/apkovl" ] && file_ok "$_base/apkovl/ALPINE.apkovl.tar.gz" \
        || [ ! -d "$_base/apkovl" ] \
        || die "DDM incoherent: missing $_base/apkovl/ALPINE.apkovl.tar.gz"
}

###############################################################################
# UPSTREAM DETECTION
###############################################################################

resolve_alpine_upstream() {
    local _flavor _yaml
    _flavor="$1"
    _yaml=$(wget -q -O- -T 30 \
        "${ALPINE_MIRROR}/latest-stable/releases/${ARCH}/latest-releases.yaml" \
        2>/dev/null)
    [ -n "$_yaml" ] || return 1
    UPSTREAM_ALPINE=$(printf '%s\n' "$_yaml" \
        | awk -v fl="alpine-${_flavor}" '
            /^- flavor:/ { in_block = ($3 == fl) }
            in_block && /^  version:/ { print $2; exit }')
    [ -n "$UPSTREAM_ALPINE" ] || UPSTREAM_ALPINE=$(printf '%s\n' "$_yaml" \
        | awk '/^  version:/ { print $2; exit }')
    [ -n "$UPSTREAM_ALPINE" ] || return 1
    BRANCH=$(printf '%s\n' "$UPSTREAM_ALPINE" | grep -oE '^[0-9]+\.[0-9]+')
    [ -n "$BRANCH" ] || return 1
}

latest_iso_sha256() {
    local _flavor _ver
    _flavor="$1"
    _ver="$2"
    wget -q -O- -T 30 \
        "${ALPINE_MIRROR}/latest-stable/releases/${ARCH}/alpine-${_flavor}-${_ver}-${ARCH}.iso.sha256" \
        2>/dev/null | awk '{print $1}'
}

resolve_kernel_upstream() {
    local _repo _pkg _kver _krev
    _repo="${ALPINE_MIRROR}/v${BRANCH}/main"
    _pkg=$(printf '%s\n' "$_repo" \
        | apk search --no-cache --no-progress \
            --repositories-file /dev/stdin "linux-${FLAVORS}" 2>/dev/null \
        | grep -E "^linux-${FLAVORS}-[0-9]" | sort -V | tail -n1)
    [ -n "$_pkg" ] || return 1
    _kver=$(printf '%s' "$_pkg" | sed "s/^linux-${FLAVORS}-//; s/-r[0-9]*$//")
    _krev=$(printf '%s' "$_pkg" | grep -oE 'r[0-9]+$' | tr -d 'r')
    [ -n "$_kver" ] || return 1
    [ -n "$_krev" ] || _krev=0
    UPSTREAM_KERNEL="${_kver}-${_krev}-${FLAVORS}"
}

###############################################################################
# CACHE HELPERS
###############################################################################

alpine_dir()      { echo "${1}/alpine-${2}"; }
alpine_iso_path() { echo "${1}/alpine-${2}/iso/alpine-${3}-${2}-${ARCH}.iso"; }

find_existing_alpine_iso() {
    local _flavor _ver _name _candidate
    _flavor="$1"
    _ver="$2"
    _name="alpine-${_flavor}-${_ver}-${ARCH}.iso"
    for _candidate in \
        "/media/XEN-DATA/var/cache/trinity-boot/dom0/backup-alpine/alpine-${_ver}/iso/$_name" \
        "/media/XEN-DATA/var/cache/trinity-boot/domU/backup-alpine/alpine-${_ver}/iso/$_name" \
        "/mnt/BCKP-TRINITY/kernel/dom0/backup-alpine/alpine-${_ver}/iso/$_name" \
        "/mnt/BCKP-TRINITY/kernel/domU/backup-alpine/alpine-${_ver}/iso/$_name"; do
        [ -f "$_candidate" ] || continue
        printf '%s\n' "$_candidate"
        return 0
    done
    return 1
}

cached_alpine_ver() {
    local _cache
    _cache="$1"
    find "$_cache" -mindepth 1 -maxdepth 1 -type d -name "alpine-*" 2>/dev/null \
        | grep -v '\.bak$' | sort -V | tail -n1 | sed 's|.*/alpine-||'
}

alpine_cache_complete() {
    local _cache _ver _flavor _dir
    _cache="$1" ; _ver="$2" ; _flavor="$3"
    _dir=$(alpine_dir "$_cache" "$_ver")
    [ -f "$(alpine_iso_path "$_cache" "$_ver" "$_flavor")" ] \
        && [ -d "$_dir/apks/$ARCH" ] \
        && [ -f "$_dir/apks/$ARCH/APKINDEX.tar.gz" ] \
        && [ -f "$_dir/boot/.alpine-release" ]
}

dom0_alpine_iso_cache_complete() {
    local _cache _ver _dir
    _cache="$1"
    _ver="$2"
    _dir=$(alpine_dir "$_cache" "$_ver")
    alpine_cache_complete "$_cache" "$_ver" "$DOM0_ISO_FLAVOR" \
        && xen_boot_artifacts_complete "$_dir/boot" \
        && apk_index_signed "$_dir/apks/$ARCH" \
        && apk_index_matches_repo "$_dir/apks/$ARCH" \
        && [ -n "${UPSTREAM_KERNEL:-}" ] \
        && [ "$(kernel_apk_ver_dir "$_dir/apks/$ARCH")" = "$UPSTREAM_KERNEL" ]
}

kernel_module_apks_match() (
    _dir="$1"; _expected=$(kernel_to_apk_version "$2")
    for _apk in "$_dir"/*-"$FLAVORS"-[0-9]*.apk; do
        [ -f "$_apk" ] || continue
        _info=$(tar -xOzf "$_apk" .PKGINFO 2>/dev/null) || return 1
        [ -n "$_info" ] || return 1
        _dep=$(printf '%s\n' "$_info" | awk -F' = ' -v k="linux-$FLAVORS=" '$1 == "depend" && index($2,k)==1 {print substr($2,length(k)+1)}')
        [ -z "$_dep" ] || [ "$_dep" = "$_expected" ] || return 1
    done
)

assert_alpine_kernel_apk_matches() {
    local _adir _expected_kernel _expected_apk_kernel _apk_kernel
    _adir="$1"
    _expected_kernel="$2"
    _expected_apk_kernel=$(kernel_to_apk_version "$_expected_kernel")
    _apk_kernel=$(apk_pkg_version "$_adir/apks/$ARCH" "linux-$FLAVORS")
    [ -n "$_apk_kernel" ] \
        || die "Alpine cache incoherent: missing linux-$FLAVORS APK in $_adir/apks/$ARCH"
    [ "$_apk_kernel" = "$_expected_apk_kernel" ] \
        || die "Alpine cache incoherent: linux-$FLAVORS APK=$_apk_kernel expected=$_expected_apk_kernel"
    kernel_module_apks_match "$_adir/apks/$ARCH" "$_expected_kernel" \
        || die "Alpine cache incoherent: kernel module dependency mismatch"
}

apk_dir_has_packages() {
    local _dir _pkgs _pkg _f _base _tail _found
    _dir="$1"
    _pkgs="$2"

    for _pkg in $_pkgs; do
        _found=0
        for _f in "$_dir/${_pkg}-"*.apk; do
            [ -f "$_f" ] || continue
            _base=$(basename "$_f")
            _tail=${_base#${_pkg}-}
            case "$_tail" in
                [0-9]*) _found=1 ; break ;;
            esac
        done
        [ "$_found" = "1" ] || return 1
    done
    return 0
}

alpine_cache_has_packages() {
    local _adir _pkgs
    _adir="$1"
    _pkgs="$2"

    apk_dir_has_packages "$_adir/apks/$ARCH" "$_pkgs"
}

alpine_cache_without_firmware() {
    local _adir
    _adir="$1"

    ! find "$_adir/apks/$ARCH" -maxdepth 1 -type f -name "linux-firmware*.apk" 2>/dev/null \
        | grep -q .
}

prune_alpine_cache() {
    local _cache _keep_ver _dir
    _cache="$1" ; _keep_ver="$2"
    [ -d "$_cache" ] || return 0

    find "$_cache" -mindepth 1 -maxdepth 1 -type d -name "alpine-*" 2>/dev/null \
        | while IFS= read -r _dir; do
            [ "$(basename "$_dir")" = "alpine-${_keep_ver}" ] && continue
            rm -rf "$_dir"
            info "Pruned old Alpine cache: $_dir"
        done
}

refresh_alpine_apks_from_repo() {
    local _adir _branch _extra_pkgs _repo_main _repo_community _stage _target _f
    _adir="$1" ; _branch="$2" ; _extra_pkgs="$3"
    _repo_main="${ALPINE_MIRROR}/v${_branch}/main"
    _repo_community="${ALPINE_MIRROR}/v${_branch}/community"
    _stage="${_adir}/apks/.refresh-${ARCH}-$$"

    rm -rf "$_stage"
    mkdir -p "$_stage"

    ebegin "Refreshing APK repo from Alpine v${_branch}"
    wget -q -O "$_stage/APKINDEX.tar.gz" -T 60 \
        "${_repo_main}/${ARCH}/APKINDEX.tar.gz" \
        || { rm -rf "$_stage"; eend 1; die "Cannot fetch APKINDEX for v${_branch}"; }

    apk_fetch_until_success --recursive --update-cache \
        --arch "$ARCH" \
        --repository "$_repo_main" \
        --repository "$_repo_community" \
        --output "$_stage" \
        alpine-base $_extra_pkgs \
        || { rm -rf "$_stage"; eend 1; die "Cannot fetch latest Alpine APK set"; }

    apk_fetch_until_success --update-cache \
        --arch "$ARCH" \
        --repository "$_repo_main" \
        --repository "$_repo_community" \
        --output "$_stage" \
        "linux-$FLAVORS" \
        || { rm -rf "$_stage"; eend 1; die "Cannot fetch linux-$FLAVORS APK"; }

    apk_dir_has_packages "$_stage" "linux-$FLAVORS" || { rm -rf "$_stage"; eend 1; die "Refreshed linux-$FLAVORS APK missing"; }
    apk_dir_has_packages "$_stage" "alpine-release" || { rm -rf "$_stage"; eend 1; die "Refreshed alpine-release APK missing"; }
    apk_dir_has_packages "$_stage" "$_extra_pkgs" \
        || { rm -rf "$_stage"; eend 1; die "Refreshed APK repo missing required package"; }
    [ -f "$_stage/APKINDEX.tar.gz" ] || { rm -rf "$_stage"; eend 1; die "Refreshed APKINDEX missing"; }
    apk_index_signed "$_stage" \
        || { rm -rf "$_stage"; eend 1; die "Refreshed APKINDEX is not signed by Alpine"; }
    apk_index_matches_repo "$_stage" \
        || { rm -rf "$_stage"; eend 1; die "Refreshed APKINDEX does not cover refreshed APK set"; }

    _target="$_adir/apks/$ARCH"
    if has_apk_index "$_target" \
        && [ "$(managed_apk_manifest "$_stage")" = "$(managed_apk_manifest "$_target")" ]; then
        rm -rf "$_stage"
        eend 0
        info "Refreshed APK repo already installed: $_target"
        return 0
    fi

    for _f in "$_stage"/*.apk "$_stage"/APKINDEX*.tar.gz; do
        [ -f "$_f" ] || continue
        copy_delete_before_write "$_f" "$_target/$(basename "$_f")" \
            || { rm -rf "$_stage"; eend 1; die "Cannot install refreshed APK: $(basename "$_f")"; }
    done
    prune_apk_repo_extras "$_stage" "$_target"
    [ "$(managed_apk_manifest "$_stage")" = "$(managed_apk_manifest "$_target")" ] \
        || { rm -rf "$_stage"; eend 1; die "Refreshed APK install verification failed"; }
    rm -rf "$_stage"
    eend 0
}

refresh_dom0_linux_apk_from_repo() {
    local _adir _branch _repo_main _repo_community _stage _target _expected _got _f _pkg _packages
    _adir="$1"
    _branch="$2"
    _repo_main="${ALPINE_MIRROR}/v${_branch}/main"
    _repo_community="${ALPINE_MIRROR}/v${_branch}/community"
    _stage="${_adir}/apks/.refresh-dom0-linux-${ARCH}-$$"
    _target="$_adir/apks/$ARCH"
    _expected=$(kernel_to_apk_version "$UPSTREAM_KERNEL")

    rm -rf "$_stage"
    mkdir -p "$_stage"

    _packages="linux-$FLAVORS"
    for _f in "$_target"/*-"$FLAVORS"-[0-9]*.apk; do
        [ -f "$_f" ] || continue
        _pkg=$(tar -xOzf "$_f" .PKGINFO 2>/dev/null | awk -F' = ' '$1 == "pkgname" {print $2; exit}')
        case "$_pkg" in linux-"$FLAVORS") ;; *-"$FLAVORS") _packages="$_packages $_pkg" ;; *) die "Invalid kernel module package: $_f" ;; esac
    done
    ebegin "Refreshing dom0 linux-$FLAVORS APK from Alpine v${_branch}"
    apk_fetch_until_success --update-cache \
        --arch "$ARCH" \
        --repository "$_repo_main" \
        --repository "$_repo_community" \
        --output "$_stage" \
        $_packages \
        || { rm -rf "$_stage"; eend 1; die "Cannot fetch linux-$FLAVORS APK"; }

    _got=$(apk_pkg_version "$_stage" "linux-$FLAVORS")
    [ "$_got" = "$_expected" ] \
        || { rm -rf "$_stage"; eend 1; die "Fetched linux-$FLAVORS APK=$_got expected=$_expected"; }

    kernel_module_apks_match "$_stage" "$UPSTREAM_KERNEL" \
        || { rm -rf "$_stage"; eend 1; die "Fetched kernel modules do not match $UPSTREAM_KERNEL"; }
    for _pkg in $_packages; do
        rm -f "$_target"/"$_pkg"-[0-9]*.apk
    done
    for _f in "$_stage"/*.apk; do
        [ -f "$_f" ] || continue
        copy_delete_before_write "$_f" "$_target/$(basename "$_f")"
    done
    rm -rf "$_stage"

    wget -q -O "$_target/APKINDEX.tar.gz" -T 60 \
        "${_repo_main}/${ARCH}/APKINDEX.tar.gz" \
        || { eend 1; die "Cannot refresh official Alpine APKINDEX"; }
    apk_index_signed "$_target" \
        || { eend 1; die "Refreshed dom0 APKINDEX is not signed by Alpine"; }
    apk_index_matches_repo "$_target" \
        || { eend 1; die "Refreshed dom0 APKINDEX does not cover dom0 APK files"; }
    eend 0
}

kernel_dir() {
    local _cache _ver _canon _legacy
    _cache="$1" ; _ver="$2"
    _canon="${_cache}/${_ver}"
    [ -d "$_canon" ] && { echo "$_canon"; return; }
    _legacy=$(printf '%s' "$_ver" | sed 's/-0-/-/')
    [ -d "${_cache}/${_legacy}" ] && { echo "${_cache}/${_legacy}"; return; }
    echo "$_canon"
}

cached_kernel_ver() {
    local _raw
    _raw=$(find "$1" -mindepth 1 -maxdepth 1 -type d -name "*-${FLAVORS}" 2>/dev/null \
        | grep -v '\.bak$' | sort -V | tail -n1 | sed "s|.*/||")
    [ -n "$_raw" ] || { echo ""; return; }
    case "$_raw" in
        *-[0-9]*-${FLAVORS}) echo "$_raw" ;;
        *) printf '%s\n' "$_raw" | sed "s/-${FLAVORS}$/-0-${FLAVORS}/" ;;
    esac
}

kernel_cache_complete() {
    local _dir
    _dir=$(kernel_dir "$1" "$2")
    file_ok "$_dir/vmlinuz-$FLAVORS" \
        && file_ok "$_dir/initramfs-$FLAVORS" \
        && file_ok "$_dir/modloop-$FLAVORS" \
        && file_ok "$_dir/config-${2}" \
        && file_ok "$_dir/System.map-${2}"
}

prune_kernel_cache() {
    local _cache _keep_ver _keep_dir _dir
    _cache="$1" ; _keep_ver="$2"
    _keep_dir=$(kernel_dir "$_cache" "$_keep_ver")
    [ -d "$_cache" ] || return 0

    find "$_cache" -mindepth 1 -maxdepth 1 -type d \( -name "*-${FLAVORS}" -o -name "*.bak" \) 2>/dev/null \
        | while IFS= read -r _dir; do
            [ "$_dir" = "$_keep_dir" ] && continue
            rm -rf "$_dir"
            info "Pruned old kernel cache: $_dir"
        done
}

###############################################################################
# ALPINE CACHE BUILD
###############################################################################

update_alpine_cache() {
    local _cache _flavor _ver _branch _extra_pkgs _adir _final_iso _work _iso _sha _url _cached_iso
    _cache="$1" ; _flavor="$2" ; _ver="$3" ; _branch="$4" ; _extra_pkgs="$5"
    _adir=$(alpine_dir "$_cache" "$_ver")
    _final_iso=$(alpine_iso_path "$_cache" "$_ver" "$_flavor")

    if [ "$_flavor" = "$DOM0_ISO_FLAVOR" ]; then
        if dom0_alpine_iso_cache_complete "$_cache" "$_ver"; then
            ok "Alpine cache ${_flavor} v${_ver} already complete"
            return 0
        fi
    else
        if alpine_cache_complete "$_cache" "$_ver" "$_flavor" \
            && alpine_cache_has_packages "$_adir" "$_extra_pkgs" \
            && { [ "$_flavor" != "$DOMU_ISO_FLAVOR" ] || alpine_cache_without_firmware "$_adir"; } \
            && [ -n "${UPSTREAM_KERNEL:-}" ] \
            && [ "$(kernel_apk_ver_dir "$_adir/apks/$ARCH")" = "$UPSTREAM_KERNEL" ]; then
            ok "Alpine cache ${_flavor} v${_ver} already complete"
            return 0
        fi
    fi

    _work="${_cache}/.build-alpine-${_flavor}-${_ver}.$$"
    rm -rf "$_work"
    mkdir -p "$_work/iso" "$_work/boot" "$_work/apks/$ARCH"
    _iso="${_work}/iso/alpine-${_flavor}-${_ver}-${ARCH}.iso"

    if [ -f "$_final_iso" ]; then
        _sha=$(latest_iso_sha256 "$_flavor" "$_ver")
        if [ -n "$_sha" ] && [ "$(sha256_file "$_final_iso")" != "$_sha" ]; then
            warn "ISO SHA mismatch — re-download"
        else
            info "ISO cached: $_final_iso"
            copy_delete_before_write "$_final_iso" "$_iso"
        fi
    fi
    if [ ! -f "$_iso" ]; then
        _cached_iso=$(find_existing_alpine_iso "$_flavor" "$_ver" 2>/dev/null || true)
        if [ -n "$_cached_iso" ]; then
            _sha=$(latest_iso_sha256 "$_flavor" "$_ver")
            if [ -z "$_sha" ] || [ "$(sha256_file "$_cached_iso")" = "$_sha" ]; then
                info "ISO reused from local cache: $_cached_iso"
                copy_delete_before_write "$_cached_iso" "$_iso"
            else
                warn "Local ISO cache ignored: SHA mismatch: $_cached_iso"
            fi
        fi
    fi
    if [ ! -f "$_iso" ]; then
        _url="${ALPINE_MIRROR}/v${_branch}/releases/${ARCH}/alpine-${_flavor}-${_ver}-${ARCH}.iso"
        ebegin "Downloading ISO ${_flavor} ${_ver}"
        wget -q -O "${_iso}.tmp" -T 120 "$_url" \
            || { eend 1; die "ISO download failed"; }
        _sha=$(latest_iso_sha256 "$_flavor" "$_ver")
        if [ -n "$_sha" ]; then
            [ "$(sha256_file "${_iso}.tmp")" = "$_sha" ] \
                || { rm -f "${_iso}.tmp"; eend 1; die "ISO SHA invalid"; }
        fi
        mv "${_iso}.tmp" "$_iso"
        eend 0
    fi

    ebegin "Extracting ISO ${_flavor} ${_ver}"
    mount -o loop,ro "$_iso" "$ISO_MNT" || { eend 1; die "Mount failed"; }
    [ -d "$ISO_MNT/apks/$ARCH" ] || { umount "$ISO_MNT"; eend 1; die "apks/${ARCH} absent in ISO"; }
    cp -a "$ISO_MNT/boot/." "$_work/boot/"
    [ -f "$ISO_MNT/.alpine-release" ] \
        && copy_delete_before_write "$ISO_MNT/.alpine-release" "$_work/boot/.alpine-release" \
        || warn ".alpine-release not found at ISO root"
    cp -a "$ISO_MNT/apks/$ARCH/." "$_work/apks/$ARCH/"
    umount "$ISO_MNT"
    [ -f "$_work/boot/.alpine-release" ] || { eend 1; die "Cache missing .alpine-release"; }
    [ -f "$_work/apks/$ARCH/APKINDEX.tar.gz" ] || { eend 1; die "Cache missing APKINDEX"; }
    eend 0
    if [ "$_flavor" = "$DOM0_ISO_FLAVOR" ]; then
        xen_boot_artifacts_complete "$_work/boot" \
            || die "Dom0 ISO cache missing Xen boot artifacts"
        apk_index_signed "$_work/apks/$ARCH" \
            || die "Dom0 ISO cache APKINDEX is not signed by Alpine"
        apk_index_matches_repo "$_work/apks/$ARCH" \
            || die "Dom0 ISO cache APKINDEX does not cover ISO APK files"
        refresh_dom0_linux_apk_from_repo "$_work" "$_branch"
        assert_alpine_kernel_apk_matches "$_work" "$UPSTREAM_KERNEL"
    else
        refresh_alpine_apks_from_repo "$_work" "$_branch" "$_extra_pkgs"
        [ "$(kernel_apk_ver_dir "$_work/apks/$ARCH")" = "$UPSTREAM_KERNEL" ] \
            || die "Alpine staging incoherent: linux-$FLAVORS APK=$(kernel_apk_ver_dir "$_work/apks/$ARCH") expected=$UPSTREAM_KERNEL"
    fi

    rm -rf "${_adir}.bak" 2>/dev/null || true
    [ -d "$_adir" ] && mv "$_adir" "${_adir}.bak"
    mv "$_work" "$_adir" || { [ -d "${_adir}.bak" ] && mv "${_adir}.bak" "$_adir"; die "Cannot promote Alpine cache: $_adir"; }
    rm -rf "${_adir}.bak"
    alpine_cache_complete "$_cache" "$_ver" "$_flavor" || die "Promoted Alpine cache incomplete: $_adir"
    prune_alpine_cache "$_cache" "$_ver"
}

###############################################################################
# KERNEL CACHE BUILD (XFS-patched via update-kernel)
###############################################################################

# APK restores the RAM root before the persistent /usr/share bind mount.
# A package can therefore be registered while its visible data files are absent.
mkinitfs_files_ok() {
    local _root _files _file
    _root="${1:-}"
    [ -x "$_root/sbin/mkinitfs" ] || return 1
    [ -s "$_root/usr/share/mkinitfs/initramfs-init" ] || return 1
    _files=$(apk info -L mkinitfs 2>/dev/null) || return 1
    [ -n "$_files" ] || return 1
    printf '%s\n' "$_files" | sed '1d; /^$/d' | while IFS= read -r _file; do
        [ -e "$_root/$_file" ] || exit 1
    done
}

ensure_mkinitfs_ready() {
    local _root
    _root="${1:-}"
    mkinitfs_files_ok "$_root" && return 0
    warn "mkinitfs files missing or incomplete; repairing installed package"
    if apk info -e mkinitfs >/dev/null 2>&1; then
        apk fix --quiet mkinitfs >> "$LOG_FILE" 2>&1 \
            || die "Cannot repair mkinitfs; see $LOG_FILE"
    else
        apk add --quiet mkinitfs >> "$LOG_FILE" 2>&1 \
            || die "Cannot install mkinitfs; see $LOG_FILE"
    fi
    mkinitfs_files_ok "$_root" \
        || die "mkinitfs remains incomplete after repair; refusing kernel build"
    ok "mkinitfs files verified after repair"
}

run_kernel_build_logged() {
    local _build_log _build_rc
    _build_log="$1"; shift
    if "$@" > "$_build_log" 2>&1; then
        _build_rc=0
    else
        _build_rc=$?
    fi
    # Keep the child exit status: a tee pipeline would hide a failed build.
    cat "$_build_log" >> "$LOG_FILE" || return 1
    cat "$_build_log" >&2 || true
    return "$_build_rc"
}

build_kernel_cache() {
    local _cache _kver _features _pkgs _label _kdir _build_tmp _bsrc _build_log
    _cache="$1" ; _kver="$2" ; _features="$3" ; _pkgs="$4" ; _label="$5"
    _kdir=$(kernel_dir "$_cache" "$_kver")

    if kernel_cache_complete "$_cache" "$_kver"; then
        ok "Kernel cache ${_label} ${_kver} already complete"
        return 0
    fi

    mkdir -p "$_kdir"
    ensure_mkinitfs_ready
    command -v mksquashfs >/dev/null 2>&1 || apk add --quiet squashfs-tools
    command -v xz         >/dev/null 2>&1 || apk add --quiet xz

    mkdir -p "$BUILD_TMP_ROOT/tmp"
    export TMPDIR="$BUILD_TMP_ROOT/tmp"
    export MKSQUASHFS_OPTS="-b 1048576 -comp xz -Xdict-size 100%"
    _build_tmp="$BUILD_TMP_ROOT/trinity-build-${_label}-${_kver}"
    mkdir -p "$_build_tmp"

    ebegin "Building kernel ${_label} ${_kver}"
    mkdir -p /var/log/trinity-kernel-build
    _build_log="/var/log/trinity-kernel-build/${_label}-${_kver}-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
    run_kernel_build_logged "$_build_log" \
        /usr/sbin/update-kernel -a "$ARCH" -f "$FLAVORS" -F "$_features" -p "$_pkgs" -C xz "$_build_tmp" \
        || { eend 1; die "update-kernel failed; details: $_build_log"; }

    unset TMPDIR MKSQUASHFS_OPTS

    _bsrc=$(find "$_build_tmp" -maxdepth 2 -type f -name "vmlinuz-$FLAVORS" 2>/dev/null \
        | head -n1 | xargs -r dirname)
    [ -n "$_bsrc" ] || { eend 1; die "Build invalid: vmlinuz-$FLAVORS not found"; }

    copy_delete_before_write "$_bsrc/vmlinuz-$FLAVORS"   "$_kdir/vmlinuz-$FLAVORS"
    copy_delete_before_write "$_bsrc/initramfs-$FLAVORS" "$_kdir/initramfs-$FLAVORS"
    copy_delete_before_write "$_bsrc/modloop-$FLAVORS"   "$_kdir/modloop-$FLAVORS"
    [ -f "$_bsrc/config-${_kver}" ] \
        && copy_delete_before_write "$_bsrc/config-${_kver}" "$_kdir/config-${_kver}"
    [ -f "$_bsrc/System.map-${_kver}" ] \
        && copy_delete_before_write "$_bsrc/System.map-${_kver}" "$_kdir/System.map-${_kver}"

    kernel_cache_complete "$_cache" "$_kver" || { eend 1; die "Kernel cache incomplete: ${_label} ${_kver}"; }
    eend 0
    rm -rf "$_build_tmp"
    prune_kernel_cache "$_cache" "$_kver"
}

###############################################################################
# GITHUB RELEASES
###############################################################################

gh_release_exists() {
    GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
        gh release view "$1" --repo "$GH_REPO" >/dev/null 2>&1
}

gh_release_asset_list() {
    GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
        gh release view "$1" --repo "$GH_REPO" --json assets --jq '.assets[].name' 2>/dev/null \
        || true
}

gh_delete_asset() {
    local _tag _name
    _tag="$1" ; _name="$2"
    [ -n "$_name" ] || return 0
    ebegin "  delete stale asset $_name"
    GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
        gh release delete-asset "$_tag" "$_name" --repo "$GH_REPO" -y >/dev/null 2>&1
    _ret=$?
    eend $_ret
    [ $_ret -eq 0 ] || die "Delete asset failed: $_name"
}

gh_upload_asset() {
    local _tag _file _name _upload _tmpfile _ret _attempt
    _tag="$1" ; _file="$2" ; _name="$3"
    file_ok "$_file" || { warn "  skip empty: $_name"; return 0; }
    ebegin "  upload $_name ($(du -sh "$_file" | cut -f1))"
    _upload="$_file"
    _tmpfile=""
    case "$(basename "$_file")" in
        .*)
            mkdir -p "$BUILD_TMP_ROOT/tmp"
            _tmpfile="$BUILD_TMP_ROOT/tmp/${_name}"
            cp -f "$_file" "$_tmpfile"
            _upload="$_tmpfile"
            ;;
    esac
    # Capture failures explicitly: set -e otherwise exits before eend/die.
    _attempt=1
    while :; do
        if GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
            gh release upload "$_tag" "${_upload}#${_name}" \
                --repo "$GH_REPO" --clobber >>"$LOG_FILE" 2>&1; then
            _ret=0
            break
        else
            _ret=$?
        fi
        printf '\n%s Upload failed: tag=%s asset=%s attempt=%s/3 exit=%s\n' \
            "$(date -u +%FT%TZ)" "$_tag" "$_name" "$_attempt" "$_ret" >>"$LOG_FILE"
        [ "$_attempt" -lt 3 ] || break
        sleep 5
        _attempt=$((_attempt + 1))
    done
    [ -n "$_tmpfile" ] && rm -f "$_tmpfile" || true
    eend $_ret
    [ $_ret -eq 0 ] || die "Upload failed: $_name"
}

gh_upload_asset_if_needed() {
    local _tag _file _name _remote _digest _local_digest
    _tag="$1" ; _file="$2" ; _name="$3" ; _remote="$4"

    if grep -Fxq "$_name" "$_remote" 2>/dev/null; then
        case "$_name" in
            *.apk|APKINDEX.tar.gz|alpine-release|*.rsa.pub|config-*|System.map-*|vmlinuz-*|initramfs-*|modloop-*|xen*.gz|xen*.config)
                _digest=$(awk -F '\t' -v name="$_name" '$1 == name && $3 == "uploaded" { print $2; exit }' "${_remote}.digests" 2>/dev/null || true)
                _local_digest="sha256:$(sha256_file "$_file")"
                if [ "$_digest" = "$_local_digest" ] && [ "$_local_digest" != "sha256:" ]; then
                    info "  asset unchanged (SHA256): $_name — skip"
                else
                    gh_upload_asset "$_tag" "$_file" "$_name"
                fi
                ;;
            *)
                info "  asset present: $_name — skip"
                ;;
        esac
    else
        gh_upload_asset "$_tag" "$_file" "$_name"
    fi
}

gh_release_alpine() {
    local _role _ver _tag _acache _kcache _adir _kdir _f _expected _remote _name _exists
    _role="$1" ; _ver="$2"
    case "$_role" in
        dom0) _tag="alpine-dom0-${_ver}" ; _acache="$DOM0_ALPINE_CACHE" ; _kcache="$DOM0_KERNEL_CACHE" ;;
        domU) _tag="alpine-domU-${_ver}" ; _acache="$DOMU_ALPINE_CACHE" ; _kcache="$DOMU_KERNEL_CACHE" ;;
    esac
    _adir=$(alpine_dir "$_acache" "$_ver")
    _kdir=$(kernel_dir "$_kcache" "$(cached_kernel_ver "$_kcache")")

    file_ok "$_adir/apks/$ARCH/APKINDEX.tar.gz" || die "Missing APKINDEX in ${_role} cache"
    file_ok "$_adir/boot/.alpine-release"        || die "Missing .alpine-release in ${_role} cache"
    file_ok "$_kdir/modloop-$FLAVORS"            || die "Missing modloop in ${_role} kernel cache"
    _expected="$BUILD_TMP_ROOT/tmp/${_tag}.expected-assets.$$"
    _remote="$BUILD_TMP_ROOT/tmp/${_tag}.remote-assets.$$"
    rm -f "$_expected" "$_remote" "${_remote}.digests"
    mkdir -p "$BUILD_TMP_ROOT/tmp"
    {
        for _f in "$_adir/apks/$ARCH/APKINDEX.tar.gz" "$_adir/apks/$ARCH/"*.apk; do
            [ -f "$_f" ] && basename "$_f"
        done
        if [ "$_role" = "dom0" ]; then
            for _f in "$_adir/boot"/xen*.gz "$_adir/boot"/xen*.config; do
                [ -f "$_f" ] && basename "$_f"
            done
        fi
        printf '%s\n' "alpine-release"
        for _f in "$_kdir"/config-*-"$FLAVORS" "$_kdir"/System.map-*-"$FLAVORS"; do
            [ -f "$_f" ] && basename "$_f"
        done
        for _f in "$_kdir/vmlinuz-$FLAVORS" "$_kdir/initramfs-$FLAVORS" "$_kdir/modloop-$FLAVORS"; do
            [ -f "$_f" ] && basename "$_f"
        done
    } | sort -u > "$_expected"

    _exists=0
    if gh_release_exists "$_tag"; then
        _exists=1
        gh_release_asset_list "$_tag" | sort -u > "$_remote"
        # Fetch hashes once per release; absent hashes retain the upload fallback.
        if ! gh api "repos/$GH_REPO/releases/tags/$_tag" \
            --jq '.assets[] | [.name, (.digest // ""), .state] | @tsv' \
            > "${_remote}.digests" 2>>"$LOG_FILE"; then
            : > "${_remote}.digests"
        fi
        if cmp -s "$_expected" "$_remote"; then
            info "Release $_tag asset list up to date — checking critical metadata"
        else
            info "Release $_tag assets differ — reconciling"
        fi
    else
        ebegin "Creating release $_tag"
        GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
            gh release create "$_tag" --repo "$GH_REPO" \
                --title "Alpine ${_role} ${_ver}" \
                --notes "Alpine Linux ${_ver} — ${_role}
APK repository + XFS-patched kernel LTS
arch: ${ARCH}" \
            || { eend 1; rm -f "$_expected" "$_remote" "${_remote}.digests"; die "Release creation failed: $_tag"; }
        eend 0
        : > "$_remote"
    fi

    if [ "$_exists" = "1" ]; then
        while IFS= read -r _name; do
            [ -n "$_name" ] || continue
            grep -Fxq "$_name" "$_expected" || gh_delete_asset "$_tag" "$_name"
        done < "$_remote"
    fi

    for _f in "$_adir/apks/$ARCH/APKINDEX.tar.gz" "$_adir/apks/$ARCH/"*.apk; do
        [ -f "$_f" ] || continue
        gh_upload_asset_if_needed "$_tag" "$_f" "$(basename "$_f")" "$_remote"
    done

    if [ "$_role" = "dom0" ]; then
        for _f in "$_adir/boot"/xen*.gz "$_adir/boot"/xen*.config; do
            [ -f "$_f" ] || continue
            gh_upload_asset_if_needed "$_tag" "$_f" "$(basename "$_f")" "$_remote"
        done
    fi

    gh_upload_asset_if_needed "$_tag" "$_adir/boot/.alpine-release" "alpine-release" "$_remote"
    for _f in "$_kdir"/config-*-"$FLAVORS" "$_kdir"/System.map-*-"$FLAVORS"; do
        [ -f "$_f" ] || continue
        gh_upload_asset_if_needed "$_tag" "$_f" "$(basename "$_f")" "$_remote"
    done
    for _f in "$_kdir/vmlinuz-$FLAVORS" "$_kdir/initramfs-$FLAVORS" "$_kdir/modloop-$FLAVORS"; do
        [ -f "$_f" ] || continue
        gh_upload_asset_if_needed "$_tag" "$_f" "$(basename "$_f")" "$_remote"
    done

    ok "Release published: $_tag"
    rm -f "$_expected" "$_remote" "${_remote}.digests"
}

gh_release_kernel() {
    local _role _kver _tag _kcache _acache _feat _kdir _adir _f
    _role="$1" ; _kver="$2"
    case "$_role" in
        dom0) _tag="kernel-dom0-${_kver}" ; _kcache="$DOM0_KERNEL_CACHE" ; _acache="$DOM0_ALPINE_CACHE" ; _feat="$DOM0_FEATURES" ;;
        domU) _tag="kernel-domU-${_kver}" ; _kcache="$DOMU_KERNEL_CACHE" ; _acache="$DOMU_ALPINE_CACHE" ; _feat="$DOMU_FEATURES" ;;
    esac

    _kdir=$(kernel_dir "$_kcache" "$_kver")
    kernel_cache_complete "$_kcache" "$_kver" || die "${_role} kernel cache incomplete for $_kver"
    _adir=$(alpine_dir "$_acache" "$(cached_alpine_ver "$_acache")")

    if ! gh_release_exists "$_tag"; then
        ebegin "Creating release $_tag"
        GIT_SSH_COMMAND="ssh -i $GH_SSH_KEY -o StrictHostKeyChecking=no" \
            gh release create "$_tag" --repo "$GH_REPO" \
                --title "Kernel ${_role} LTS ${_kver}" \
                --notes "Alpine kernel LTS ${_kver} — ${_role}
features    : ${_feat}
arch        : ${ARCH}
compression : xz
validated_by: ${CANARY_HOST:-none}" \
            || { eend 1; die "Release creation failed: $_tag"; }
        eend 0
    fi

    for _f in \
        "$_kdir/vmlinuz-$FLAVORS" \
        "$_kdir/initramfs-$FLAVORS" \
        "$_kdir/modloop-$FLAVORS" \
        "$_kdir/config-${_kver}" \
        "$_kdir/System.map-${_kver}"; do
        [ -f "$_f" ] || continue
        gh_upload_asset "$_tag" "$_f" "$(basename "$_f")"
    done
    [ -f "$_adir/boot/.alpine-release" ] \
        && gh_upload_asset "$_tag" "$_adir/boot/.alpine-release" "alpine-release"

    ok "Release published: $_tag"
}

deploy_canary_dom0_boot() {
    local _kver _kdir _adir _boot _alpine_release _name _boot_id
    _kver="$1"
    _kdir=$(kernel_dir "$DOM0_KERNEL_CACHE" "$_kver")
    _adir=$(alpine_dir "$DOM0_ALPINE_CACHE" "$(cached_alpine_ver "$DOM0_ALPINE_CACHE")")
    _boot="/media/XEN-BOOT"

    [ "$(hostname 2>/dev/null || true)" = "$CANARY_HOST" ] \
        || die "Canary boot deploy requested on non-canary host"
    mountpoint -q "$_boot" || die "$_boot not mounted"
    kernel_cache_complete "$DOM0_KERNEL_CACHE" "$_kver" \
        || die "dom0 kernel cache incomplete for $_kver"
    file_ok "$_adir/boot/.alpine-release" \
        || die "dom0 Alpine cache incomplete: missing .alpine-release"
    _alpine_release=$(sed -n '1p' "$_adir/boot/.alpine-release")
    [ -n "$_alpine_release" ] || die "dom0 Alpine cache has empty .alpine-release"

    ensure_rw_mount "$_boot"
    mkdir -p "$_boot/boot"

    if boot_publish_complete "$_boot" "$_kdir" "$_adir" "$_kver" "$_alpine_release"; then
        ok "XEN-BOOT already coherent for $_kver"
        verify_boot_apk_coherence "$_alpine_release" "$_adir/apks/$ARCH" "$_kver"
        verify_ddm_coherence "$UPSTREAM_KERNEL" "$UPSTREAM_ALPINE"
        if running_kernel_matches "$_kver" \
            && grep -q '^BOOT_ID=.' "$CANARY_STATE_DIR/validated-kernel-${_kver}.txt" 2>/dev/null \
            && grep -Fxq "ALPINE_VER=$UPSTREAM_ALPINE" "$CANARY_STATE_DIR/validated-kernel-${_kver}.txt"; then
            ok "Canary already deployed and coherent: $_kver"
            return 0
        fi
    else
        diagnose_boot_publish "$_boot" "$_kdir" "$_adir" "$_kver" "$_alpine_release"
        warn "XEN-BOOT incomplete or incoherent for $_kver — repairing"
    fi

    sync_boot_apk_repositories "$_adir" "$_alpine_release"
    verify_boot_apk_coherence "$_alpine_release" "$_adir/apks/$ARCH" "$_kver"
    verify_ddm_coherence "$UPSTREAM_KERNEL" "$UPSTREAM_ALPINE"

    ebegin "Deploying canary dom0 boot $_kver"
    sync_dom0_xen_boot_artifacts "$_adir/boot" "$_boot/boot"
    copy_delete_before_write "$_kdir/vmlinuz-$FLAVORS" "$_boot/boot/vmlinuz-$FLAVORS"
    copy_delete_before_write "$_kdir/initramfs-$FLAVORS" "$_boot/boot/initramfs-$FLAVORS"
    copy_delete_before_write "$_kdir/modloop-$FLAVORS" "$_boot/boot/modloop-$FLAVORS"
    copy_delete_before_write "$_kdir/config-${_kver}" "$_boot/boot/config-${_kver}"
    copy_delete_before_write "$_kdir/System.map-${_kver}" "$_boot/boot/System.map-${_kver}"
    copy_delete_before_write "$_adir/boot/.alpine-release" "$_boot/.alpine-release"
    sync
    for _name in "vmlinuz-$FLAVORS" "initramfs-$FLAVORS" "modloop-$FLAVORS" \
                 "config-${_kver}" "System.map-${_kver}"; do
        sha256_match "$_kdir/$_name" "$_boot/boot/$_name" \
            || { eend 1; die "Canary boot deploy verification failed: $_name"; }
    done
    sha256_match "$_adir/boot/.alpine-release" "$_boot/.alpine-release" \
        || { eend 1; die "Canary boot deploy verification failed: .alpine-release"; }
    verify_boot_artifacts_coherence "$_kdir" "$_boot" "$_kver"
    xen_boot_artifacts_match_cache "$_adir/boot" "$_boot/boot" \
        || { eend 1; die "Canary Xen boot artifact verification failed"; }
    prune_old_boot_kernel_metadata "$_boot" "$_kver"
    eend 0

    _boot_id=$(cat /proc/sys/kernel/random/boot_id) || die "Cannot read canary boot ID"
    [ -n "$_boot_id" ] || die "Empty canary boot ID"
    mkdir -p "$CANARY_STATE_DIR"
    {
        printf 'STABLE_DOM0_TAG=kernel-dom0-%s\n' "$_kver"
        printf 'STABLE_DOMU_TAG=kernel-domU-%s\n' "$_kver"
        printf 'KVER=%s\n' "$_kver"
        printf 'ALPINE_VER=%s\n' "$UPSTREAM_ALPINE"
        printf 'GH_REPO=%s\n' "$GH_REPO"
        printf 'DOM0_KERNEL_CACHE=%s\n' "$DOM0_KERNEL_CACHE"
        printf 'DOMU_KERNEL_CACHE=%s\n' "$DOMU_KERNEL_CACHE"
        printf 'DOM0_ALPINE_CACHE=%s\n' "$DOM0_ALPINE_CACHE"
        printf 'DOMU_ALPINE_CACHE=%s\n' "$DOMU_ALPINE_CACHE"
        printf 'BOOT_ID_BEFORE=%s\n' "$_boot_id"
        printf 'CREATED_AT=%s\n' "$(date -u +%FT%TZ)"
    } > "$CANARY_STATE_DIR/pending.env"
    ok "Canary pending: kernel $_kver"

    ensure_installed_apk_cache || die "Installed APK cache incomplete; refusing canary reboot"
    lbu_ci || die "lbu ci failed; refusing canary reboot"
    verify_boot_artifacts_coherence "$_kdir" "$_boot" "$_kver"
    xen_boot_artifacts_match_cache "$_adir/boot" "$_boot/boot" \
        || die "XEN-BOOT incoherent: Xen boot artifacts differ from Alpine ISO cache"
    verify_boot_apk_coherence "$_alpine_release" "$_adir/apks/$ARCH" "$_kver"
    verify_ddm_coherence "$UPSTREAM_KERNEL" "$UPSTREAM_ALPINE"
    if [ "$CANARY_AUTO_REBOOT" = "1" ]; then
        ok "Rebooting canary for kernel $_kver"
        reboot
        exit 0
    fi
}

validate_canary_reboot_and_release() {
    local _state _kver _alpine_ver _boot_id _service _cache _adir
    _state="$CANARY_STATE_DIR/pending.env"
    [ -f "$_state" ] || return 1

    # shellcheck disable=SC1090
    . "$_state"
    _kver="${KVER:-}"
    _alpine_ver="${ALPINE_VER:-}"
    [ -n "$_kver" ] || die "Canary pending state missing KVER"
    [ -n "$_alpine_ver" ] || die "Canary pending state missing ALPINE_VER"

    if [ -n "${UPSTREAM_KERNEL:-}" ] && [ "$_kver" != "$UPSTREAM_KERNEL" ]; then
        warn "Discarding stale canary pending kernel $_kver; current upstream=$UPSTREAM_KERNEL"
        rm -f "$_state"
        return 1
    fi
    if [ -n "${UPSTREAM_ALPINE:-}" ] && [ "$_alpine_ver" != "$UPSTREAM_ALPINE" ]; then
        warn "Discarding stale canary pending Alpine $_alpine_ver; current upstream=$UPSTREAM_ALPINE"
        rm -f "$_state"
        return 1
    fi

    [ -n "${BOOT_ID_BEFORE:-}" ] || die "Canary pending state has no boot ID; validation refused"
    _boot_id=$(cat /proc/sys/kernel/random/boot_id) || die "Cannot read canary boot ID"
    [ -n "$_boot_id" ] || die "Empty canary boot ID"
    if [ "$BOOT_ID_BEFORE" = "$_boot_id" ]; then
        warn "Canary has not rebooted since deployment; publication refused"
        return 1
    fi

    if ! running_kernel_matches "$_kver"; then
        warn "Canary pending kernel $_kver not active yet; running=$(uname -r 2>/dev/null || true)"
        return 1
    fi

    for _service in networking sshd; do
        rc-service "$_service" status >/dev/null 2>&1 || die "Canary service unavailable: $_service"
    done
    xl info >/dev/null 2>&1 || die "Canary Xen unavailable"
    if dmesg | grep -Eiq 'kernel panic|Oops|BUG:'; then
        die "Canary kernel error detected"
    fi
    kernel_cache_complete "$DOM0_KERNEL_CACHE" "$_kver" \
        || die "Canary validation failed: dom0 kernel cache incomplete for $_kver"
    kernel_cache_complete "$DOMU_KERNEL_CACHE" "$_kver" \
        || die "Canary validation failed: domU kernel cache incomplete for $_kver"
    verify_boot_artifacts_coherence "$(kernel_dir "$DOM0_KERNEL_CACHE" "$_kver")" "/media/XEN-BOOT" "$_kver" || die "Canary boot verification failed"
    xen_boot_artifacts_match_cache "$(alpine_dir "$DOM0_ALPINE_CACHE" "$_alpine_ver")/boot" "/media/XEN-BOOT/boot" \
        || die "Canary validation failed: Xen boot artifacts differ from Alpine ISO cache"
    verify_ddm_coherence "$_kver" "$_alpine_ver" || die "Canary DDM verification failed"

    for _cache in "$DOM0_ALPINE_CACHE" "$DOMU_ALPINE_CACHE"; do
        _adir=$(alpine_dir "$_cache" "$_alpine_ver")
        assert_alpine_kernel_apk_matches "$_adir" "$_kver" || die "Canary Alpine/kernel mismatch"
        apk_index_matches_repo "$_adir/apks/$ARCH" || die "Canary APK index mismatch"
    done
    ensure_installed_apk_cache || die "Canary installed APK cache incomplete; publication refused"
    ok "Canary reboot validated: $_kver"
    gh_release_alpine "dom0" "$_alpine_ver" || die "Canary Alpine dom0 publication failed"
    gh_release_alpine "domU" "$_alpine_ver" || die "Canary Alpine domU publication failed"
    gh_release_kernel "dom0" "$_kver" || die "Canary kernel dom0 publication failed"
    gh_release_kernel "domU" "$_kver" || die "Canary kernel domU publication failed"
    {
        printf 'VALIDATED_AT=%s\n' "$(date -u +%FT%TZ)"
        printf 'HOST=%s\nKVER=%s\nALPINE_VER=%s\n' "$CANARY_HOST" "$_kver" "$_alpine_ver"
        printf 'BOOT_ID=%s\n' "$_boot_id"
    } > "$CANARY_STATE_DIR/validated-kernel-${_kver}.txt.tmp" || die "Cannot write canary receipt"
    mv "$CANARY_STATE_DIR/validated-kernel-${_kver}.txt.tmp" "$CANARY_STATE_DIR/validated-kernel-${_kver}.txt" || die "Cannot publish canary receipt"
    rm -f "$_state"
    ok "Canary release published after successful reboot: $_kver"
    return 0
}

###############################################################################
# PRECHECKS
###############################################################################

[ "$(id -u)" = "0" ]      || die "root required"
command -v wget >/dev/null 2>&1 || apk add --quiet wget
command -v gh   >/dev/null 2>&1 || apk add --quiet github-cli
[ -f "$GH_SSH_KEY" ]      || die "No SSH Key: $GH_SSH_KEY"
[ "$(hostname)" = "$CANARY_HOST" ] || die "Build/publish is restricted to $CANARY_HOST"
[ -f "$GH_TOKEN_FILE" ]   || die "No GitHub Token — API limit 60/hr"
export GH_TOKEN=$(cat "$GH_TOKEN_FILE")

ok "Github Token Loaded"

mkdir -p "$DOM0_ALPINE_CACHE" "$DOM0_KERNEL_CACHE" \
         "$DOMU_ALPINE_CACHE" "$DOMU_KERNEL_CACHE" \
         "$ISO_MNT" "$BUILD_TMP_ROOT/tmp"

###############################################################################
# STEP 1 — UPSTREAM VERSIONS
###############################################################################

log "TRINITY kernel+boot build/publish controller"

ebegin "Detecting Alpine upstream"
ensure_installed_apk_cache || die "Installed APK cache incomplete; update refused"

if [ -f "$CANARY_STATE_DIR/pending.env" ]; then
    validate_canary_reboot_and_release || die "Pending canary not validated; new build refused"
    lbu_ci || die "lbu ci failed after canary validation"
    exit 0
fi

if [ "$VALIDATE_ONLY" = 1 ]; then
    ok "No pending canary; no build requested"
    exit 0
fi

ebegin "Refreshing local APK indexes"
apk update >/dev/null || { eend 1; die "apk update failed"; }
eend 0

ensure_mkinitfs_ready
ensure_dom0_build_memory

UPSTREAM_ALPINE="" ; BRANCH=""
resolve_alpine_upstream "$DOM0_ISO_FLAVOR" || { eend 1; die "Alpine mirror unreachable"; }
[ -n "$UPSTREAM_ALPINE" ] || { eend 1; die "Alpine version not found"; }
[ -n "$BRANCH" ]          || { eend 1; die "Branch detection failed"; }
eend 0
info "Alpine upstream: v${UPSTREAM_ALPINE} (branch v${BRANCH})"

ebegin "Detecting kernel LTS upstream"
UPSTREAM_KERNEL=""
resolve_kernel_upstream || { eend 1; die "Cannot resolve linux-lts upstream"; }
[ -n "$UPSTREAM_KERNEL" ] || { eend 1; die "linux-lts version not found"; }
eend 0
info "Kernel upstream: ${UPSTREAM_KERNEL}"

###############################################################################
# STEP 2 — ALPINE CACHE dom0 + domU
###############################################################################

info "Alpine cache"

CACHED_DOM0_ALPINE=$(cached_alpine_ver "$DOM0_ALPINE_CACHE")
info "Alpine cache dom0: ${CACHED_DOM0_ALPINE:-none}"
if [ "$CACHED_DOM0_ALPINE" = "$UPSTREAM_ALPINE" ] \
    && ! kernel_module_apks_match "$(alpine_dir "$DOM0_ALPINE_CACHE" "$UPSTREAM_ALPINE")/apks/$ARCH" "$UPSTREAM_KERNEL"; then
    refresh_dom0_linux_apk_from_repo "$(alpine_dir "$DOM0_ALPINE_CACHE" "$UPSTREAM_ALPINE")" "$BRANCH"
fi
if [ "$CACHED_DOM0_ALPINE" = "$UPSTREAM_ALPINE" ] \
    && dom0_alpine_iso_cache_complete "$DOM0_ALPINE_CACHE" "$UPSTREAM_ALPINE"; then
    ok "Alpine cache dom0 v${UPSTREAM_ALPINE} up to date"
else
    update_alpine_cache "$DOM0_ALPINE_CACHE" "$DOM0_ISO_FLAVOR" "$UPSTREAM_ALPINE" "$BRANCH" "$DOM0_EXTRA_PKGS"
fi
assert_alpine_kernel_apk_matches "$(alpine_dir "$DOM0_ALPINE_CACHE" "$UPSTREAM_ALPINE")" "$UPSTREAM_KERNEL"

CACHED_DOMU_ALPINE=$(cached_alpine_ver "$DOMU_ALPINE_CACHE")
info "Alpine cache domU: ${CACHED_DOMU_ALPINE:-none}"
if [ "$CACHED_DOMU_ALPINE" = "$UPSTREAM_ALPINE" ] \
    && alpine_cache_complete "$DOMU_ALPINE_CACHE" "$UPSTREAM_ALPINE" "$DOMU_ISO_FLAVOR" \
    && alpine_cache_has_packages "$(alpine_dir "$DOMU_ALPINE_CACHE" "$UPSTREAM_ALPINE")" "$DOMU_EXTRA_PKGS" \
    && alpine_cache_without_firmware "$(alpine_dir "$DOMU_ALPINE_CACHE" "$UPSTREAM_ALPINE")" \
    && [ "$(kernel_apk_ver_dir "$(alpine_dir "$DOMU_ALPINE_CACHE" "$UPSTREAM_ALPINE")/apks/$ARCH")" = "$UPSTREAM_KERNEL" ]; then
    ok "Alpine cache domU v${UPSTREAM_ALPINE} up to date"
else
    update_alpine_cache "$DOMU_ALPINE_CACHE" "$DOMU_ISO_FLAVOR" "$UPSTREAM_ALPINE" "$BRANCH" "$DOMU_EXTRA_PKGS"
fi

assert_alpine_kernel_apk_matches "$(alpine_dir "$DOMU_ALPINE_CACHE" "$UPSTREAM_ALPINE")" "$UPSTREAM_KERNEL"

###############################################################################
# STEP 3 — KERNEL CACHE dom0 + domU (XFS-patched)
###############################################################################

info "Kernel cache"

CACHED_DOM0_KVER=$(cached_kernel_ver "$DOM0_KERNEL_CACHE")
info "Kernel cache dom0: ${CACHED_DOM0_KVER:-none}"
if [ "$CACHED_DOM0_KVER" = "$UPSTREAM_KERNEL" ] \
    && kernel_cache_complete "$DOM0_KERNEL_CACHE" "$UPSTREAM_KERNEL"; then
    ok "Kernel cache dom0 ${UPSTREAM_KERNEL} up to date"
else
    build_kernel_cache "$DOM0_KERNEL_CACHE" "$UPSTREAM_KERNEL" \
        "$DOM0_FEATURES" "$DOM0_EXTRA_PKGS" "dom0"
fi

CACHED_DOMU_KVER=$(cached_kernel_ver "$DOMU_KERNEL_CACHE")
info "Kernel cache domU: ${CACHED_DOMU_KVER:-none}"
if [ "$CACHED_DOMU_KVER" = "$UPSTREAM_KERNEL" ] \
    && kernel_cache_complete "$DOMU_KERNEL_CACHE" "$UPSTREAM_KERNEL"; then
    ok "Kernel cache domU ${UPSTREAM_KERNEL} up to date"
else
    build_kernel_cache "$DOMU_KERNEL_CACHE" "$UPSTREAM_KERNEL" \
        "$DOMU_FEATURES" "$DOMU_EXTRA_PKGS" "domU"
fi

###############################################################################
# STEP 4 — GITHUB RELEASES
###############################################################################

ok "TRINITY GitHub Releases"


deploy_canary_dom0_boot "$UPSTREAM_KERNEL"

ensure_installed_apk_cache || die "Installed APK cache incomplete"
        lbu_ci || die "lbu ci failed at end"
ok "Done Alpine=${UPSTREAM_ALPINE} kernel=${UPSTREAM_KERNEL}"
