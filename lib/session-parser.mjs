import { buildExportFilename, formatConversationMarkdown, MAX_EXPORT_TRANSCRIPT_BYTES } from './session-markdown.mjs';
export { buildExportFilename, formatConversationMarkdown, wrapCodeFence, MAX_EXPORT_TRANSCRIPT_BYTES } from './session-markdown.mjs';
import { lstat, open, realpath } from 'node:fs/promises';
import { closeSync, constants, existsSync, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, readSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import { parseSessionSnapshot } from './session-core.mjs';
import { readDatabase } from './database.mjs';

export const getAppDataDir = () => process.env.ANTIGRAVITY_APP_DATA_DIR || join(homedir(), '.gemini', 'antigravity');
const validId = id => typeof id === 'string' && /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/.test(id);
export const isValidConversationId = validId;
const transcriptLogsDir = (id, dir) => join(dir, 'brain', id, '.system_generated', 'logs');
const transcriptPath = (id, dir = getAppDataDir()) => join(transcriptLogsDir(id, dir), 'transcript.jsonl');
const fullTranscriptPath = (id, dir = getAppDataDir()) => join(transcriptLogsDir(id, dir), 'transcript_full.jsonl');

export function resolveConversationTranscriptPath(id, dir = getAppDataDir()) {
  if (!validId(id)) {
    throw Object.assign(new Error('无效的会话 ID'), { code: 'INVALID_CONVERSATION_ID' });
  }
  for (const candidate of [transcriptPath(id, dir), fullTranscriptPath(id, dir)]) {
    if (lstatSync(candidate, { throwIfNoEntry: false })?.isFile()) return candidate;
  }
  return transcriptLogsDir(id, dir);
}
const INTENT_TAIL_BYTES = 256 * 1024;

async function readIntentTail(path) {
  const directories = [];
  for (let dir = dirname(resolve(path)); dir !== dirname(dir); dir = dirname(dir)) directories.unshift(dir);
  const parents = [];
  for (const dir of directories) {
    const stat = await lstat(dir, { bigint: true });
    if (!stat.isDirectory()) return [];
    parents.push(stat);
  }
  const observed = await lstat(path, { bigint: true });
  if (!observed.isFile()) return [];
  const file = await open(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    const stat = await file.stat({ bigint: true });
    const same = (a, b) => a.dev === b.dev && a.ino === b.ino;
    if (!stat.isFile() || !same(stat, observed) || stat.size > BigInt(Number.MAX_SAFE_INTEGER)) return [];
    for (let i = 0; i < directories.length; i++) {
      const current = await lstat(directories[i], { bigint: true });
      if (!current.isDirectory() || !same(current, parents[i])) return [];
    }
    const size = Number(stat.size);
    const start = Math.max(0, size - INTENT_TAIL_BYTES);
    const buffer = Buffer.alloc(size - start);
    const { bytesRead } = await file.read(buffer, 0, buffer.length, start);
    const lines = buffer.toString('utf8', 0, bytesRead).split('\n');
    if (start) lines.shift();
    const turns = [];
    let turn;
    for (const line of lines) {
      let step;
      try { step = JSON.parse(line); } catch { continue; }
      if (!Number.isInteger(step?.step_index) || step.step_index < 0) continue;
      const text = typeof step.content === 'string' ? step.content.trim() : '';
      if (step.type === 'USER_INPUT' && !/^Error: The stream was interrupted/i.test(text)) {
        const user = (text.match(/<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/)?.[1] ?? text).trim();
        turn = { user, assistant: '', stepIndex: step.step_index };
        turns.push(turn);
      } else if (turn && step.type === 'PLANNER_RESPONSE' && text) {
        turn.assistant = turn.assistant ? `${turn.assistant}\n${text}` : text;
      }
    }
    return turns.filter(turn => turn.user || turn.assistant).slice(-2);
  } finally {
    await file.close();
  }
}

export async function resolveIntentTurns(conversationId, domTurns, appDataDir = getAppDataDir()) {
  if (!validId(conversationId)) return domTurns;
  // Canonicalize the configured root before rejecting symlinks within its transcript tree.
  try { appDataDir = await realpath(appDataDir); } catch { return domTurns; }
  const dom = domTurns.at(-1);
  const paths = [transcriptPath(conversationId, appDataDir), fullTranscriptPath(conversationId, appDataDir)];
  const tails = await Promise.all(paths.map(path => readIntentTail(path).catch(() => [])));
  tails.sort((a, b) => (b.at(-1)?.stepIndex ?? -1) - (a.at(-1)?.stepIndex ?? -1));
  const normalize = text => String(text || '').replace(/\s+/g, ' ').trim();
  for (const turns of tails) {
    const latest = turns.at(-1);
    if (!latest) continue;
    if (!dom) return turns;
    const domIndex = Number.isInteger(dom.stepIndex) ? dom.stepIndex : null;
    if (domIndex !== null && latest.stepIndex < domIndex) continue;
    if (domIndex !== null && latest.stepIndex > domIndex) return turns;
    const sameUser = (a, b) => normalize(a.user) && normalize(b.user).startsWith(normalize(a.user));
    if (domIndex === null && turns.slice(0, -1).some(turn => sameUser(dom, turn)) && !sameUser(dom, latest)) return turns;
    const assistant = normalize(dom.assistant);
    if (latest.assistant && (domIndex === latest.stepIndex || sameUser(dom, latest)) &&
        (!assistant || (normalize(latest.assistant).startsWith(assistant) || normalize(latest.assistant).endsWith(assistant)))) return turns;
  }
  return domTurns;
}
const readLines = path => {
  try { return readFileSync(path, 'utf8').split('\n').filter(Boolean).flatMap(line => { try { return [JSON.parse(line)]; } catch { return []; } }); }
  catch { return []; }
};
const cleanPrompt = content => {
  const raw = typeof content === 'string' ? content : '';
  return raw.match(/<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/)?.[1]?.trim() || raw.trim() || '会话';
};
const iso = ms => Number.isFinite(ms) ? new Date(ms).toISOString() : null;
const number = value => Number.isFinite(Number(value)) && Number(value) > 0 ? Number(value) : 0;
const elapsed = (start, end) => Number.isFinite(start) && Number.isFinite(end) && end >= start ? end - start : null;
const titleCache = new Map();

export function listRecentConversations({ appDataDir } = {}) {
  const dir = appDataDir || getAppDataDir();
  const brain = join(dir, 'brain');
  if (!existsSync(brain)) return [];
  return readdirSync(brain, { withFileTypes: true }).filter(d => d.isDirectory() && validId(d.name)).flatMap(d => {
    try { return [{ conversationId: d.name, updatedAtMs: statSync(transcriptPath(d.name, dir)).mtimeMs }]; }
    catch { return []; }
  }).sort((a, b) => b.updatedAtMs - a.updatedAtMs).slice(0, 12).map(s => {
    const cacheKey = `${dir}\0${s.conversationId}`;
    let cached = titleCache.get(cacheKey);
    if (cached?.mtime !== s.updatedAtMs) {
      const first = readLines(transcriptPath(s.conversationId, dir)).find(step => step.type === 'USER_INPUT');
      cached = { mtime: s.updatedAtMs, title: cleanPrompt(first?.content).split('\n')[0].slice(0, 60) };
      titleCache.set(cacheKey, cached);
      if (titleCache.size > 24) titleCache.delete(titleCache.keys().next().value);
    }
    return { ...s, title: cached.title, updatedAtIso: iso(s.updatedAtMs) };
  });
}

export function resolveConversationId(requestedId, { appDataDir } = {}) {
  const dir = appDataDir || getAppDataDir();
  if (requestedId) return validId(requestedId) && existsSync(transcriptPath(requestedId, dir)) ? requestedId : '';
  const envId = process.env.ANTIGRAVITY_CONVERSATION_ID;
  if (validId(envId) && existsSync(transcriptPath(envId, dir))) return envId;
  return listRecentConversations({ appDataDir: dir })[0]?.conversationId || '';
}

const FULL_TRANSCRIPT_MAX_BYTES = 64 * 1024 * 1024;

function hydrateTruncatedSteps(steps, fullPath, readFullTranscript) {
  if (!Array.isArray(steps) || !steps.length) return steps;
  const needed = new Set();
  for (const step of steps) {
    if (!step || (step.type !== 'USER_INPUT' && step.type !== 'PLANNER_RESPONSE')) continue;
    if (Array.isArray(step.truncated_fields) && step.truncated_fields.some(f => f === 'content' || f === 'thinking' || f === 'thought' || f === 'thoughts')) {
      if (Number.isInteger(step.step_index)) needed.add(step.step_index);
    }
  }
  if (!needed.size) return steps;
  try {
    let raw;
    if (readFullTranscript) {
      raw = readFullTranscript();
    } else {
      if (!existsSync(fullPath)) return steps;
      const st = statSync(fullPath);
      if (!st.isFile() || st.size <= 0 || st.size > FULL_TRANSCRIPT_MAX_BYTES) return steps;
      raw = readFileSync(fullPath, 'utf8');
    }
    const byIndex = new Map();
    for (const line of raw.split('\n')) {
      if (!line) continue;
      if (!line.includes('"USER_INPUT"') && !line.includes('"PLANNER_RESPONSE"')) continue;
      let rec;
      try { rec = JSON.parse(line); } catch { continue; }
      if (Number.isInteger(rec?.step_index) && needed.has(rec.step_index)) {
        byIndex.set(rec.step_index, rec);
        if (byIndex.size >= needed.size) break;
      }
    }
    if (!byIndex.size) return steps;
    return steps.map(step => {
      const full = Number.isInteger(step?.step_index) ? byIndex.get(step.step_index) : null;
      if (!full) return step;
      return {
        ...step,
        ...(typeof full.content === 'string' ? { content: full.content } : {}),
        ...(full.thinking !== undefined ? { thinking: full.thinking } : {}),
        ...(full.thought !== undefined ? { thought: full.thought } : {}),
        ...(full.thoughts !== undefined ? { thoughts: full.thoughts } : {})
      };
    });
  } catch {
    return steps;
  }
}

export function parseSessionData(requestedId, { includeSessions = true, strict = false, execution = null, includeTranscriptContent = false, appDataDir, transcriptSteps } = {}) {
  const dir = appDataDir || getAppDataDir();
  const conversationId = strict && !requestedId ? '' : resolveConversationId(requestedId, { appDataDir: dir });
  const sessions = includeSessions ? listRecentConversations({ appDataDir: dir }) : [];
  const rawSteps = transcriptSteps ?? (conversationId ? readLines(transcriptPath(conversationId, dir)) : []);
  const steps = transcriptSteps === undefined && includeTranscriptContent && conversationId
    ? hydrateTruncatedSteps(rawSteps, fullTranscriptPath(conversationId, dir))
    : rawSteps;
  const database = conversationId ? readDatabase(dir, conversationId) : null;
  const hookEvents = conversationId ? ['telemetry.jsonl', 'powertools-telemetry.jsonl'].flatMap(name => readLines(join(dir, 'brain', conversationId, '.system_generated', 'logs', name))) : [];
  let task = null;
  const taskPath = join(dir, 'brain', conversationId, 'task.md');
  try { task = { markdown: readFileSync(taskPath, 'utf8'), updatedAtMs: statSync(taskPath).mtimeMs }; }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  return parseSessionSnapshot({ conversationId, sessions, steps, database, hookEvents, execution, task, includeTranscriptContent });
}

export function exportTranscript(conversationId, targetTurnNumber, { appDataDir } = {}) {
  const dir = appDataDir || getAppDataDir();
  if (!validId(conversationId) || !existsSync(transcriptPath(conversationId, dir))) throw new Error('找不到源会话');
  const data = parseSessionData(conversationId, { includeSessions: false, appDataDir: dir });
  const turnNumber = targetTurnNumber ?? data.turns.length;
  if (!Number.isInteger(turnNumber) || turnNumber < 1 || turnNumber > data.turns.length) throw new Error('轮次不存在');
  const next = data.turns[turnNumber];
  const steps = readLines(transcriptPath(conversationId, dir)).filter(s => !next || s.step_index < next.stepIndexStart);
  const lines = ['# 会话上下文', `源会话: ${conversationId}`, `截至轮次: ${turnNumber}`, ''];
  for (const step of steps) {
    if (step.type === 'USER_INPUT') lines.push('## 用户', cleanPrompt(step.content), '');
    else if (step.type === 'PLANNER_RESPONSE') {
      if (step.content) lines.push('## 助手', step.content, '');
      if (step.tool_calls?.length) lines.push('## 工具调用', JSON.stringify(step.tool_calls, null, 2), '');
    } else if (step.type === 'GENERIC' || step.type === 'ERROR_MESSAGE') lines.push(`## ${step.type === 'GENERIC' ? '工具结果' : '错误'}`, step.content || '', '');
  }
  const markdownTranscript = lines.join('\n');
  const scratchDir = join(dir, 'brain', conversationId, 'scratch');
  mkdirSync(scratchDir, { recursive: true });
  const stem = `branch-turn-${turnNumber}-${randomUUID()}`;
  const snapshotPath = join(scratchDir, `${stem}.md`), rawSnapshotPath = join(scratchDir, `${stem}.jsonl`);
  writeFileSync(snapshotPath, markdownTranscript, 'utf8');
  writeFileSync(rawSnapshotPath, steps.map(s => JSON.stringify(s)).join('\n') + '\n', 'utf8');
  return {
    snapshotPath, rawSnapshotPath, markdownTranscript,
    turnNumber
  };
}

function sameExportFile(a, b) {
  return a.dev === b.dev && a.ino === b.ino;
}

function readExportBytes(fd, offset, length) {
  const buf = Buffer.allocUnsafe(length);
  let total = 0;
  while (total < length) {
    const count = readSync(fd, buf, total, length - total, offset + total);
    if (count === 0) break;
    total += count;
  }
  return buf.subarray(0, total);
}

function readExportTranscript(path) {
  const before = lstatSync(path, { bigint: true, throwIfNoEntry: false });
  if (!before?.isFile()) return '';
  const tooLarge = () => Object.assign(new Error('会话转录超过 32 MiB 限制'), { code: 'TRANSCRIPT_TOO_LARGE' });
  if (before.size > MAX_EXPORT_TRANSCRIPT_BYTES) throw tooLarge();
  const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    const opened = fstatSync(fd, { bigint: true });
    const current = lstatSync(path, { bigint: true, throwIfNoEntry: false });
    if (!opened.isFile() || !current?.isFile() || !sameExportFile(before, opened) || !sameExportFile(current, opened)) return '';
    if (opened.size > MAX_EXPORT_TRANSCRIPT_BYTES) throw tooLarge();
    const bytes = readExportBytes(fd, 0, Number(opened.size));
    if (fstatSync(fd, { bigint: true }).size > MAX_EXPORT_TRANSCRIPT_BYTES) throw tooLarge();
    return bytes.toString('utf8');
  } finally {
    closeSync(fd);
  }
}

