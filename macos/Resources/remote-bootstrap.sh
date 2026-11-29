NODE=''
for p in "$HOME/.gemini/antigravity/bin/agy-node" "$HOME/.antigravity-hub-server/bin/agy-node" "$(command -v node 2>/dev/null || true)"; do
  if [ -n "$p" ] && [ -x "$p" ] && "$p" --no-warnings -e 'process.exit(process.getBuiltinModule?.("node:sqlite")?.DatabaseSync?0:1)' >/dev/null 2>&1; then
    NODE="$p"
    break
  fi
done
if [ -z "$NODE" ]; then
  BEST=0
  for p in "$HOME"/.nvm/versions/node/*/bin/node "$HOME"/.volta/bin/node "$HOME"/.local/share/fnm/node-versions/*/installation/bin/node "$HOME"/.fnm/node-versions/*/installation/bin/node "$HOME"/.local/share/mise/installs/node/*/bin/node "$HOME"/.asdf/installs/nodejs/*/bin/node /usr/local/bin/node /opt/homebrew/bin/node "$HOME"/.local/bin/node; do
    [ -x "$p" ] || continue
    rank=$("$p" --no-warnings -e 'if(!process.getBuiltinModule?.("node:sqlite")?.DatabaseSync)process.exit(1);const[a,b,c]=process.versions.node.split(".").map(Number);process.stdout.write(String(a*1000000+b*1000+c))' 2>/dev/null || true)
    if [ -n "$rank" ] && [ "$rank" -gt "$BEST" ] 2>/dev/null; then NODE="$p"; BEST="$rank"; fi
  done
fi
if [ -z "$NODE" ]; then
  printf '\n__AGY_PT__:{"type":"error","message":"Remote Node.js with node:sqlite (22.5+) was not found"}\n'
  exit 1
fi
exec "$NODE" --no-warnings -e __AGY_LOADER__
