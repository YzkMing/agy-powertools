const number = value => Number.isFinite(Number(value)) && Number(value) > 0 ? Number(value) : 0;
const WINDOWS_RESERVED_FILENAME_RE = /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$/i;

function resolveExportDate(now) {
  if (now instanceof Date && !Number.isNaN(now.getTime())) return now;
  if (typeof now === 'number' || typeof now === 'string') {
    const parsed = new Date(now);
    if (!Number.isNaN(parsed.getTime())) return parsed;
  }
  return new Date();
}

function pad2(value) {
  return String(value).padStart(2, '0');
}

function formatExportTimestamp(now) {
  const d = resolveExportDate(now);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${pad2(d.getHours())}:${pad2(d.getMinutes())}`;
}

function formatFilenameTimestamp(now) {
  const d = resolveExportDate(now);
  return `${d.getFullYear()}${pad2(d.getMonth() + 1)}${pad2(d.getDate())}-${pad2(d.getHours())}${pad2(d.getMinutes())}`;
}

function formatExportDuration(ms) {
  if (!Number.isFinite(ms) || ms < 0) return '';
  if (ms < 1000) return `${Math.round(ms)}ms`;
  if (ms < 60000) return `${(ms / 1000).toFixed(1)}s`;
  const mins = Math.floor(ms / 60000);
  const secs = ((ms % 60000) / 1000).toFixed(1);
  return `${mins}m ${secs}s`;
}

function sanitizeFilenameSegment(raw, maxChars = 64) {
  const firstLine = String(raw ?? '').split(/\r?\n/)[0] || '';
  let clean = firstLine
    .replace(/[\x00-\x1f\x7f]/g, ' ')
    .replace(/[<>:"/\\|?*]+/g, ' ')
    .replace(/\.{2,}/g, ' ')
    .replace(/\s+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^[.\s_-]+|[.\s_-]+$/g, '');
  if (clean) {
    clean = Array.from(clean).slice(0, maxChars).join('').replace(/[.\s_-]+$/g, '');
  }
  if (clean && WINDOWS_RESERVED_FILENAME_RE.test(clean)) {
    clean = `chat-${clean}`;
  }
  return clean;
}

export function buildExportFilename(title, conversationId = '', now = new Date()) {
  const safeTitle = sanitizeFilenameSegment(title, 64)
    || sanitizeFilenameSegment(conversationId, 32)
    || 'conversation';
  return `${safeTitle}-${formatFilenameTimestamp(now)}.md`;
}

export function wrapCodeFence(content, lang = '') {
  const body = String(content ?? '').replace(/\r\n?/g, '\n');
  let maxRun = 0;
  for (const match of body.matchAll(/`+/g)) {
    if (match[0].length > maxRun) maxRun = match[0].length;
  }
  const fence = '`'.repeat(Math.max(3, maxRun + 1));
  const safeLang = String(lang || '').replace(/[`\r\n]/g, '').trim();
  return `${fence}${safeLang}\n${body}\n${fence}`;
}

function formatInlineCode(content) {
  const text = String(content ?? '').replace(/\r?\n/g, ' ').trim();
  let maxRun = 0;
  for (const match of text.matchAll(/`+/g)) {
    if (match[0].length > maxRun) maxRun = match[0].length;
  }
  const ticks = '`'.repeat(maxRun + 1);
  const pad = text.startsWith('`') || text.endsWith('`') || (text.startsWith(' ') && text.endsWith(' ')) ? ' ' : '';
  return `${ticks}${pad}${text}${pad}${ticks}`;
}