function parseExportSteps(text) {
  const steps = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    try {
      const step = JSON.parse(line);
      if (typeof step?.type === 'string' && (step.content == null || typeof step.content === 'string')) steps.push(step);
    } catch {}
  }
  return steps;
}

export function exportConversationMarkdown(conversationId, { includeTools = false, includeThinking = false, title = '', now = new Date(), appDataDir } = {}) {
  const dir = appDataDir || getAppDataDir();
  if (!validId(conversationId)) {
    throw Object.assign(new Error('无效的会话 ID'), { code: 'INVALID_CONVERSATION_ID' });
  }
  const compactPath = transcriptPath(conversationId, dir);
  const fullPath = fullTranscriptPath(conversationId, dir);
  let fullText;
  let fullError;
  const readFull = () => {
    if (fullText === undefined && !fullError) {
      try { fullText = readExportTranscript(fullPath); } catch (error) { fullError = error; }
    }
    if (fullError) throw fullError;
    return fullText;
  };
  let parsed;
  let readError;
  for (const candidate of [compactPath, fullPath]) {
    let text;
    try { text = candidate === fullPath ? readFull() : readExportTranscript(candidate); }
    catch (error) { readError ??= error; continue; }
    if (!text) continue;
    const steps = parseExportSteps(text);
    if (!steps.some(step => step.type === 'USER_INPUT')) continue;
    const transcriptSteps = candidate === compactPath ? hydrateTruncatedSteps(steps, fullPath, readFull) : steps;
    parsed = parseSessionData(conversationId, {
      includeSessions: false,
      strict: true,
      includeTranscriptContent: true,
      appDataDir: dir,
      transcriptSteps
    });
    if (parsed.turns.length) break;
  }
  if (!parsed?.turns.length) {
    if (readError) throw readError;
    throw Object.assign(new Error('当前会话暂无可导出的内容'), { code: 'EMPTY_CONVERSATION' });
  }
  const cleanTitle = typeof title === 'string' && title.trim() && title.trim() !== conversationId
    ? title.trim()
    : (parsed.turns[0]?.promptTitle || '');
  const markdown = formatConversationMarkdown(parsed, {
    includeTools: Boolean(includeTools),
    includeThinking: Boolean(includeThinking),
    title: cleanTitle,
    now
  });
  const filename = buildExportFilename(cleanTitle, conversationId, now);
  return {
    ok: true,
    filename,
    markdown,
    turnCount: parsed.turns.length
  };
}
