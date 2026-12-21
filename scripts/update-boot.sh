#!/bin/sh
set -eu
base=$(CDPATH='' cd -- "$(dirname -- "$(readlink -f "$0")")" && pwd)
case "$(uname -m)" in
    aarch64)
        [ "$#" -gt 0 ] || set -- check
        exec python3 "$base/profiles/osc-r50/update.py" "$@"
        ;;
    x86_64) exec sh "$base/profiles/x86_64/update-boot.sh" "$@" ;;
    *) echo 'Unsupported boot architecture' >&2; exit 1 ;;
esac
