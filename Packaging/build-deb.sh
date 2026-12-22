#!/usr/bin/env bash
# On Debian 13, after fetch-tools.sh, Web/build.sh and swift build -c release:
#   Packaging/build-deb.sh "$(swift build -c release --show-bin-path)" [version]
set -euo pipefail
export LC_ALL=C
umask 022

die() { echo "$*" >&2; exit 1; }
[[ $# -ge 1 && $# -le 2 ]] || die "Usage: $0 SWIFT_BIN_DIR [VERSION]"
bin=$1
version=${2:-0~local1}
dpkg --validate-version "$version"
arch=$(dpkg --print-architecture)
case "$arch" in
    arm64) machine=AArch64 ;;
    amd64) machine=X86-64 ;;
    *) die "Unsupported Debian architecture: $arch" ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd)
debian="$root/Packaging/debian"
vendor=${RKVAL_VENDOR_BIN:-$root/Vendor/bin}
web=${RKVAL_WEB_DIR:-$root/dist/web}
out=${RKVAL_OUTPUT_DIR:-$root/dist}
swift=${RKVAL_SWIFT_LIB_DIR:-}
swift=${swift%/}
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
stage="$tmp/pkg"
lib="$stage/usr/lib/rockchip-validator"
unit="$stage/usr/lib/systemd/system/rockchip-validator.service"
mkdir -p "$stage/DEBIAN" "$stage/usr/bin" "$lib" "$(dirname "$unit")" \
    "$stage/usr/lib/udev/rules.d" "$stage/usr/share/rockchip-validator/web" \
    "$stage/etc/rockchip-validator" "$out"

for tool in ValidatorServer rkval; do
    install -m755 "$bin/$tool" "$lib/$tool"
done
for tool in RockchipDDRTestUtilityCLI rockchip-flash-tool-cli; do
    install -m755 "$vendor/$tool" "$lib/$tool"
done
install -m644 "$vendor/tools.version" "$lib/tools.version"
printf '%s\n' "$version" > "$lib/app.version"

# SwiftPM looks for the original resource directory next to the executable.
bundle="$bin/RockchipValidator_ValidationCore.bundle"
[[ -d "$bundle" ]] || bundle="$bin/RockchipValidator_ValidationCore.resources"
for script in t06_burnin.sh t07_suspend.sh t08_reboot.sh e05_burnin.sh; do
    [[ -s "$bundle/payloads/$script" ]] || die "Missing payload: $bundle/payloads/$script"
done
cp -R "$bundle" "$lib/"
for file in index.html boot.mjs ValidatorWeb.wasm JavaScriptKit.mjs wasi/index.js; do
    [[ -s "$web/$file" ]] || die "Missing web resource: $web/$file"
done
cp -R "$web/." "$stage/usr/share/rockchip-validator/web/"
chmod -R a+rX,go-w "$lib" "$stage/usr/share"

install -m755 "$debian/rkval" "$stage/usr/bin/rkval"
install -m755 "$debian/publish-name" "$lib/publish-name"
install -m644 "$debian/rockchip-validator.service" "$unit"
install -m644 "$debian/rockchip-validator-mdns.service" "$(dirname "$unit")/"
install -m644 "$debian/71-rockchip-validator.rules" "$stage/usr/lib/udev/rules.d/"
install -m644 "$debian/server.conf" "$stage/etc/rockchip-validator/"
echo /etc/rockchip-validator/server.conf > "$stage/DEBIAN/conffiles"
for script in postinst prerm postrm; do
    install -m755 "$debian/$script" "$stage/DEBIAN/$script"
done

# Resolve native binaries on the target Debian architecture. Only package Swift
# runtime libraries actually used by dynamic builds, never the Swift toolchain.
needed() { readelf -d "$1" | awk -F '[][]' '/NEEDED/ { print $2 }'; }
touch "$tmp/ldd" "$tmp/needed"
for exe in ValidatorServer rkval RockchipDDRTestUtilityCLI rockchip-flash-tool-cli; do
    readelf -h "$lib/$exe" | grep -E "Machine:.*$machine" >/dev/null || die "Wrong architecture: $exe"
    needed "$lib/$exe" > "$tmp/direct"
    [[ -s "$tmp/direct" ]] || continue
    cat "$tmp/direct" >> "$tmp/needed"
    LD_LIBRARY_PATH="$swift" ldd "$lib/$exe" >> "$tmp/ldd"
done
if grep '=> not found' "$tmp/ldd" >&2; then
    die 'Missing runtime library. For dynamic Swift builds set RKVAL_SWIFT_LIB_DIR.'
fi
awk '$2 == "=>" && $3 ~ /^\// { print $1, $3 }' "$tmp/ldd" | sort -u > "$tmp/libs"
while read -r name path; do
    if [[ "$path" == */lib/swift/linux/* || ( -n "$swift" && "$path" == "$swift/"* ) ]]; then
        mkdir -p "$lib/swift"
        install -m644 "$path" "$lib/swift/$name"
        needed "$path" >> "$tmp/needed"
    fi
done < "$tmp/libs"
if [[ -d "$lib/swift" ]]; then
    printf '\n[Service]\nEnvironment=LD_LIBRARY_PATH=/usr/lib/rockchip-validator/swift\n' >> "$unit"
fi

# Declare direct dependencies of every packaged ELF. Debian supplies the rest.
printf '%s\n' adb adduser avahi-daemon avahi-utils ca-certificates gzip init-system-helpers \
    iproute2 systemd tar udev > "$tmp/deps"
while read -r name path; do
    [[ ! -f "$lib/swift/$name" ]] && grep -Fxq "$name" "$tmp/needed" || continue
    path=$(readlink -f "$path")
    owner=$(dpkg-query -S "$path" 2>/dev/null || dpkg-query -S "${path#/usr}") ||
        die "No Debian package owns $path"
    echo "${owner%%:*}" >> "$tmp/deps"
done < "$tmp/libs"

cat > "$stage/DEBIAN/control" <<CONTROL
Package: rockchip-validator
Version: $version
Architecture: $arch
Section: utils
Priority: optional
Maintainer: Rockchip Validator <evtest-hash@users.noreply.github.com>
Depends: $(sort -u "$tmp/deps" | paste -sd, - | sed 's/,/, /g')
Description: Rockchip DDR and eMMC validation service
CONTROL
dpkg-deb --root-owner-group -Zxz -z3 --build "$stage" "$out/rockchip-validator_${version}_${arch}.deb"
