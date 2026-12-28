#!/bin/sh
# Use an isolated Codex home and the real Rust TLS listener with a local protocol fixture.
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
destination=${1:-platform=iOS Simulator,name=iPhone 17,OS=latest}
mkdir -p .local
work=$(mktemp -d "$PWD/.local/ios-check-XXXXXX")
grant="$PWD/.local/ios-fixture/pair.local.json"
if ! mkdir .local/ios-check.lock; then
    rmdir "$work"
    echo '已有网关联调在运行' >&2
    exit 1
fi
cleanup() {
    rm -f "$grant"
    if [ -n "${gateway:-}" ]; then wait "$gateway" || true; fi
    rm -rf "$work"
    rmdir .local/ios-check.lock
}
trap cleanup EXIT
build() {
    xcodebuild -project ios/Remote.xcodeproj -scheme Remote -destination "$destination" \
        -derivedDataPath .local/ios-dd -parallel-testing-enabled NO "$@"
}
build build-for-testing
rm -f "$grant"
CODEX_HOME="$work" cargo test --manifest-path mac/Cargo.toml --locked --lib ios_gateway -- --ignored &
gateway=$!
while [ ! -s "$grant" ]; do
    kill -0 "$gateway" 2>/dev/null || exit 1
    sleep 0.2
done
build test-without-building -only-testing:RemoteTests
test ! -f "$grant"
wait "$gateway"
gateway=""
build test-without-building -only-testing:RemoteUITests
