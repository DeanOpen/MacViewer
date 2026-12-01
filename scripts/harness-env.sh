#!/bin/bash
# Harness-local build environment: SwiftPM/clang caches must live in the workspace.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export TMPDIR="$ROOT/.harness/tmp"
export CLANG_MODULE_CACHE_PATH="$ROOT/.harness/modulecache"
export SWIFT_MODULECACHE_PATH="$ROOT/.harness/modulecache"
SPM_CACHE=(--disable-sandbox --scratch-path "$ROOT/.build" --cache-path "$ROOT/.harness/swiftpm-cache" --config-path "$ROOT/.harness/swiftpm-config" --security-path "$ROOT/.harness/swiftpm-security" -Xswiftc -module-cache-path -Xswiftc "$ROOT/.harness/modulecache")

# Swift Testing lives in the toolchain, but SwiftPM's Command-Line-Tools layout
# does not put Testing.framework (or lib_TestingInterop.dylib) on the module,
# linker or dyld search paths. The CLT copy has a macOS 14 minimum deployment
# target while Package.swift declares macOS 12, so the macOS 13+ Swift Testing
# APIs the tests use (timeLimit, Duration, ContinuousClock) are diagnosed as
# unavailable. Availability diagnostics are therefore disabled for the *test
# build only*; the deployment target stays at 12, matching CI. SPM_TEST_FLAGS
# make `swift test` work without editing the manifest:
#   swift test "${SPM_CACHE[@]}" "${SPM_TEST_FLAGS[@]}"
# The same flags are wrapped by .harness/verifier/run-tests.sh.
_DEV_DIR="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null)}"
if [ -d "$_DEV_DIR/Platforms/MacOSX.platform/Developer/Library/Frameworks" ]; then
  TESTING_FRAMEWORKS="$_DEV_DIR/Platforms/MacOSX.platform/Developer/Library/Frameworks"
  TESTING_INTEROP="$_DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib"
else
  TESTING_FRAMEWORKS="$_DEV_DIR/Library/Developer/Frameworks"
  TESTING_INTEROP="$_DEV_DIR/Library/Developer/usr/lib"
fi
SPM_TEST_FLAGS=(
  -Xswiftc -F -Xswiftc "$TESTING_FRAMEWORKS"
  -Xlinker -rpath -Xlinker "$TESTING_FRAMEWORKS"
  -Xlinker -rpath -Xlinker "$TESTING_INTEROP"
  -Xswiftc -Xfrontend -Xswiftc -disable-availability-checking
)
unset _DEV_DIR
