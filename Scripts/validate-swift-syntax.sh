#!/bin/sh
# Parse every Swift source file without requiring the iOS SDK.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
if ! command -v swiftc >/dev/null 2>&1; then
  echo "error: swiftc not found; install Xcode Command Line Tools or Swift." >&2
  exit 2
fi
find "$ROOT/Sources" -type f -name '*.swift' -print0 | xargs -0 swiftc -frontend -parse
printf '%s\n' "Swift syntax parse passed. (This is not an iOS/Xcode build.)"
