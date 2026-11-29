#!/bin/sh
set -eu
agy_root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ "$(uname -s)" != Darwin ]; then
  printf '%s\n' 'This edition supports macOS only.' >&2
  exit 1
fi
if [ "${1-}" = '--uninstall' ]; then
  shift
  exec sh "$agy_root/uninstall.sh" "$@"
fi
agy_host="$agy_root/bin/powertools-host"
if [ ! -x "$agy_host" ]; then
  if ! command -v swift >/dev/null 2>&1; then
    printf '%s\n' 'A source installation requires Xcode Command Line Tools (xcode-select --install).' >&2
    exit 1
  fi
  swift build --package-path "$agy_root" --configuration release --product powertools-host
  agy_host="$agy_root/.build/release/powertools-host"
fi
exec "$agy_host" --install "$@"
