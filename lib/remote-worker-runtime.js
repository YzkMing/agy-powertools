// Executed on the authenticated SSH host. The macOS host only ships this source.
'use strict';
const PREFIX = '__AGY_PT__:';
const MAX_LINE_BYTES = 32 * 1024 * 1024;
const { existsSync, readFileSync, statSync } = require('node:fs');
const { join } = require('node:path');
if (!process.getBuiltinModule?.('node:sqlite')?.DatabaseSync) {
  throw new Error('Remote telemetry requires Node.js with node:sqlite (22.5+); start Antigravity on the remote host or install a suitable Node.js runtime');
}

function moduleBody(source) {
  return source
    .replace(/\bimport\.meta(?:\?\.|\.)url\b/g, '""')
    .replace(/^\s*import\s*\{([^}]+)\}\s*from\s*(['"][^'"]+['"])\s*;?/gm, (_, names, spec) => {
      const fields = names.split(',').map(name => name.trim().replace(/\s+as\s+/, ': ')).filter(Boolean);
      return `const {${fields.join(',')}}=__req(${spec});`;
    })
    .replace(/^\s*import\s*\*\s*as\s+(\w+)\s*from\s*(['"][^'"]+['"])\s*;?/gm, 'const $1=__req($2);')
    .replace(/^\s*import\s+(\w+)\s*from\s*(['"][^'"]+['"])\s*;?/gm, 'const $1=__req($2).default??__req($2);')
    .replace(/^\s*export\s*\*\s*from\s*(['"][^'"]+['"])\s*;?/gm, 'Object.assign(exports,__req($1));')
    .replace(/^\s*export\s*\{([^}]+)\}\s*from\s*(['"][^'"]+['"])\s*;?/gm, (_, names, spec) =>
      names.split(',').map(name => {
        const [original, alias = original] = name.trim().split(/\s+as\s+/);
        return `exports.${alias}=__req(${spec}).${original};`;
      }).join('\n'))
    .replace(/^\s*export\s+(async\s+)?function\s+([A-Za-z_$][\w$]*)\s*\(/gm, 'exports.$2=$2; $1function $2(')
    .replace(/^\s*export\s+(const|let|var)\s+([A-Za-z_$][\w$]*)\s*=/gm, '$1 $2=exports.$2=')
    .replace(/^\s*export\s*\{([^}]+)\}\s*;?/gm, (_, names) => names.split(',').map(name => {
      const [original, alias = original] = name.trim().split(/\s+as\s+/);
      return `exports.${alias}=${original};`;
    }).join('\n'));
}

const factories = Object.create(null), loaded = Object.create(null);
for (const [name, source] of Object.entries(modules)) factories[name] = new Function('exports', '__req', 'require', moduleBody(source));
function load(spec) {
  if (!spec.startsWith('./')) return require(spec);
  if (!loaded[spec]) {
    if (!factories[spec]) throw new Error(`Unknown remote module: ${spec}`);
    const exports = {};
    loaded[spec] = exports;
    factories[spec](exports, load, require);
  }
  return loaded[spec];
}
const { getAppDataDir, parseSessionData, exportConversationMarkdown, resolveConversationTranscriptPath } = load('./session-parser.mjs');
const { readDatabase } = load('./database.mjs');
const { usageDashboard } = load('./analytics.mjs');
const { searchTranscripts } = load('./transcript-search.mjs');
const validID = id => typeof id === 'string' && /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/.test(id);
const encode = value => JSON.stringify(value, (_, item) => item instanceof Map ? Object.fromEntries(item) : item);

function send(value) {
  let line = encode(value);
  if (Buffer.byteLength(line) > MAX_LINE_BYTES) {
    line = encode({ type: 'res', id: value.id, error: 'Remote telemetry response exceeds 32 MB' });
  }
  process.stdout.write(PREFIX + line + '\n');
}

