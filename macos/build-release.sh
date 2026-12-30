#!/usr/bin/env bash
# Build an ad-hoc signed universal macOS app and DMG without installing either.
set -euo pipefail

if [[ $# -ne 0 ]]; then
    echo "Usage: $0"
    echo "Build Ghostty.app and a universal DMG in macos/build/ReleaseLocal/."
    [[ $# -eq 1 && ( $1 == --help || $1 == -h ) ]] && exit 0
    exit 2
fi

cd "$(dirname "$0")/.."
if [[ -z ${DEVELOPER_DIR:-} ]]; then
    DEVELOPER_DIR=$(xcode-select -p)
    if [[ $DEVELOPER_DIR == /Library/Developer/CommandLineTools ]]; then
        DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
    export DEVELOPER_DIR
fi
xcodebuild -version
xcrun -sdk macosx metal --version

version=$(awk -F'"' '/^[[:space:]]*\.version = / { print $2; exit }' build.zig.zon)
: "${version:?Missing version in build.zig.zon}"
commit=$(git rev-parse --short HEAD)
branch=$(git rev-parse --abbrev-ref HEAD)
build_number=$(git rev-list --count HEAD)
output="$PWD/macos/build/ReleaseLocal"
app="$output/Ghostty.app"
binary="$app/Contents/MacOS/ghostty"
image="Ghostty-$version-${branch//\//-}-$commit-universal.dmg"

echo "Building GhosttyKit (ReleaseFast)..."
zig build -Doptimize=ReleaseFast -Demit-macos-app=false -j3

# Scheme coverage instrumentation can produce default.profraw on every launch.
echo "Building Ghostty.app (ReleaseLocal)..."
nu -n macos/build.nu --configuration ReleaseLocal \
    ENABLE_CODE_COVERAGE=NO ONLY_ACTIVE_ARCH=NO \
    "COMPILATION_CACHE_CAS_PATH=$PWD/macos/build/CompilationCache.noindex"

plist="$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$build_number" "$plist"
plutil -replace GhosttyCommit -string "$commit" "$plist"
codesign --force --sign - --options runtime --entitlements macos/GhosttyReleaseLocal.entitlements "$app"
codesign --verify --deep --strict "$app"
for arch in arm64 x86_64; do
    lipo "$binary" -verify_arch "$arch"
done
"$binary" +version

# Publish only a verified image, keeping the previous build if packaging fails.
echo "Packaging $image..."
work=$(mktemp -d "$output/.release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/Ghostty"
ditto "$app" "$work/Ghostty/Ghostty.app"
ln -s /Applications "$work/Ghostty/Applications"
diskutil image create from --volumeName Ghostty --format UDZO "$work/Ghostty" "$work/$image"
hdiutil verify "$work/$image"
mv -f "$work/$image" "$output/$image"
printf '\nApp: %s\nDMG: %s\n' "$app" "$output/$image"
