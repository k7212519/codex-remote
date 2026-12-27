#!/bin/sh
# Build from the source allowlist, without the workspace's node_modules or target.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .local
work=$(mktemp -d "$PWD/.local/mac-check-XXXXXX")
export PATH="$(dirname "$(command -v cargo)"):/usr/bin:/bin:/usr/sbin:/sbin"
if command -v node >/dev/null || command -v npm >/dev/null; then
    echo '请将 Cargo 放在独立于 Node 的工具目录' >&2
    exit 1
fi
tar --exclude=mac/target -cf - mac web LICENSE scripts/read-activity-macos.swift scripts/dismiss-answered-macos.swift | (cd "$work" && tar -xf -)
cd "$work"
trap 'rm -rf "$work/mac/target"' EXIT
cargo test --manifest-path mac/Cargo.toml --locked
swiftc -parse-as-library mac/Settings.swift mac/tests/SettingsSmoke.swift -o SettingsSmoke
./SettingsSmoke
app=$(cargo run --manifest-path mac/Cargo.toml --locked --bin package)
ditto -x -k "$app.zip" extracted
check="$work/extracted/Codex Remote.app"
codesign --verify --strict --deep "$check"
if find "$check" \( -name node -o -name npm -o -name node_modules -o -name '*.mjs' \) | grep -q .; then exit 1; fi
if otool -L "$check/Contents/MacOS/CodexRemote" | grep -E 'WebKit|libnode'; then exit 1; fi
du -Ash "$check" "$app.zip"
printf '%s\n' "$check"
