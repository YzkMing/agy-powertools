import { contextGenerations, contextSnapshot, modelContexts, priorContextCapacity, shortModelName } from './context.mjs';
import { requestEvents } from './request-events.mjs';
import { isBufferedTailFlush, modelIdentity, robustPeakTps, summarizeTtftValues } from './dashboard.mjs';
import { progressSnapshot, resolveTurnExecution } from './progress-core.mjs';

const cleanPrompt = content => {
  const raw = typeof content === 'string' ? content : '';
  return raw.match(/<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/)?.[1]?.trim() || raw.trim() || '会话';
};
const iso = ms => Number.isFinite(ms) ? new Date(ms).toISOString() : null;
const number = value => Number.isFinite(Number(value)) && Number(value) > 0 ? Number(value) : 0;
const elapsed = (start, end) => Number.isFinite(start) && Number.isFinite(end) && end >= start ? end - start : null;
function extractStepThinking(step) {
  if (!step || typeof step !== 'object') return '';
  const parts = [];
  for (const field of [step.thinking, step.thought, step.thoughts]) {
    if (typeof field === 'string' && field.trim()) parts.push(field.trim());
    else if (Array.isArray(field)) {
      for (const item of field) {
        if (typeof item === 'string' && item.trim()) parts.push(item.trim());
        else if (typeof item?.text === 'string' && item.text.trim()) parts.push(item.text.trim());
      }
    }
  }
  return parts.join('\n\n');
}

function classify(call) {
  const name = call?.name || 'tool';
  const args = Object.fromEntries(Object.entries(call?.args || {}).map(([key, value]) => {
    if (typeof value === 'string' && value.startsWith('"')) { try { value = JSON.parse(value); } catch {} }
    return [key, value];
  }));
  const path = args.Path || args.AbsolutePath || args.DirectoryPath || args.TargetFile || '';
  const file = String(path).replace(/\\/g, '/').replace(/\/+$/, '').split('/').pop() || '';
  let groupKey = 'other', groupLabel = '工具调用', itemLabel = name;
  if (/run_command|command_status/.test(name)) { groupKey = 'commands'; groupLabel = '命令'; itemLabel = args.toolSummary || args.CommandLine || name; }
  else if (/read_file|view_file|list_dir/.test(name)) { groupKey = 'reads'; groupLabel = '文件读取'; itemLabel = file || name; }
  else if (/write_file|edit_file|replace_file/.test(name)) { groupKey = 'edits'; groupLabel = '文件修改'; itemLabel = file || name; }
  else if (/search|find_by_name/.test(name)) { groupKey = 'searches'; groupLabel = '搜索'; itemLabel = args.query || args.Query || args.Pattern || name; }
  return { groupKey, groupLabel, itemLabel: String(itemLabel), detailTitle: args.CommandLine || path || JSON.stringify(args), toolName: name };
}

function countSessionErrors(requests, generations, errors, generationOwners, ownerOf) {
  const failedRequests = requests.filter(r => r.error);
  if (!failedRequests.length || !errors.length) return failedRequests.length + errors.length;

  const failedSteps = new Set(failedRequests.map(r => r.stepIndex).filter(Number.isInteger));
  const unindexedFailures = [];
  const executionTurns = new Map();
  for (const g of generations) {
    const turn = generationOwners.get(g);
    if (g.executionId && turn != null) {
      if (!executionTurns.has(g.executionId)) executionTurns.set(g.executionId, new Set());
      executionTurns.get(g.executionId).add(ownerOf(turn));
    }
    if (!g.error) continue;
    const indices = g.stepIndices.filter(Number.isInteger);
    if (indices.length) {
      for (const index of indices) failedSteps.add(index);
    } else {
      unindexedFailures.push(g);
    }
  }
  const remaining = errors.filter(e => !failedSteps.has(e.stepIndex));
  if (!unindexedFailures.length) return failedRequests.length + remaining.length;

  const normalize = text => text.trim().toLowerCase().replace(/^error:\s*/, '').replace(/\s+/g, ' ');
  const byMessage = new Map();
  for (const error of remaining) {
    const message = normalize(error.message);
    if (!message) continue;
    if (!byMessage.has(message)) byMessage.set(message, []);
    byMessage.get(message).push({ turn: ownerOf(error.stepIndex), matched: false });
  }
  let duplicates = 0;
  // A step-less generation has no request timestamp. Prefer turn evidence from its execution.
  // Without that evidence, match only if the message points to a single turn.
  const pending = [];
  for (const g of unindexedFailures) {
    const matches = byMessage.get(normalize(g.error));
    if (!matches?.length) continue;
    const owners = executionTurns.get(g.executionId);
    if (owners?.size === 1) {
      const match = matches.find(candidate => !candidate.matched && owners.has(candidate.turn));
      if (match) {
        match.matched = true;
        duplicates++;
      }
    } else if (matches.every(candidate => candidate.turn === matches[0].turn)) {
      pending.push(matches);
    }
  }
  for (const matches of pending) {
    const match = matches.find(candidate => !candidate.matched);
    if (match) {
      match.matched = true;
      duplicates++;
    }
  }
  return failedRequests.length + remaining.length - duplicates;
}

