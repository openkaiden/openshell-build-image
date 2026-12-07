#!/usr/bin/env bash
# Copyright (C) 2026 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

if [[ "$(uname -s)-$(uname -m)" != Darwin-arm64 ]]; then
    echo "Staging the VM runtime requires an Apple Silicon Mac" >&2
    exit 1
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$script_dir/../../.." && pwd)
source "$script_dir/pins.env"

output=${OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DIR:-"$repo/target/vm-runtime"}
downloads=${OPENSHELL_BUILD_IMAGE_VM_RUNTIME_DOWNLOAD_DIR:-"$repo/target/vm-runtime-downloads"}
krun_url="https://github.com/libkrun/libkrun/archive/refs/tags/v$LIBKRUN_VERSION.tar.gz"
fw_url="https://github.com/libkrun/libkrunfw/releases/download/v$LIBKRUNFW_VERSION/libkrunfw-prebuilt-aarch64.tgz"
kernel_url="https://github.com/libkrun/linux/releases/tag/v$LIBKRUNFW_VERSION-$KERNEL_VERSION"

build_key=$(cat "$script_dir/pins.env" "$script_dir/stage.sh" | shasum -a 256 | awk '{print $1}')
if [[ -f "$output/.build-key" && "$(cat "$output/.build-key")" == "$build_key" ]] &&
   (cd "$output" && shasum -a 256 --check --status bundle.sha256); then
    exit 0
fi

# The upstream Makefile uses lld to link its Linux guest init on macOS.
if ! command -v ld.lld >/dev/null; then
    export PATH="$(rustc --print target-libdir)/../bin/gcc-ld:$PATH"
fi
if ! command -v ld.lld >/dev/null || ! command -v xzcat >/dev/null; then
    echo "Building libkrun requires ld.lld and xzcat (brew install lld xz)" >&2
    exit 1
fi

work=$(mktemp -d /tmp/openshell-vm-runtime.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p "$downloads" "$output/notices"

fetch() {
    local url=$1 expected=$2 archive=$3
    if [[ -f "$archive" && "$(shasum -a 256 "$archive" | awk '{print $1}')" == "$expected" ]]; then
        return
    fi

    local download="$work/$(basename "$archive")"
    curl --fail --location --retry 3 --silent --show-error "$url" --output "$download"
    if [[ "$(shasum -a 256 "$download" | awk '{print $1}')" != "$expected" ]]; then
        echo "SHA-256 mismatch for $url" >&2
        exit 1
    fi
    mv -f "$download" "$archive"
}

krun_archive="$downloads/libkrun-v$LIBKRUN_VERSION.tar.gz"
fw_archive="$downloads/libkrunfw-prebuilt-aarch64-v$LIBKRUNFW_VERSION.tgz"
fetch "$krun_url" "$LIBKRUN_SHA256" "$krun_archive"
fetch "$fw_url" "$LIBKRUNFW_SHA256" "$fw_archive"
tar -xzf "$krun_archive" -C "$work"
tar -xzf "$fw_archive" -C "$work"

krun_source="$work/libkrun-$LIBKRUN_VERSION"
fw_source="$work/libkrunfw"
export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN_VERSION"
(
    # The upstream Makefile expects a native Cargo build under its own target/.
    unset CARGO_BUILD_TARGET RUSTFLAGS CARGO_ENCODED_RUSTFLAGS
    export CARGO_TARGET_DIR="$krun_source/target"
    # Building the whole workspace also builds standalone input and display
    # crates that require libclang. Select the library we actually bundle.
    make -C "$krun_source" 'FEATURE_FLAGS=--locked --package libkrun --features blk,net'
)
make -C "$fw_source" libkrunfw.5.dylib

krun="$krun_source/target/release/libkrun.dylib"
firmware="$fw_source/libkrunfw.5.dylib"
install_name_tool -id '@loader_path/libkrun.dylib' "$krun"
# libkrun's bare-name dlopen must match the install name of the preloaded file.
install_name_tool -id 'libkrunfw.5.dylib' "$firmware"
for library in "$krun" "$firmware"; do
    lipo "$library" -verify_arch arm64
    codesign --force --sign - "$library"
    codesign --verify --strict "$library"
    while read -r dependency _; do
        case "$dependency" in
            /System/Library/* | /usr/lib/*) ;;
            *) echo "Unexpected dependency in $library: $dependency" >&2; exit 1 ;;
        esac
    done < <(otool -L "$library" | tail -n +3)
done

staging=$(mktemp -d "$output/.staging.XXXXXXXX")
trap 'rm -rf "$work" "$staging"' EXIT
mkdir "$staging/notices"
cp "$krun" "$firmware" "$staging/"
cp "$krun_source/LICENSE" "$staging/notices/libkrun-LICENSE"
cp "$fw_source"/LICENSE-* "$staging/notices/"
cat > "$staging/notices/SOURCES.txt" <<EOF
libkrun v$LIBKRUN_VERSION
$krun_url
SHA-256 $LIBKRUN_SHA256

libkrunfw v$LIBKRUNFW_VERSION (ARM64 prebuilt kernel and build files)
$fw_url
SHA-256 $LIBKRUNFW_SHA256
Firmware source and ARM64 kernel configuration:
https://github.com/libkrun/libkrunfw/tree/v$LIBKRUNFW_VERSION
Linux $KERNEL_VERSION kernel source:
$kernel_url
https://github.com/libkrun/linux/archive/refs/tags/v$LIBKRUNFW_VERSION-$KERNEL_VERSION.tar.gz
EOF
(
    cd "$staging"
    shasum -a 256 libkrun.dylib libkrunfw.5.dylib notices/* > bundle.sha256
    printf '%s\n' "$build_key" > .build-key
)

# Renames stay on the output filesystem, so Cargo always reads complete files.
mv -f "$staging/libkrun.dylib" "$staging/libkrunfw.5.dylib" "$output/"
mv -f "$staging"/notices/* "$output/notices/"
mv -f "$staging/bundle.sha256" "$staging/.build-key" "$output/"
