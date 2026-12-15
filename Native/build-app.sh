#!/bin/bash
set -euo pipefail

native_dir="$(cd "$(dirname "$0")" && pwd -P)"
project_dir="$(dirname "$native_dir")"
app_name="Моторограф"
project_app="$project_dir/$app_name.app"
install_dir="$project_dir"
# iCloud attaches FinderInfo to package directories even after signing, which
# invalidates strict verification. Keep the actual bundle on the local volume.
case "$project_dir" in
    "$HOME/Library/Mobile Documents/"*|"$HOME/Library/CloudStorage/"*)
        install_dir="$HOME/Applications"
        mkdir -p "$install_dir"
        ;;
esac
target="$install_dir/$app_name.app"
if [[ "$target" != "$project_app" && ( -e "$project_app" || -L "$project_app" ) ]]; then
    if [[ ! -L "$project_app" || "$(readlink "$project_app")" != "$target" ]]; then
        echo "Файл в папке проекта уже существует: $project_app" >&2
        exit 1
    fi
fi
identifier="app.vaglogger.macos"
arch="$(uname -m)"
sdk="$(xcrun --sdk macosx --show-sdk-path)"

# Stage the bundle on the same volume as Finder's destination for an atomic install.
stage="$(mktemp -d "$install_dir/.vag-app-build.XXXXXXXX")"
scratch=""
zip_tmp=""
cleanup() {
    rm -rf -- "$stage"
    if [[ -n "$scratch" ]]; then rm -rf -- "$scratch"; fi
    if [[ -n "$zip_tmp" ]]; then rm -f -- "$zip_tmp"; fi
}
trap cleanup EXIT
scratch="$(mktemp -d "${TMPDIR:-/tmp}/vag-app-work.XXXXXXXX")"
bundle="$stage/$app_name.app"
contents="$bundle/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources" "$scratch/modules"

cp -X "$native_dir/Info.plist" "$contents/Info.plist"
/usr/bin/plutil -lint "$contents/Info.plist"
printf '%s\n' "$project_dir/logs" > "$resources/DefaultLogsPath.txt"
cp -X "$native_dir/Artwork/AppIcon.icns" "$resources/AppIcon.icns"
cp -X "$native_dir/dtc.tsv" "$project_dir/LICENSE" "$project_dir/THIRD_PARTY.md" "$resources/"
export CLANG_MODULE_CACHE_PATH="$scratch/modules"
xcrun --sdk macosx swiftc -O -parse-as-library -module-name Motorgraph \
    -sdk "$sdk" -target "$arch-apple-macosx14.0" -module-cache-path "$scratch/modules" \
    "$native_dir"/*.swift -o "$contents/MacOS/Motorgraph"

bundle_files() {
    (cd "$1" && find . ! -path './Contents/_CodeSignature' \
                        ! -path './Contents/_CodeSignature/CodeResources' -print | LC_ALL=C sort)
}
managed_bundle() {
    local path="$1"
    [[ -d "$path" && ! -L "$path" ]] &&
        [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$path/Contents/Info.plist")" == "$identifier" ]] &&
        /usr/bin/codesign --verify --deep --strict "$path" &&
        diff -q "$path/Contents/Resources/BuildFiles.txt" <(bundle_files "$path") >/dev/null
}
# The signed receipt describes this particular version, so a future build
# may add or remove resources without mistaking them for user files.
touch "$resources/BuildFiles.txt"
bundle_files "$bundle" > "$resources/BuildFiles.txt"
/usr/bin/codesign --force --sign - --identifier "$identifier" --timestamp=none "$bundle"
/usr/bin/codesign --verify --strict --verbose=2 "$bundle"
test -x "$contents/MacOS/Motorgraph"
test -s "$resources/AppIcon.icns"

if [[ -e "$target" || -L "$target" ]]; then
    # Only replace a previous intact build with the expected contents.
    # Preserve unrelated bundles and any user files added inside this one.
    if ! managed_bundle "$target"; then
        echo "В $target найден другой или изменённый пакет. Существующий файл сохранён." >&2
        exit 1
    fi
    publish=swap
else
    publish=create
fi

# RENAME_EXCL prevents overwriting a newly appearing bundle; RENAME_SWAP keeps
# the previous installation available until a complete signed build is ready.
xcrun --sdk macosx swift -sdk "$sdk" -module-cache-path "$scratch/modules" -e '
    import Darwin
    let args = CommandLine.arguments
    let flag = args[3] == "swap" ? RENAME_SWAP : RENAME_EXCL
    if renamex_np(args[1], args[2], UInt32(flag)) != 0 {
        perror("Установка приложения")
        exit(1)
    }
' "$bundle" "$target" "$publish"
/usr/bin/codesign --verify --deep --strict "$target"
if [[ "$target" != "$project_app" ]]; then
    if [[ ! -L "$project_app" ]]; then
        ln -s "$target" "$project_app"
    fi
    /usr/bin/codesign --verify --deep --strict "$project_app"
    # Keep the local log directory only in this Mac's installed copy.
    portable="$scratch/$app_name.app"
    /usr/bin/ditto --norsrc --noextattr "$target" "$portable"
    : > "$portable/Contents/Resources/DefaultLogsPath.txt"
    /usr/bin/codesign --force --sign - --identifier "$identifier" --timestamp=none "$portable"
    managed_bundle "$portable"
    zip_tmp="$(mktemp "$project_dir/.vag-archive.XXXXXXXX")"
    /usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$portable" "$zip_tmp"
    # Content-addressed names avoid overwriting an existing user archive.
    digest="$(/usr/bin/shasum -a 256 "$zip_tmp")"
    archive="$project_dir/$app_name-${digest:0:12}.zip"
    if [[ -e "$archive" || -L "$archive" ]]; then
        [[ ! -L "$archive" && -f "$archive" ]] && cmp -s "$zip_tmp" "$archive" || exit 1
    else
        mv -n "$zip_tmp" "$archive"
    fi
    printf 'Архив для переноса: %s\n' "$archive"
fi

printf 'Готово: %s\n' "$target"
