#!/bin/sh
set -eu
agy_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
if [ "$(uname -s)" != Darwin ]; then
  printf '%s\n' 'Build this distribution on macOS.' >&2
  exit 1
fi
swift build --package-path "$agy_root" --configuration release --product powertools-host
agy_release="$agy_root/dist/agy-powertools-macos"
mkdir -p "$agy_release/bin"
cp "$agy_root/.build/release/powertools-host" "$agy_release/bin/powertools-host"
for agy_bundle in "$agy_root"/.build/release/*_PowertoolsHost.bundle; do
  [ -d "$agy_bundle" ] || continue
  ditto "$agy_bundle" "$agy_release/bin/$(basename "$agy_bundle")"
done
cp "$agy_root/install.sh" "$agy_root/uninstall.sh" "$agy_root/macos/README.md" "$agy_root/LICENSE" "$agy_release/"
ditto -c -k --sequesterRsrc --keepParent "$agy_release" "$agy_root/dist/agy-powertools-macos-$(uname -m).zip"