function stamp(path) {
  try { const stat = statSync(path); return `${stat.mtimeMs}:${stat.size}`; }
  catch (error) { if (error.code === 'ENOENT') return 'missing'; throw error; }
}
function lines(path) {
  if (!existsSync(path)) return [];
  if (statSync(path).size > 64 * 1024 * 1024) throw new Error('Remote transcript exceeds 64 MB');
  const source = readFileSync(path, 'utf8'), rows = source.split('\n'), out = [];
  for (let i = 0; i < rows.length; i++) {
    if (!rows[i].trim()) continue;
    try { out.push(JSON.parse(rows[i])); }
    catch (error) {
      if (i === rows.length - 1 && !source.endsWith('\n')) break;
      throw new Error(`Invalid remote transcript record ${i + 1}: ${error.message}`);
    }
  }
  return out;
}
function snapshot(id, execution = null) {
  if (!validID(id)) throw new Error('Invalid remote conversation ID');
  const directory = getAppDataDir();
  const transcript = join(directory, 'brain', id, '.system_generated', 'logs', 'transcript.jsonl');
  const databasePath = join(directory, 'conversations', `${id}.db`);
  const taskPath = join(directory, 'brain', id, 'task.md');
  const database = readDatabase(directory, id);
  if (existsSync(databasePath) && !database) throw new Error('Unable to decode remote conversation database');
  let task = null;
  if (existsSync(taskPath)) {
    const info = statSync(taskPath);
    if (info.size > 1024 * 1024) throw new Error('Remote task.md exceeds 1 MB');
    task = { markdown: readFileSync(taskPath, 'utf8'), updatedAtMs: info.mtimeMs };
  }
  return {
    snapshot: { conversationId: id, steps: lines(transcript), database, task, execution, sessions: [], hookEvents: [] },
    stateRev: [transcript, databasePath, databasePath + '-wal', taskPath].map(stamp).join('|')
  };
}
const { readStandaloneOAuthAccount, recordRemoteAccountObservation, inspectStandaloneOAuthState,
  readStandaloneOAuthEnvelope, applyStandaloneOAuthEnvelope, recoverStandaloneOAuthCommit } =
  modules['./ssh-account.mjs'] ? load('./ssh-account.mjs') : {};