function closeUnbalancedFences(text) {
  const normalized = String(text ?? '').replace(/\r\n?/g, '\n');
  let active = null;
  for (const line of normalized.split('\n')) {
    const match = line.match(/^[ ]{0,3}(`{3,}|~{3,})(.*)$/);
    if (!match) continue;
    const marker = match[1];
    const rest = match[2];
    if (!active) {
      if (marker[0] === '`' && rest.includes('`')) continue;
      active = { char: marker[0], len: marker.length };
    } else if (marker[0] === active.char && marker.length >= active.len && rest.trim() === '') {
      active = null;
    }
  }
  if (!active) return normalized;
  const closing = active.char.repeat(active.len);
  return normalized.endsWith('\n') ? `${normalized}${closing}` : `${normalized}\n${closing}`;
}

function collectTurnAssistantMessages(turn) {
  if (!turn || typeof turn !== 'object') return [];
  if (Array.isArray(turn.assistantMessages)) {
    return turn.assistantMessages.filter(msg => typeof msg === 'string' && msg.trim()).map(msg => msg.trim());
  }
  if (Array.isArray(turn.assistantContent)) {
    return turn.assistantContent.filter(msg => typeof msg === 'string' && msg.trim()).map(msg => msg.trim());
  }
  for (const field of [turn.assistantContent, turn.response, turn.assistant, turn.assistantPreview]) {
    if (typeof field === 'string' && field.trim()) return [field.trim()];
  }
  return [];
}

function collectTurnThinking(turn) {
  if (!turn || typeof turn !== 'object') return [];
  const out = [];
  for (const field of [turn.thinkingBlocks, turn.thinking, turn.thoughts]) {
    if (typeof field === 'string' && field.trim()) {
      out.push(field.trim());
      break;
    }
    if (Array.isArray(field)) {
      for (const item of field) {
        if (typeof item === 'string' && item.trim()) out.push(item.trim());
        else if (typeof item?.text === 'string' && item.text.trim()) out.push(item.text.trim());
      }
      if (out.length) break;
    }
  }
  return out;
}

function formatToolCallSummary(call) {
  if (!call || typeof call !== 'object') return '';
  const name = String(call.toolName || call.name || 'tool').trim() || 'tool';
  const status = typeof call.status === 'string' && call.status.trim()
    ? call.status.trim()
    : (call.completedAtIso ? 'ok' : (call.startedAtIso ? 'running' : 'recorded'));
  const dur = Number.isFinite(call.durationMs) && call.durationMs >= 0 ? formatExportDuration(call.durationMs) : '';
  const meta = [status, dur].filter(Boolean).join(', ');
  const rawDetail = String(call.detailTitle || call.itemLabel || '').trim();
  const hasDetail = Boolean(rawDetail && rawDetail !== name && rawDetail !== '{}');
  if (!hasDetail) {
    return `- ${formatInlineCode(name)}${meta ? ` (${meta})` : ''}`;
  }
  const normalizedDetail = rawDetail.replace(/\r\n?/g, '\n');
  if (normalizedDetail.includes('\n')) {
    const clamped = normalizedDetail.length > 400 ? `${normalizedDetail.slice(0, 399)}…` : normalizedDetail;
    const fenced = wrapCodeFence(clamped, '');
    return `- ${formatInlineCode(name)}${meta ? ` (${meta})` : ''}:\n\n${fenced}`;
  }
  const clamped = normalizedDetail.length > 160 ? `${normalizedDetail.slice(0, 159)}…` : normalizedDetail;
  return `- ${formatInlineCode(name)}${meta ? ` (${meta})` : ''}: ${formatInlineCode(clamped)}`;
}

function formatTurnStatsLine(turn, turnNumber) {
  const parts = [`Turn ${turnNumber}`];
  if (Number.isFinite(turn?.durationMs) && turn.durationMs >= 0) {
    parts.push(`Duration: ${formatExportDuration(turn.durationMs)}`);
  }
  const inTok = number(turn?.newInputTokens ?? turn?.inputTokens);
  const cacheTok = number(turn?.cacheReadTokens);
  const outTok = number(turn?.outputTokens);
  const thinkTok = number(turn?.thinkingTokens);
  const totalTok = inTok + cacheTok + outTok;
  if (totalTok > 0) {
    const breakdown = [`in: ${inTok.toLocaleString('en-US')}`];
    if (cacheTok > 0) breakdown.push(`cache: ${cacheTok.toLocaleString('en-US')}`);
    breakdown.push(`out: ${outTok.toLocaleString('en-US')}`);
    if (thinkTok > 0) breakdown.push(`thinking: ${thinkTok.toLocaleString('en-US')}`);
    parts.push(`Tokens: ${totalTok.toLocaleString('en-US')} (${breakdown.join(', ')})`);
  }
  const model = String(turn?.shortModel || turn?.modelName || '').trim();
  if (model && model !== '未知模型') {
    parts.push(`Model: ${model}`);
  }
  return parts.length > 1 ? `> ${parts.join(' | ')}` : '';
}

export function formatConversationMarkdown(parsed, options = {}) {
  const includeTools = options?.includeTools === true;
  const includeThinking = options?.includeThinking === true;
  const turns = Array.isArray(parsed?.turns) ? parsed.turns : [];

  const rawTitle = [
    options?.title,
    parsed?.title,
    turns[0]?.promptTitle,
    typeof turns[0]?.prompt === 'string' ? turns[0].prompt.split(/\r?\n/)[0] : ''
  ].find(value => typeof value === 'string' && value.trim()) || 'Conversation';
  const cleanTitle = rawTitle.replace(/[\x00-\x1f\x7f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 140) || 'Conversation';

  const metaParts = [`Exported: ${formatExportTimestamp(options?.now)}`];
  const modelName = typeof parsed?.modelName === 'string' ? parsed.modelName.trim() : '';
  if (modelName && modelName !== '未知模型') {
    metaParts.push(`Model: ${modelName}`);
  }
  metaParts.push(`Turns: ${turns.length}`);
  const reportedTokens = number(parsed?.telemetry?.totalTokens);
  const summedTokens = reportedTokens || turns.reduce((sum, t) => (
    sum + number(t?.newInputTokens ?? t?.inputTokens) + number(t?.cacheReadTokens) + number(t?.outputTokens)
  ), 0);
  if (summedTokens > 0) {
    metaParts.push(`Tokens: ${summedTokens.toLocaleString('en-US')}`);
  }

  const blocks = [`# ${cleanTitle}`, metaParts.join(' | ')];

  for (let i = 0; i < turns.length; i++) {
    const turn = turns[i];
    const turnNumber = Number.isInteger(turn?.turnNumber) && turn.turnNumber > 0 ? turn.turnNumber : (i + 1);
    const prompt = typeof turn?.prompt === 'string'
      ? turn.prompt.trim()
      : (typeof turn?.user === 'string' ? turn.user.trim() : '');
    const assistantMessages = collectTurnAssistantMessages(turn);
    const thinkingBlocks = includeThinking ? collectTurnThinking(turn) : [];
    const toolCalls = includeTools && Array.isArray(turn?.toolCalls) ? turn.toolCalls : [];
    const errorMessages = Array.isArray(turn?.errorMessages)
      ? turn.errorMessages.filter(msg => typeof msg === 'string' && msg.trim()).map(msg => msg.trim())
      : [];
    const statsLine = includeTools ? formatTurnStatsLine(turn, turnNumber) : '';

    blocks.push('---');
    if (prompt) {
      blocks.push('## User');
      blocks.push(closeUnbalancedFences(prompt));
    }

    const assistantParts = [];
    if (thinkingBlocks.length) {
      const safeThinking = closeUnbalancedFences(
        thinkingBlocks.join('\n\n').replace(/<\/details>/gi, '&lt;/details&gt;')
      );
      assistantParts.push(`<details><summary>Thinking</summary>\n\n${safeThinking}\n\n</details>`);
    }
    if (toolCalls.length) {
      const toolLines = toolCalls.map(formatToolCallSummary).filter(Boolean);
      if (toolLines.length) {
        assistantParts.push(`### Tools\n\n${toolLines.join('\n')}`);
      }
    }
    for (const message of assistantMessages) {
      assistantParts.push(closeUnbalancedFences(message));
    }
    for (const errMsg of errorMessages) {
      const normalizedErr = errMsg.replace(/\r\n?/g, '\n');
      if (normalizedErr.includes('\n') || normalizedErr.includes('```')) {
        assistantParts.push(`> Error:\n\n${wrapCodeFence(normalizedErr, '')}`);
      } else {
        assistantParts.push(`> Error: ${normalizedErr}`);
      }
    }
    if (statsLine) {
      assistantParts.push(statsLine);
    }

    if (assistantParts.length) {
      blocks.push('## Assistant');
      blocks.push(...assistantParts);
    }
  }

  return `${blocks.join('\n\n')}\n`;
}

export const MAX_EXPORT_TRANSCRIPT_BYTES = 32 * 1024 * 1024;

