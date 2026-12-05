#!/bin/sh
# lib/alarmed.nu: the update-ready alarm is sent once per staged image. Run: sh tests/alarmed-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
home=$(mktemp -d --suffix -homun-alarmed); trap 'rm -rf "$home"' EXIT
f() { HOME="$home" nu -c "use $here/lib/alarmed.nu; alarmed fresh $1"; }
[ "$(f sha256:a)" = true ] || { echo "FAIL: first image not fresh"; exit 1; }
[ "$(f sha256:a)" = false ] || { echo "FAIL: same image alarmed twice"; exit 1; }
[ "$(f sha256:b)" = true ] || { echo "FAIL: new image not fresh"; exit 1; }
echo "ok   alarm once per image"