let cachedAcct = null;
let cachedAcctAt = 0;
function readRemoteAccountState(appDataDir, allowCache) {
  if (!modules['./ssh-account.mjs']) return { account: null, timeline: [] };
  const now = Date.now();
  if (allowCache && cachedAcct && now - cachedAcctAt < 10000) return cachedAcct;
  try {
    const account = readStandaloneOAuthAccount();
    const res = recordRemoteAccountObservation(appDataDir, account, { now });
    cachedAcct = res;
    cachedAcctAt = now;
    return res;
  } catch {
    return { account: null, timeline: [] };
  }
}
const { createHash } = require('node:crypto');
function revisionReply(method, params, result) {
  let snapshot = result;
  if (method === 'dashboard') {
    const { updatedAtMs, ...stable } = result;
    snapshot = stable;
  }
  if (method === 'state') {
    let progress = result.progress;
    if (['running', 'canceling'].includes(progress?.status)) {
      const { elapsedMs, phaseElapsedMs, silentMs, ...stable } = progress;
      progress = stable;
    }
    snapshot = { ...result, progress, execution: params.execution || null };
  }
  const rev = createHash('sha256').update(JSON.stringify(snapshot)).digest('base64url');
  return params.knownRev === rev ? { unchanged: true, rev } : { ...result, rev };
}
async function handle(req) {
  if (!req || !Number.isInteger(req.id)) throw new Error('Invalid remote request');
  const params = req.params && typeof req.params === 'object' ? req.params : {};
  try {
    let result;
    if (req.method === 'ping') {
      result = { ok: true, node: process.versions.node, pid: process.pid };
    } else if (req.method === 'snapshot') {
      result = snapshot(params.conversationId, params.execution || null);
    } else if (req.method === 'snapshots') {
      const snapshots = {};
      for (const id of [...new Set(params.conversationIds || [])].filter(validID).slice(0, 64)) snapshots[id] = snapshot(id).snapshot;
      result = { snapshots };
    } else if (req.method === 'state') {
      const parsed = parseSessionData(params.conversationId, {
        includeSessions: false,
        strict: true,
        execution: params.execution || null
      });
      const acct = readRemoteAccountState(getAppDataDir(), true);
      result = {
        ...parsed,
        ...(acct.account ? { remoteAccount: acct.account } : {}),
        ...(acct.timeline.length ? { remoteAccountTimeline: acct.timeline } : {})
      };
    } else if (req.method === 'subagents') {
      const ids = Array.isArray(params.conversationIds)
        ? [...new Set(params.conversationIds.filter(id => typeof id === 'string' && validID(id)))].slice(0, 64)
        : [];
      const sessions = {};
      for (const id of ids) {
        try {
          const { conversationId, modelName, contextWindow, telemetry, requests } =
            parseSessionData(id, { includeSessions: false, strict: true });
          sessions[id] = { conversationId, modelName, contextWindow, telemetry,
            requests: (requests || []).map(({ model, kind, role, timestampMs, inputTokens, cacheReadTokens, outputTokens,
              ttftMs, streamingMs, durationMs, tpsDurationMs, tps, wholeTps, tpsMode }) =>
              ({ model, kind, role, timestampMs, inputTokens, cacheReadTokens, outputTokens,
                ttftMs, streamingMs, durationMs, tpsDurationMs, tps, wholeTps, tpsMode })) };
        } catch { /* Skip unreadable subagent session. */ }
      }
      result = { sessions };
    } else if (req.method === 'dashboard') {
      const appDataDir = getAppDataDir();
      const dash = usageDashboard(appDataDir, { refreshActive: params.force === true });
      const acct = readRemoteAccountState(appDataDir, false);
      result = {
        ...dash,
        ...(acct.account ? { remoteAccount: acct.account } : {}),
        ...(acct.timeline.length ? { remoteAccountTimeline: acct.timeline } : {})
      };
    } else if (req.method === 'search') {
      result = searchTranscripts(params.query, {
        appDataDir: getAppDataDir(),
        scope: params.scope,
        conversationIds: params.conversationIds,
        excludeIds: params.excludeIds,
        maxResults: params.maxResults
      });
    } else if (req.method === 'conversationPath') {
      const path = resolveConversationTranscriptPath(params.conversationId);
      result = { ok: true, path: process.platform === 'win32' ? path.split(require('node:path').sep).join('/') : path };
    } else if (req.method === 'exportMarkdown') {
      result = exportConversationMarkdown(params.conversationId, {
        includeTools: params.includeTools === true,
        includeThinking: params.includeThinking === true,
        title: typeof params.title === 'string' ? params.title : ''
      });
    } else if (req.method === 'account.inspect') {
      await recoverStandaloneOAuthCommit();
      result = inspectStandaloneOAuthState();
    } else if (req.method === 'account.readEnvelope') {
      await recoverStandaloneOAuthCommit();
      result = readStandaloneOAuthEnvelope({
        expectedEmail: typeof params.expectedEmail === 'string' ? params.expectedEmail : '',
        expectedHash: typeof params.expectedHash === 'string' ? params.expectedHash : ''
      });
    } else if (req.method === 'account.switchApply') {
      result = await applyStandaloneOAuthEnvelope(params.envelope, {
        expectedCurrentHash: typeof params.expectedCurrentHash === 'string' ? params.expectedCurrentHash : '',
        expectedEmail: typeof params.expectedEmail === 'string' ? params.expectedEmail : '',
        expectedHash: typeof params.expectedHash === 'string' ? params.expectedHash : '',
        stopLanguageServers: params.stopLanguageServers !== false,
        automatic: params.automatic === true
      });
      if (result && result.ok) {
        cachedAcct = null;
        cachedAcctAt = 0;
        if (result.email) {
          try {
            recordRemoteAccountObservation(getAppDataDir(), {
              email: result.email,
              refreshHash: result.refreshHash || '',
              tokenMtimeMs: Date.now(),
              source: 'standalone-oauth-file'
            });
          } catch {}
        }
      }
    } else {
      throw new Error('不支持的远端操作: ' + String(req.method || ''));
    }
    if (req.method === 'dashboard' && result.requests.length > 20000) {
      const sourceRequestCount = result.requests.length;
      const requests = result.requests.slice().sort((a, b) => (b.timestampMs || 0) - (a.timestampMs || 0)).slice(0, 20000);
      const errors = requests.flatMap(r => [...(r.error ? [r] : []), ...(r.retryErrors || []).filter(error => error && error !== r.error)
        .map((error, index) => ({ ...r, id: `${r.id}:retry:${index}`, status: 'error', error }))]);
      result = { ...result, requests, errors, totalErrors: errors.length, totalRequests: requests.length, sourceRequestCount,
        truncated: true, notice: '为限制内存，仅展示最近 20,000 条远端请求；原始记录保留在远端。' };
    }
    if (['state', 'subagents', 'dashboard'].includes(req.method)) result = revisionReply(req.method, params, result);
    send({ type: 'res', id: req.id, result });
  } catch (error) { send({ type: 'res', id: req.id, error: error.message || String(error) }); }
}

let buffer = typeof globalThis.__agyBootRest === 'string' ? globalThis.__agyBootRest : '';
delete globalThis.__agyBootRest;
function drain() {
  while (buffer.includes('\n')) {
    const index = buffer.indexOf('\n'), line = buffer.slice(0, index);
    buffer = buffer.slice(index + 1);
    if (!line.trim()) continue;
    try { handle(JSON.parse(line)); }
    catch (error) { send({ type: 'error', message: error.message }); }
  }
  if (Buffer.byteLength(buffer) > MAX_LINE_BYTES) throw new Error('Remote input exceeds 32 MB');
}
process.stdout.on('error', () => process.exit(0));
process.stdin.on('error', () => process.exit(0));
process.stdin.setEncoding('utf8');
process.stdin.on('data', chunk => {
  buffer += chunk;
  try { drain(); } catch (error) { send({ type: 'error', message: error.message }); process.exit(1); }
});
process.stdin.on('end', () => process.exit(0));
process.stdin.on('close', () => process.exit(0));
process.stdin.resume();
send({ type: 'ready', node: process.versions.node, pid: process.pid });
if (buffer) drain();
