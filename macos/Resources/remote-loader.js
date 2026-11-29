// The first stdin line carries the worker source; later lines are its JSON RPC.
const PREFIX = '__AGY_PT__:';
let buffer = '';
process.stdin.setEncoding('utf8');
function receive(chunk) {
  buffer += chunk;
  const index = buffer.indexOf('\n');
  if (index < 0) {
    if (Buffer.byteLength(buffer) > 4 * 1024 * 1024) process.exit(1);
    return;
  }
  process.stdin.removeListener('data', receive);
  process.stdin.pause();
  try {
    const bundle = JSON.parse(buffer.slice(0, index));
    globalThis.__agyBootRest = buffer.slice(index + 1);
    buffer = '';
    new Function('require', 'modules', bundle.runtime)(require, bundle.modules);
  } catch (error) {
    process.stdout.write(PREFIX + JSON.stringify({ type: 'error', message: error.message }) + '\n');
    process.exit(1);
  }
}
process.stdin.on('data', receive);
process.stdin.on('end', () => process.exit(0));
process.stdout.write('\n' + PREFIX + '{"type":"boot"}\n');
process.stdin.resume();
