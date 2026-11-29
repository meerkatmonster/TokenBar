#!/usr/bin/env bash
# Runs the TokenBarDock unit tests with Command Line Tools alone.
#
# The package's main test bundle includes the SwiftUI app, which needs full Xcode to compile.
# This wraps the dependency-free TokenBarDock target in a throwaway package so its tests can run
# anywhere. With Xcode installed, `swift test --filter TokenBarDockTests` works as well.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/.build/tokenbar-dock-tests"
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_TESTING_PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
CLT_TESTING_LIBS="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"

mkdir -p "$WORK/Sources" "$WORK/Tests"
ln -sfn "$ROOT/Sources/TokenBarDock" "$WORK/Sources/TokenBarDock"
ln -sfn "$ROOT/Sources/TokenBarPauseKit" "$WORK/Sources/TokenBarPauseKit"
ln -sfn "$ROOT/Tests/TokenBarDockTests" "$WORK/Tests/TokenBarDockTests"
cat > "$WORK/Package.swift" <<'PACKAGE'
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TokenBarDockTestHarness",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "TokenBarPauseKit",
            path: "Sources/TokenBarPauseKit",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]),
        .target(
            name: "TokenBarDock",
            dependencies: ["TokenBarPauseKit"],
            path: "Sources/TokenBarDock",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]),
        .testTarget(
            name: "TokenBarDockTests",
            dependencies: ["TokenBarDock", "TokenBarPauseKit"],
            path: "Tests/TokenBarDockTests",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]),
    ])
PACKAGE

EXTRA_FLAGS=()
# Command Line Tools need the legacy build engine and ship Swift Testing outside the default search paths.
if ! xcode-select -p 2>/dev/null | grep -q "Xcode"; then
  EXTRA_FLAGS=(
    --build-system native
    -Xswiftc "-F$CLT_FRAMEWORKS"
    -Xswiftc -plugin-path -Xswiftc "$CLT_TESTING_PLUGINS"
    -Xlinker "-F$CLT_FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$CLT_FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$CLT_TESTING_LIBS"
  )
fi

cd "$WORK"
# The `+` form keeps macOS's bash 3.2 from tripping over an empty array under `set -u`.
swift test --disable-sandbox ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$@"
