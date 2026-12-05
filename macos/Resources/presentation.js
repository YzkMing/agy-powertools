// Swift owns IO; these calculations run in Antigravity's existing renderer.
(() => {
  const calls = new Map();
  const nativeHost = globalThis.__agyPowertoolsNativeHost;
  globalThis.__agyPowertoolsHost = payload => {
    const request = JSON.parse(payload);
    calls.set(request.id, { method: request.method, at: Date.now() });
    for (const [id, call] of calls) if (Date.now() - call.at > 30000) calls.delete(id);
    nativeHost(payload);
  };
  const rates = [...baseline, ...partnerBaseline];
  const hydrate = snapshot => {
    if (snapshot.database) {
      snapshot.database.times = new Map(Object.entries(snapshot.database.times || {}).map(([key, val]) => [Number(key), val]));
    }
    return snapshot;
  };
  globalThis.__agyNativeReceive = (id, reply) => {
    const call = calls.get(id);
    calls.delete(id);
    try {
      if (!reply?.error && call?.method === 'state') {
        const parsed = parseSessionSnapshot(hydrate(reply.snapshot));
        reply = { ...pricedSession(parsed, rates, reply.settings), fxRate: reply.fxRate, fxRates: reply.fxRates, stateRev: reply.stateRev,
          isRemoteSsh: Boolean(reply.isRemoteSsh), sshHost: reply.sshHost || '' };
      } else if (!reply?.error && call?.method === 'session.exportMarkdown' && reply.snapshot) {
        const parsed = parseSessionSnapshot({ ...hydrate(reply.snapshot), includeTranscriptContent: true });
        if (!parsed.turns.length) throw new Error('当前会话暂无可导出的内容');
        const title = reply.title?.trim() || parsed.turns[0]?.promptTitle || '';
        const now = new Date();
        reply = { ok: true, markdown: globalThis.__agyFormatMarkdown.formatConversationMarkdown(parsed, { ...reply.options, title, now }),
          filename: globalThis.__agyFormatMarkdown.buildExportFilename(title, parsed.conversationId, now), turnCount: parsed.turns.length };
      } else if (!reply?.error && call?.method === 'dashboard') {
        const opts = { pricingMode: reply.pricingMode };
        reply.requests = reply.requests.map(r => ({ ...r, costUsd: estimateCost(r, rates, opts) }));
        reply.errors = reply.requests.flatMap(r => [
          ...(r.error ? [r] : []),
          ...(r.retryErrors || []).filter(error => error && error !== r.error)
            .map((error, index) => ({ ...r, id: `${r.id}:retry:${index}`, status: 'error', error }))
        ]);
        reply.totalErrors = reply.errors.length;
        const days = new Map();
        for (const request of reply.requests) {
          if (!(request.timestampMs > 0)) continue;
          const date = new Date(request.timestampMs);
          const key = `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
          const day = days.get(key) || { date: key, requests: 0, tokens: 0 };
          day.requests++;
          day.tokens += request.inputTokens + request.cacheReadTokens + request.outputTokens;
          days.set(key, day);
        }
        reply.days = [...days.values()];
        reply.pricing = { rates, status: 'snapshot', checkedAt: verifiedAt, mode: reply.pricingMode };
        if (reply.truncated) {
          reply.notice = [reply.notice, reply.isRemoteSsh
            ? '为限制内存，仅展示最近 20,000 条请求；原始记录保留在远端。'
            : '为限制内存，仅展示最近 20,000 条请求；原始记录保留在对应设备。'].filter(Boolean).join(' ');
        }
      } else if (!reply?.error && call?.method === 'subagents.stats') {
        const items = {};
        for (const [cid, raw] of Object.entries(reply.snapshots)) {
          const parsed = parseSessionSnapshot(hydrate(raw));
          items[cid] = summarizeSubagentSession(parsed, rates, { pricingMode: reply.pricingMode });
        }
        reply = { items };
      }
    } catch (error) {
      reply = { error: `Native presentation: ${error.message}` };
    }
    globalThis.__agyPowertoolsReceive?.(id, reply);
  };
})();
