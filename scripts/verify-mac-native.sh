#!/bin/sh
# Build from the source allowlist, without the workspace's node_modules or target.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .local
work=$(mktemp -d "$PWD/.local/mac-check-XXXXXX")
mounted=0
cleanup() {
    if [ "$mounted" = 1 ]; then
        hdiutil detach -quiet "$mount" || return 1
    fi
    cd /
    rm -rf "$work"
}
trap cleanup EXIT
if [ -d .local/browser-cache ]; then
    mkdir -p "$work/.local"
    cp -R .local/browser-cache "$work/.local/"
fi
export PATH="$(dirname "$(command -v cargo)"):/usr/bin:/bin:/usr/sbin:/sbin"
if command -v node >/dev/null || command -v npm >/dev/null; then
    echo '请将 Cargo 放在独立于 Node 的工具目录' >&2
    exit 1
fi
tar --exclude=mac/target -cf - mac web LICENSE scripts/read-activity-macos.swift scripts/dismiss-answered-macos.swift | (cd "$work" && tar -xf -)
cd "$work"
cargo test --manifest-path mac/Cargo.toml --locked
swiftc -parse-as-library mac/Preferences.swift mac/Settings.swift mac/tests/SettingsSmoke.swift -o SettingsSmoke
./SettingsSmoke
app=$(cargo run --manifest-path mac/Cargo.toml --locked --bin package)
ditto -x -k "$app.zip" extracted
check="$work/extracted/Codex Remote.app"
codesign --verify --strict --deep "$check"
if find "$check" \( -name node -o -name npm -o -name node_modules -o -name '*.mjs' \) | grep -q .; then exit 1; fi
if otool -L "$check/Contents/MacOS/CodexRemote" | grep -E 'WebKit|libnode'; then exit 1; fi
du -Ash "$check" "$app.zip"
printf '%s\n' "$check"

# Verify the release image as a read-only installation source.
set -- "$(dirname "$app")"/Codex-Remote-*.dmg
test "$#" = 1 && test -f "$1" || exit 1
image=$1
mount="$work/installer"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount" "$image"
mounted=1
test "$(readlink "$mount/Applications")" = /Applications
GetFileInfo -a "$mount" | grep -q C
cmp mac/AppIcon.icns "$mount/.VolumeIcon.icns"
cmp mac/InstallerLayout.dsstore "$mount/.DS_Store"
installed="$mount/Codex Remote.app"
codesign --verify --deep --strict "$installed"
plist="$installed/Contents/Info.plist"
test "$(plutil -extract CFBundleIconFile raw "$plist")" = AppIcon.icns
test "$(plutil -extract LSUIElement raw "$plist" 2>/dev/null || true)" != true
cmp mac/AppIcon.icns "$installed/Contents/Resources/AppIcon.icns"
iconutil -c iconset "$installed/Contents/Resources/AppIcon.icns" -o "$work/check.iconset"
test -s "$work/check.iconset/icon_512x512@2x.png"
du -Ash "$image"
