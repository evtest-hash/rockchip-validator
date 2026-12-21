#!/usr/bin/env bash
# Exercise a staged Linux CLI from outside the checkout, without any USB device.
set -euo pipefail
exe=${1:?absolute path to rkval}
reference=${2:?directory with run.json and macos.md}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export RKVAL_TOOLS_DIR="$tmp/tools"
mkdir "$RKVAL_TOOLS_DIR"

"$exe" help > help.txt
grep -F 'rkval devices' help.txt
"$exe" report "$reference/run.json" > linux.md
diff -u "$reference/macos.md" linux.md

status=0
"$exe" devices 2> missing.txt || status=$?
test "$status" -eq 2
grep -F RockchipDDRTestUtilityCLI missing.txt

cat > "$RKVAL_TOOLS_DIR/RockchipDDRTestUtilityCLI" <<'FAKE'
#!/bin/sh
test "$*" = "--list --json" || exit 2
echo '{"devices":[{"deviceID":"001-1.1-2207-350A-NA","pid":"0x350A"}]}'
FAKE
chmod +x "$RKVAL_TOOLS_DIR/RockchipDDRTestUtilityCLI"
"$exe" devices --model AZ07 | grep -F '001-1.1-2207-350A-NA'
