#!/bin/bash
set -euo pipefail

native_dir="$(cd "$(dirname "$0")" && pwd -P)"
project_dir="$(dirname "$native_dir")"
cd "$project_dir"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/motorgraph-tests.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT

sdk="$(xcrun --sdk macosx --show-sdk-path)"
swiftc="$(xcrun --sdk macosx --find swiftc)"
flags=(-parse-as-library -sdk "$sdk" -target "$(uname -m)-apple-macosx14.0"
       -module-cache-path "$scratch/modules")
sources=()
for source in "$native_dir"/*.swift; do
    case "${source##*/}" in
        MotorgraphApp.swift|MotorgraphMain.swift) continue ;;
    esac
    sources+=("$source")
done

# Test the same internal Swift APIs as the app and CLI. Compile them only once.
"$swiftc" "${flags[@]}" -whole-module-optimization -enable-testing \
    -module-name MotorgraphCore -emit-library -static -emit-module \
    -emit-module-path "$scratch/MotorgraphCore.swiftmodule" \
    "${sources[@]}" -o "$scratch/libMotorgraphCore.a"

mkdir "$scratch/checks"
checks=(tests/native/*Checks.swift)
for check in "${checks[@]}"; do
    name="$(basename "$check" .swift)"
    fixture="$scratch/checks/$name.swift"
    printf '@testable import MotorgraphCore\n' > "$fixture"
    cat "$check" >> "$fixture"
    "$swiftc" "${flags[@]}" -I "$scratch" -L "$scratch" -lMotorgraphCore \
        -file-prefix-map "$scratch/checks=$project_dir/tests/native" "$fixture" -o "$scratch/$name"
    printf '\n%s\n' "$name"
    "$scratch/$name"
done
printf '\nПройдено наборов Swift: %s\n' "${#checks[@]}"
