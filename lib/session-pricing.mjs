import { shortModelName } from './context.mjs';
import { isBufferedTailFlush, modelIdentity } from './dashboard.mjs';
import { estimateCacheSavingsUsd } from './pricing-core.mjs';
import { estimateRequestsCost } from './subagents.mjs';

const isAuxSessionRequest = r => r?.kind === 'compaction' || r?.role === 'compaction' || r?.kind === 'checkpoint' || r?.role === 'checkpoint';

function buildSessionModelBreakdown(requests = [], rates = [], pricingOptions = {}) {
  const nonAux = (Array.isArray(requests) ? requests : []).filter(r => r && !isAuxSessionRequest(r));
  const groups = new Map();
  for (const r of nonAux) {
    const rawModel = typeof r.model === 'string' ? r.model.trim() : '';
    if (!rawModel) continue;
    const identity = modelIdentity(rawModel).id || rawModel.toLowerCase();
    let entry = groups.get(identity);
    if (!entry) {
      entry = {
        id: identity,
        modelName: rawModel,
        shortName: shortModelName(rawModel),
        requests: [],
        requestCount: 0,
        totalTokens: 0,
        streamOut: 0,
        streamDur: 0,
        wholeOut: 0,
        wholeDur: 0,
        tpsSum: 0,
        tpsCount: 0
      };
      groups.set(identity, entry);
    }
    entry.modelName = rawModel;
    entry.requests.push(r);
    entry.requestCount += 1;
    const inTok = Number.isFinite(Number(r.inputTokens)) && Number(r.inputTokens) > 0 ? Number(r.inputTokens) : 0;
    const cacheTok = Number.isFinite(Number(r.cacheReadTokens)) && Number(r.cacheReadTokens) > 0 ? Number(r.cacheReadTokens) : 0;
    const outTok = Number.isFinite(Number(r.outputTokens)) && Number(r.outputTokens) > 0 ? Number(r.outputTokens) : 0;
    entry.totalTokens += inTok + cacheTok + outTok;
    if (outTok > 0) {
      const fullDuration = Number.isFinite(r.durationMs) && r.durationMs > 0
        ? r.durationMs
        : (Number.isFinite(r.ttftMs) && Number.isFinite(r.streamingMs) && (r.ttftMs + r.streamingMs) > 0 ? r.ttftMs + r.streamingMs : null);
      const streamMode = r.tpsMode === 'stream' || (r.tpsMode == null && r.streamingMs > 0 && r.tpsDurationMs === r.streamingMs);
      const bufferedTail = streamMode && isBufferedTailFlush(outTok, r.streamingMs, fullDuration);
      const isStream = streamMode && !bufferedTail;
      const duration = bufferedTail
        ? fullDuration
        : (r.tpsDurationMs > 0 ? r.tpsDurationMs : (isStream && r.streamingMs > 0 ? r.streamingMs : fullDuration));
      if (duration > 0) {
        if (isStream) {
          entry.streamOut += outTok;
          entry.streamDur += duration;
        } else {
          entry.wholeOut += outTok;
          entry.wholeDur += duration;
        }
      }
    }
    if (Number.isFinite(Number(r.tps)) && Number(r.tps) > 0) {
      entry.tpsSum += Number(r.tps);
      entry.tpsCount += 1;
    }
  }
  if (groups.size <= 1) return [];
  const shortCounts = new Map();
  for (const entry of groups.values()) {
    shortCounts.set(entry.shortName, (shortCounts.get(entry.shortName) || 0) + 1);
  }
  return [...groups.values()].map(entry => {
    const shortName = shortCounts.get(entry.shortName) > 1
      ? entry.modelName.replace(/\s*\((?:low|medium|high|xhigh|extra\s+high|max|minimal|thinking)\)\s*/gi, ' ').trim()
      : entry.shortName;
    const weightedDur = entry.streamDur > 0 ? entry.streamDur : entry.wholeDur;
    const weightedOut = entry.streamDur > 0 ? entry.streamOut : entry.wholeOut;
    const avgTps = weightedDur > 0
      ? Number((weightedOut * 1000 / weightedDur).toFixed(1))
      : (entry.tpsCount > 0 ? Number((entry.tpsSum / entry.tpsCount).toFixed(1)) : null);
    return {
      id: entry.id,
      modelName: entry.modelName,
      shortName,
      requestCount: entry.requestCount,
      totalTokens: entry.totalTokens,
      avgTps,
      costUsd: estimateRequestsCost(entry.requests, rates, pricingOptions)
    };
  }).sort((a, b) => b.totalTokens - a.totalTokens || b.requestCount - a.requestCount || a.shortName.localeCompare(b.shortName));
}

export function pricedSession(parsed, rates, settings, date) {
  const requests = parsed.requests || [];
  const pricingOptions = { pricingMode: settings?.pricingMode || 'standard', date };
  const cost = list => estimateRequestsCost(list, rates, pricingOptions);
  // Honor the parser's generation owner, including null for requests without a turn.
  // Older payloads and checkpoint requests still use their original step index.
  // Ordinary turns price generation requests only; pure compaction turns price checkpoints only.
  // The session total still prices the original request list exactly once.
  const indexed = requests.map(request => ({ request, index: Object.hasOwn(request, 'turnStepIndexStart') ? request.turnStepIndexStart : request.stepIndex }))
    .filter(({ index }) => Number.isInteger(index)).sort((a, b) => a.index - b.index);
  let next = 0;
  const turns = (parsed.turns || []).map(turn => {
    while (next < indexed.length && indexed[next].index < turn.stepIndexStart) next++;
    const isCompactionTurn = turn.isCompactionTurn === true && !turn.requestCount;
    const turnRequests = [];
    while (next < indexed.length && indexed[next].index <= turn.stepIndexEnd) {
      const { request } = indexed[next++];
      if (isAuxSessionRequest(request) === isCompactionTurn) turnRequests.push(request);
    }
    return { ...turn, costUsd: turnRequests.length ? cost(turnRequests) : null };
  });
  const cacheSavingsUsd = estimateCacheSavingsUsd(requests, rates, pricingOptions);
  const modelBreakdown = buildSessionModelBreakdown(requests, rates, pricingOptions);
  return { ...parsed, turns, costUsd: cost(requests), cacheSavingsUsd, modelBreakdown, settings };
}

