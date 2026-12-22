#!/usr/bin/env bash
# Run with the Swift.org toolchain and its matching Wasm SDK.
# Additional arguments, e.g. --swift-sdks-path DIR -j 1, go to SwiftPM.
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/../dist/web"
sdk=${SWIFT_WASM_SDK:-swift-6.4.4-RELEASE_wasm}
args=(--swift-sdk "$sdk" -c release "$@")

swift build "${args[@]}" --product ValidatorWeb \
    -Xswiftc -static-stdlib -Xswiftc -Xclang-linker -Xswiftc -mexec-model=reactor \
    -Xlinker --export-if-defined=__main_argc_argv -Xlinker --strip-all
bin=$(swift build "${args[@]}" --show-bin-path)

# The browser must run without a CDN. Bundle the runtime from the same checkout as the Swift code.
kit=.build/checkouts/JavaScriptKit
shim=.build/browser_wasi_shim-0.4.2
if [[ ! -f "$shim.tgz" ]]; then
    curl -fsSL --retry 3 -o "$shim.tgz.part" \
        https://registry.npmjs.org/@bjorn3/browser_wasi_shim/-/browser_wasi_shim-0.4.2.tgz
    mv "$shim.tgz.part" "$shim.tgz"
fi
mkdir -p "$shim" "$out/wasi"
tar -xzf "$shim.tgz" --strip-components=1 -C "$shim"
cp "$bin/ValidatorWeb.wasm" index.html boot.mjs "$out/"
cp -R ../Sources/ValidatorServer/Public/. "$out/"
cp ../Packaging/AppIcon.png "$out/"
install -m 644 "$kit/Sources/JavaScriptKit/Runtime/index.mjs" "$out/JavaScriptKit.mjs"
install -m 644 "$kit/LICENSE" "$out/JavaScriptKit.LICENSE"
cp "$shim"/dist/*.js "$shim/LICENSE-MIT" "$out/wasi/"