export function parseSessionSnapshot({ conversationId, sessions = [], steps = [], database = null, hookEvents = [], execution = null, task = null, includeTranscriptContent = false }) {
  const generations = database?.generations || [];
  const turns = [];
  let turn, modelName = '';
  let latestInput = 0, latestCache = 0, latestOutput = 0;
  let totalInput = 0, totalCache = 0, totalOutput = 0, orphanToolCount = 0;
  let modelTimeMs = 0, timedOutputTokens = 0, generationTimeMs = 0;
  const ttfts = [], toolIntervals = [];
  for (let i = 0; i < steps.length; i++) {
    const step = steps[i];
    const timing = database?.times.get(step.step_index);
    const createdMs = timing?.createdMs ?? (step.created_at ? Date.parse(step.created_at) : null);
    const completedMs = timing?.completedMs ?? timing?.finishedMs ?? null;
    if (step.type === 'USER_INPUT') {
      if (/^Error: The stream was interrupted/i.test(step.content || '')) continue;
      const selected = (step.content || '').match(/changed setting `Model Selection` from .*? to ([^\n]+?)\./);
      if (selected) modelName = selected[1].trim();
      const prompt = cleanPrompt(step.content);
      turn = {
        turnNumber: turns.length + 1, stepIndexStart: step.step_index, stepIndexEnd: step.step_index,
        prompt, promptTitle: prompt.split('\n')[0].slice(0, 90),
        startedAtMs: createdMs, startedAtIso: iso(createdMs), completedAtMs: null, completedAtIso: null,
        durationMs: null, workedDurationMs: null, inputTokens: 0, cacheReadTokens: 0,
        outputTokens: 0, contextTokens: 0, stepCount: 0, toolCalls: [], toolGroups: [],
        assistantPreview: '', status: 'running', _selectedModel: modelName,
        ...(includeTranscriptContent ? { assistantMessages: [], thinkingBlocks: [], errorMessages: [] } : {})
      };
      turns.push(turn);
      continue;
    }
    if (turn) {
      turn.stepCount++;
      turn.stepIndexEnd = step.step_index;
      if (['PLANNER_RESPONSE', 'GENERIC', 'ERROR_MESSAGE'].includes(step.type) && Number.isFinite(completedMs) && completedMs > (turn.completedAtMs || 0)) turn.completedAtMs = completedMs;
    }
    if (step.type === 'PLANNER_RESPONSE') {
      if (turn) {
        turn.status = 'running';
        if (step.model) turn._stepModel = step.model;
      }
      const input = number(step.input_tokens), cached = number(step.cache_read_tokens), output = number(step.output_tokens);
      totalInput += input; totalCache += cached; totalOutput += output;
      if (turn) {
        turn.inputTokens += input; turn.cacheReadTokens += cached; turn.outputTokens += output;
      }
      if (input + cached + output) {
        latestInput = input; latestCache = cached; latestOutput = output;
        if (turn) turn.contextTokens = input + cached;
      }
      if (turn && step.content) turn.assistantPreview = step.content.slice(0, 240);
      if (turn && includeTranscriptContent) {
        if (typeof step.content === 'string' && step.content.trim()) turn.assistantMessages.push(step.content.trim());
        const stepThinking = extractStepThinking(step);
        if (stepThinking) turn.thinkingBlocks.push(stepThinking);
      }
      const duration = elapsed(createdMs, timing?.finishedMs ?? timing?.completedMs);
      const ttft = elapsed(createdMs, timing?.viewableMs);
      if (output > 0) {
        modelTimeMs += duration ?? 0;
        const streamMs = elapsed(timing?.viewableMs, timing?.finishedMs);
        if (streamMs > 0) {
          timedOutputTokens += output;
          generationTimeMs += streamMs;
          if (ttft !== null) ttfts.push(ttft);
        }
      }
      const calls = Array.isArray(step.tool_calls) ? step.tool_calls : [];
      for (let c = 0; c < calls.length; c++) {
        const result = steps[i + 1 + c];
        const content = result?.type === 'GENERIC' ? result.content || '' : '';
        const resultTiming = database?.times.get(result?.step_index);
        const matchTime = label => { const m = content.match(new RegExp(`${label}:\\s*([^\\r\\n]+)`)); return m ? Date.parse(m[1]) : null; };
        const start = resultTiming?.startedMs ?? matchTime('Created At');
        const end = resultTiming?.completedMs ?? matchTime('Completed At');
        const durationMs = elapsed(start, end);
        if (durationMs !== null) toolIntervals.push([start, end]);
        if (turn) {
          if (Number.isFinite(end) && end > (turn.completedAtMs || 0)) turn.completedAtMs = end;
          let toolStatus;
          if (includeTranscriptContent) {
            const rawStatus = String(result?.status || '').trim().toLowerCase();
            if (result?.type === 'ERROR_MESSAGE' || rawStatus === 'error' || rawStatus === 'failed' || /Command exited with code [1-9]/i.test(content)) {
              toolStatus = 'error';
            } else if (result?.type === 'GENERIC' || Number.isFinite(end)) {
              toolStatus = 'ok';
            } else if (Number.isFinite(start)) {
              toolStatus = 'running';
            } else {
              toolStatus = 'recorded';
            }
          }
          turn.toolCalls.push({
            id: `step-${step.step_index}-tool-${c}`, stepIndex: step.step_index, ...classify(calls[c]),
            startedAtIso: iso(start), completedAtIso: iso(end), durationMs,
            outputPreview: content.replace(/^(Created At|Completed At):[^\r\n]*[\r\n]+/gm, '').slice(0, 1600),
            ...(includeTranscriptContent ? { status: toolStatus } : {})
          });
        } else {
          orphanToolCount++;
        }
      }
      if (turn && !calls.length && step.content) turn.status = 'complete';
    }
    if (turn && step.type === 'ERROR_MESSAGE') {
      turn.status = 'error';
      if (includeTranscriptContent && typeof step.content === 'string' && step.content.trim()) {
        turn.errorMessages.push(step.content.trim());
      }
    }
  }
  // Resolve request ownership against the transcript's ordered, disjoint turn ranges.
  const generationsByTurn = new Map();
  const generationOwners = new Map();
  function ownerOf(index) {
    if (!Number.isInteger(index)) return -1;
    let lo = 0, hi = turns.length;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (turns[mid].stepIndexEnd < index) lo = mid + 1;
      else hi = mid;
    }
    return turns[lo]?.stepIndexStart <= index ? lo : -1;
  }
  for (const generation of generations) {
    let owner = -1;
    for (const index of generation.stepIndices || []) {
      const candidate = ownerOf(index);
      if (candidate >= 0 && (owner < 0 || candidate < owner)) owner = candidate;
    }
    if (owner < 0) continue;
    const turn = turns[owner];
    generationOwners.set(generation, turn.stepIndexStart);
    if (!generationsByTurn.has(turn)) generationsByTurn.set(turn, []);
    generationsByTurn.get(turn).push(generation);
  }
  const checkpointsByTurn = new Map();
  for (const cp of database?.checkpointRequests || []) {
    const owner = ownerOf(cp.stepIndex);
    const t = turns[owner];
    if (!t || generationsByTurn.has(t) || t.inputTokens || t.cacheReadTokens || t.outputTokens || t.assistantPreview || t.toolCalls.length) continue;
    if (!checkpointsByTurn.has(t)) checkpointsByTurn.set(t, []);
    checkpointsByTurn.get(t).push(cp);
  }
  const generationSpeeds = new Map();
  const requests = requestEvents(database, conversationId, generationOwners, generationSpeeds);
  const checkpointModels = new Map();
  let precedingModel = '';
  for (const t of turns) {
    const turnGens = generationsByTurn.get(t) || [];
    const checkpoints = checkpointsByTurn.get(t) || [];
    const compact = checkpoints.length > 0;
    const usage = compact ? checkpoints : turnGens;
    const fallback = t._selectedModel || precedingModel;
    const rawModels = usage.map(g => {
      if (compact && !g.modelName && fallback) checkpointModels.set(g.stepIndex, fallback);
      return g.modelName || (compact ? fallback : '');
    }).filter(Boolean);
    const models = [];
    const shortModels = [];
    const seenShorts = new Set();
    for (const m of rawModels) {
      if (!models.includes(m)) models.push(m);
      const sm = shortModelName(m);
      if (sm && !seenShorts.has(sm)) {
        seenShorts.add(sm);
        shortModels.push(sm);
      }
    }
    const fallbackModel = compact ? fallback : t._stepModel || modelName || '';
    t.modelName = rawModels.at(-1) || fallbackModel;
    t.models = models.length ? models : (t.modelName ? [t.modelName] : []);
    t.shortModel = shortModels.length ? shortModels.join(' → ') : (t.modelName ? shortModelName(t.modelName) : '');
    // Database generation evidence is resolved against the checkpoint step, not the generation's turn owner.
    precedingModel = t._stepModel || precedingModel;

    let genInput = 0, genCache = 0, genOutput = 0, genThinking = 0;
    for (const g of usage) {
      genInput += number(g.inputTokens);
      genCache += number(g.cacheReadTokens);
      genOutput += number(g.outputTokens);
      genThinking += number(g.thinkingTokens);
    }
    if (!compact && (!turnGens.length || (genInput + genCache + genOutput === 0 && (t.inputTokens + t.cacheReadTokens + t.outputTokens > 0)))) {
      genInput = t.inputTokens;
      genCache = t.cacheReadTokens;
      genOutput = t.outputTokens;
      genThinking = 0;
    }
    t.inputTokens = genInput;
    t.newInputTokens = genInput;
    t.cacheReadTokens = genCache;
    t.totalInputTokens = genInput + genCache;
    t.outputTokens = genOutput;
    t.thinkingTokens = genThinking;
    t.cacheHitPercent = t.totalInputTokens > 0 ? Number((genCache / t.totalInputTokens * 100).toFixed(1)) : null;
    t.requestCount = turnGens.length;

    let sumOut = 0, sumDur = 0;
    for (const g of turnGens) {
      if (!(g.outputTokens > 0)) continue;
      const dur = generationSpeeds.get(g)?.tpsDurationMs;
      if (dur != null && dur > 0) {
        sumOut += g.outputTokens;
        sumDur += dur;
      }
    }
    t.tps = sumDur > 0 ? Number((sumOut * 1000 / sumDur).toFixed(1)) : null;
    if (compact) {
      t.isCompactionTurn = true;
      t.compactionCount = checkpoints.length;
      const durations = checkpoints.map(cp => cp.durationMs).filter(Number.isFinite);
      t.compactionDurationMs = durations.length ? durations.reduce((sum, ms) => sum + ms, 0) : null;
      for (const cp of checkpoints) {
        const timing = database.times.get(cp.stepIndex);
        const end = timing?.completedMs ?? timing?.finishedMs;
        if (Number.isFinite(end) && end > (t.completedAtMs ?? -Infinity)) t.completedAtMs = end;
      }
      if (t.status === 'running' && t.completedAtMs != null) t.status = 'complete';
    }
    delete t._stepModel;
    delete t._selectedModel;
  }
  if (turns.length) turns[turns.length - 1] = resolveTurnExecution(turns.at(-1), execution, conversationId, steps);
  for (let i = 0; i < turns.length; i++) {
    const t = turns[i];
    if (i < turns.length - 1 && t.status === 'running') t.status = 'stopped';
    t.completedAtIso = iso(t.completedAtMs);
    t.workedDurationMs = elapsed(t.startedAtMs, t.completedAtMs);
    t.durationMs = t.compactionDurationMs ?? t.workedDurationMs;
    const groups = new Map();
    for (const call of t.toolCalls) {
      if (!groups.has(call.groupKey)) groups.set(call.groupKey, { groupKey: call.groupKey, groupLabel: call.groupLabel, items: [] });
      groups.get(call.groupKey).items.push(call);
    }
    t.toolGroups = [...groups.values()];
  }
  let toolTimeMs = 0, interval = null;
  for (const next of toolIntervals.sort((a, b) => a[0] - b[0])) {
    if (!interval || next[0] > interval[1]) { if (interval) toolTimeMs += interval[1] - interval[0]; interval = [...next]; }
    else interval[1] = Math.max(interval[1], next[1]);
  }
  if (interval) toolTimeMs += interval[1] - interval[0];
  const latestGen = contextGenerations(generations).at(-1);
  if (latestGen?.modelName) modelName = latestGen.modelName;
  const timedGenerations = generations.filter(g => Number.isFinite(g.ttftMs) || Number.isFinite(g.streamingMs) || generationSpeeds.get(g)?.stepDurationMs);
  const bufferedTtfts = [];
  if (timedGenerations.length) {
    modelTimeMs = generationTimeMs = timedOutputTokens = 0;
    ttfts.length = 0;
    for (const g of timedGenerations) {
      const speed = generationSpeeds.get(g);
      const durationMs = speed?.stepDurationMs ?? (number(g.ttftMs) + number(g.streamingMs));
      modelTimeMs += durationMs;
      const decodeMs = speed?.stepDurationMs ? speed.tpsDurationMs : g.streamingMs;
      if (!(g.outputTokens > 0 && decodeMs > 0)) continue;
      generationTimeMs += decodeMs;
      timedOutputTokens += g.outputTokens;
      const ttft = speed?.ttftMs ?? g.ttftMs;
      if (!(ttft > 0)) continue;
      const pool = isBufferedTailFlush(g.outputTokens, speed?.streamingMs ?? g.streamingMs, durationMs) ? bufferedTtfts : ttfts;
      pool.push(ttft);
    }
  }
  for (const cp of database?.checkpointRequests || []) {
    modelTimeMs += number(cp.durationMs);
  }
  const context = contextSnapshot(latestGen, latestInput + latestCache, database?.latestCheckpoint || null, priorContextCapacity(latestGen, generations));
  const multiModel = modelContexts(database?.generations || [], database?.checkpointSteps || [], context);
  for (const request of requests) {
    if (!request.model && (request.kind === 'checkpoint' || request.kind === 'compaction')) {
      request.model = checkpointModels.get(request.stepIndex) || '';
    }
  }
  let requestInput = 0, requestCache = 0, requestOutput = 0;
  for (const r of requests) {
    requestInput += number(r.inputTokens);
    requestCache += number(r.cacheReadTokens);
    requestOutput += number(r.outputTokens);
  }
  if (requestInput + requestCache + requestOutput > 0) {
    totalInput = requestInput;
    totalCache = requestCache;
    totalOutput = requestOutput;
  }
  const totalInputAndCache = totalInput + totalCache;
  const errors = steps.filter(s => s.type === 'ERROR_MESSAGE').map(s => ({ id: `step-${s.step_index}`, timestampMs: database?.times.get(s.step_index)?.createdMs ?? Date.parse(s.created_at), message: s.content || '', stepIndex: s.step_index }));
  const isAuxRequest = r => r?.kind === 'compaction' || r?.role === 'compaction' || r?.kind === 'checkpoint' || r?.role === 'checkpoint';
  const decodeRequests = requests.filter(r => !isAuxRequest(r));
  const speeds = decodeRequests.filter(r => r.outputTokens > 0 && Number.isFinite(r.tps) && r.tps > 0).map(r => r.tps);
  const requestsByModel = new Map();
  for (const r of decodeRequests) {
    const id = modelIdentity(r.model).id || '__unknown__';
    if (!requestsByModel.has(id)) requestsByModel.set(id, []);
    requestsByModel.get(id).push(r);
  }
  let peakTps = null;
  for (const group of requestsByModel.values()) {
    const groupPeak = robustPeakTps(group);
    if (groupPeak != null && (peakTps == null || groupPeak > peakTps)) peakTps = groupPeak;
  }
  return {
    conversationId, sessions, modelName: modelName || '未知模型', workspace: database?.workspace || null, hookEventsCount: hookEvents.length,
    contextWindow: {
      ...context,
      ...multiModel,
      inputTokens: latestGen?.inputTokens ?? latestInput,
      cacheReadTokens: latestGen?.cacheReadTokens ?? latestCache,
      outputTokens: latestGen?.outputTokens ?? latestOutput
    },
    telemetry: {
      turnCount: turns.length, stepCount: steps.length,
      modelTimeMs: modelTimeMs || null, toolTimeMs: toolIntervals.length ? toolTimeMs : null,
      ...summarizeTtftValues(ttfts, bufferedTtfts),
      tps: generationTimeMs > 0 ? Number((timedOutputTokens * 1000 / generationTimeMs).toFixed(1)) : null,
      peakTps,
      latestTps: speeds.at(-1) ?? null, requestCount: requests.length,
      errorCount: countSessionErrors(requests, generations, errors, generationOwners, ownerOf),
      thinkingTokens: requests.reduce((n, r) => n + r.thinkingTokens, 0),
      toolCount: turns.reduce((n, t) => n + t.toolCalls.length, 0) + orphanToolCount,
      timedOutputTokens, generationTimeMs: generationTimeMs || null,
      totalTokens: totalInputAndCache + totalOutput, inputTokens: totalInput,
      cacheReadTokens: totalCache, outputTokens: totalOutput,
      cacheHitPercent: totalInputAndCache > 0 ? Number((totalCache / totalInputAndCache * 100).toFixed(1)) : null
    }, turns, requests, errors, progress: progressSnapshot(task, conversationId, turns, steps, Date.now(), database, execution)
  };
}
