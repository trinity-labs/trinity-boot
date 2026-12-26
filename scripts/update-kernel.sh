#!/bin/sh
# Keep the established LABS x86 workflow; ARM is an explicit build profile.
set -eu
base=$(CDPATH='' cd -- "$(dirname -- "$(readlink -f "$0")")" && pwd)
if [ "${1:-}" = "--arch" ]; then
    [ "${2:-}" = aarch64 ] || { echo 'Supported explicit architecture: aarch64' >&2; exit 2; }
    shift 2
    if [ "$#" -eq 1 ] && [ "$1" = prepare ]; then
        exec sh "$base/profiles/osc-r50/prepare.sh"
    fi
    exec python3 "$base/profiles/osc-r50/update.py" "$@"
fi
exec sh "$base/profiles/x86_64/update-kernel.sh" "$@"
