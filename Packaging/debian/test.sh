#!/usr/bin/env bash
# Without arguments, exercise the service lifecycle against an isolated state.
# Pass a built .deb on Debian to also inspect its contents without installing it.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
scripts=$(cd "$(dirname "$0")" && pwd)
if [[ $# == 1 ]]; then
    dpkg-deb --raw-extract "$1" "$tmp/pkg"
    scripts="$tmp/pkg/DEBIAN"
    lib="$tmp/pkg/usr/lib/rockchip-validator"
    [[ $(dpkg-deb -f "$1" Package) == rockchip-validator ]]
    [[ $(dpkg-deb -f "$1" Version) == "$(cat "$lib/app.version")" ]]
    [[ -s "$lib/tools.version" && -x "$tmp/pkg/usr/bin/rkval" ]]
    for exe in ValidatorServer rkval RockchipDDRTestUtilityCLI rockchip-flash-tool-cli; do
        [[ -x "$lib/$exe" ]]
    done
    for file in t06_burnin.sh t07_suspend.sh t08_reboot.sh e05_burnin.sh; do
        test -s "$lib"/RockchipValidator_ValidationCore.*/payloads/"$file"
    done
    [[ -s "$tmp/pkg/usr/share/rockchip-validator/web/ValidatorWeb.wasm" ]]
    [[ -s "$tmp/pkg/usr/lib/udev/rules.d/71-rockchip-validator.rules" ]]
    units="$tmp/pkg/usr/lib/systemd/system"
    grep -Fxq AmbientCapabilities=CAP_NET_BIND_SERVICE "$units/rockchip-validator.service"
    grep -Fxq Wants=rockchip-validator-mdns.service "$units/rockchip-validator.service"
    grep -Fxq ExecStart=/usr/lib/rockchip-validator/publish-name "$units/rockchip-validator-mdns.service"
    [[ -x "$lib/publish-name" ]]
    for dep in avahi-daemon avahi-utils iproute2; do
        dpkg-deb -f "$1" Depends | tr ', ' '\n' | grep -Fxq "$dep"
    done
    grep -Fxq /etc/rockchip-validator/server.conf "$scripts/conffiles"
    conf="$tmp/pkg/etc/rockchip-validator/server.conf"
    grep -Fxq RKVAL_HOST=0.0.0.0 "$conf"
    grep -Fxq RKVAL_PORT=80 "$conf"
    grep -Fxq RKVAL_MDNS_NAME=rockchip-validator "$conf"
    [[ ! -e "$tmp/pkg/var/lib/rockchip-validator" ]]
fi

export DPKG_ROOT="$tmp/root"
state="$DPKG_ROOT/var/lib/rockchip-validator"
mkdir -p "$tmp/mock" "$state/.requests"
export PATH="$tmp/mock:$PATH"
printf '%s\n' '#!/bin/sh' 'exit "$SERVICE_STATUS"' > "$tmp/mock/systemctl"
printf '%s\n' '#!/bin/sh' 'echo "$*" >> "$DPKG_ROOT/actions"' > "$tmp/mock/deb-systemd-invoke"
chmod +x "$tmp/mock/"*
export SERVICE_STATUS=0
echo '{"status":"finished"}' > "$state/.requests/old.json"
receipt="$state/.requests/current.json"
for status in preparing running; do
    echo "{\"status\" : \"$status\"}" > "$receipt"
    for action in remove upgrade failed-upgrade; do
        if "$scripts/prerm" "$action" 2>"$tmp/error"; then
            echo "prerm accepted $action while $status" >&2
            exit 1
        fi
        grep -q 'Wait for the batch' "$tmp/error"
    done
done
SERVICE_STATUS=3 "$scripts/prerm" remove
[[ ! -e "$DPKG_ROOT/actions" ]]
echo '{"status":"interrupted"}' > "$receipt"
"$scripts/prerm" upgrade
[[ $(cat "$DPKG_ROOT/actions") == 'stop rockchip-validator.service' ]]
[[ -s "$receipt" ]]
echo "Debian packaging checks passed"
