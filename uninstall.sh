#!/bin/sh
set -eu
agy_host="$HOME/.gemini/config/plugins/agy-powertools/bin/powertools-host"
if [ ! -x "$agy_host" ]; then
  printf '%s\n' 'The native macOS host is not installed.' >&2
  exit 1
fi
exec "$agy_host" --uninstall "$@"
