export function parsePair(raw) {
  let input;
  try {
    input = JSON.parse(raw);
  } catch {}
  if (
    !input ||
    !/^https:\/\/[\d.]+:\d{1,5}$/.test(input.address) ||
    !/^[a-f0-9]{64}$/.test(input.fingerprint) ||
    !/^[a-f0-9]{32}$/.test(input.code)
  )
    throw Error('配对信息不完整，请从电脑重新复制或扫码');
  if (input.expiresAt && Date.parse(input.expiresAt) < Date.now())
    throw Error('配对码已过期，请在电脑重新生成');
  // Never forward or save network credentials from legacy QR codes.
  return { address: input.address, fingerprint: input.fingerprint, code: input.code };
}
export function actions(thread, online) {
  if (online && thread?.macSubmit && !thread.metadataOnly && !thread.ready) {
    if (thread.windowLinked && thread.windowBusy) {
      const verified = !!thread.windowTurnId && !thread.openingDesktop;
      return { send: verified && thread.windowDraft === false ? 'window-follow-up' : null,
        queue: verified && thread.protocolQueue === true, interrupt: verified,
        model: false, attachments: false };
    }
    return { send: thread.recordedActivity || thread.windowBlocked ? null : 'start', model: !thread.windowLinked, attachments: true };
  }
  const cap =
    online && thread?.ready && thread.connectionMode !== 'offline' && !thread.metadataOnly
      ? thread.capabilities || {}
      : {};
  const active = !!thread?.activeTurnId;
  return {
    ...cap,
    send: active ? (cap.steer ? 'steer' : null) : cap.start ? 'start' : null,
    interrupt: active && cap.interrupt,
    compact: !active && cap.compact,
  };
}
export function historyOnly(thread) {
  return {
    id: thread.id,
    name: thread.name,
    turns: thread.turns,
    historyReady: true,
    ready: false,
    connectionMode: 'offline',
  };
}
export function requestFor(profile, signal) {
  return async (
    path,
    { data, file, method = data || file ? 'POST' : 'GET', binary = false, key, abort = signal } = {}
  ) => {
    const headers = {
      'x-codex-web': '1',
      'x-address': profile.address,
      'x-fingerprint': profile.fingerprint,
    };
    if (profile.token) headers.authorization = 'Bearer ' + profile.token;
    if (key) headers['idempotency-key'] = key;
    let response;
    try {
      response = await fetch('/v1/' + path, {
        headers,
        method,
        body: file ?? JSON.stringify(data),
        signal: abort,
        redirect: 'error',
        credentials: 'same-origin',
      });
    } catch (e) {
      if (abort?.aborted) throw e;
      throw Error(method === 'GET' ? '无法连接网页服务' : '未收到回执，请先核对电脑状态，避免重复操作');
    }
    if (response.ok && binary) return response.blob();
    const result = await response.json();
    if (!response.ok) throw Object.assign(Error(result.error), { status: response.status });
    return result;
  };
}
export function visibleRows(turn) {
  const rows = [...(turn.timeline || [])];
  if (turn.input && !rows.some((r) => r.type === 'user')) rows.unshift({ type: 'user', text: turn.input });
  if (!rows.some((r) => r.type === 'message'))
    for (const text of turn.agentMessages || []) rows.push({ type: 'message', text });
  return rows;
}

export function cache(profile, mode, id, value) {
  if (mode !== 'clear' && (!profile.remember || profile.cacheHistory === false)) return Promise.resolve();
  return new Promise((resolve, reject) => {
    const request = indexedDB.open('codex-remote', 1);
    request.onupgradeneeded = () => request.result.createObjectStore('history');
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result,
        tx = db.transaction('history', mode === 'read' ? 'readonly' : 'readwrite');
      const store = tx.objectStore('history'),
        prefix = profile.id + '/',
        key = prefix + id;
      if (mode === 'catalog') {
        const allowed = new Set(value.map((row) => prefix + 'chat/' + row.id));
        const chats = prefix + 'chat/';
        const cursor = store.openKeyCursor(IDBKeyRange.bound(chats, chats + '\uffff'));
        cursor.onsuccess = () => {
          const entry = cursor.result;
          if (!entry) return;
          if (!allowed.has(entry.key)) store.delete(entry.key);
          entry.continue();
        };
      }
      const op =
        mode === 'read'
          ? store.get(key)
          : mode === 'clear'
            ? store.delete(IDBKeyRange.bound(prefix, prefix + '\uffff'))
            : store.put(value, key);
      tx.oncomplete = () => resolve(op.result);
      tx.onabort = () => reject(tx.error);
      db.close();
    };
  });
}
export const el = (tag, text, cls) => {
  const node = document.createElement(tag);
  if (text != null) node.textContent = text;
  if (cls) node.className = cls;
  return node;
};
export const btn = (text, click, cls) => {
  const node = el('button', text, cls);
  node.type = 'button';
  node.onclick = click;
  return node;
};
export function select(options, current) {
  const node = el('select');
  for (const row of options) {
    const [id, title] = Array.isArray(row) ? row : [row, row];
    node.add(new Option(title, id, false, id === current));
  }
  return node;
}
export async function loadScript(src) {
  await new Promise((resolve, reject) => {
    const script = el('script');
    script.src = src;
    script.onload = resolve;
    script.onerror = () => reject(Error('浏览器组件加载失败'));
    document.head.append(script);
  });
}

// A delta is only applicable to the exact previous live window. Never fill
// gaps from IndexedDB, which may belong to a much older runtime.
export function mergeWindow(state, previous) {
  if (!Array.isArray(state?.threads)) return null;
  if (state.sync == null) return state;
  if (!previous || !previous.deviceId || previous.deviceId !== state.deviceId ||
      previous.version !== state.baseVersion || !Number.isSafeInteger(state.version) ||
      state.version <= previous.version) return null;
  if (state.sync === 'idle') {
    if (state.threads.length || previous.threads.length !== 1 || previous.threads[0].metadataOnly) return null;
    return { ...state, threads: previous.threads };
  }
  if (state.threads.length !== 1) return null;
  if (state.sync === 'stream') {
    const patch = state.threads?.[0], prior = previous?.threads?.[0];
    if (!prior?.ready || !prior.streaming || prior.connectionMode !== 'appServer' ||
        previous.version !== state.baseVersion || previous.deviceId !== state.deviceId ||
        !prior.activeTurnId || patch?.id !== prior.id || patch.activeTurnId !== prior.activeTurnId ||
        typeof patch.streamReply !== 'string') return null;
    return { ...state, threads: [{ ...prior, streamReply: patch.streamReply }] };
  }
  if (state.sync === 'window') {
    const patch = state.threads?.[0];
    const prior = previous?.threads?.[0];
    if (previous?.version !== state.baseVersion || previous?.deviceId !== state.deviceId ||
        !prior?.windowLinked || !prior.windowBusy || prior.ready || prior.id !== patch?.id ||
        !patch.windowLinked || !patch.windowBusy || patch.connectionMode !== 'window') return null;
    return { ...state, threads: [{ ...prior, windowReply: patch.windowReply,
      windowMinimized: patch.windowMinimized === true,
      windowBlocked: true, windowDraft: patch.windowDraft, recordedActivity: patch.recordedActivity,
      connectionNotice: patch.connectionNotice }] };
  }
  if (state.sync !== 'delta') return null;
  const threads = [];
  for (const row of state.threads) {
    if (row.metadataOnly) {
      threads.push(row);
      continue;
    }
    const prior = previous.threads.find((t) => t.id === row.id && !t.metadataOnly);
    if (!prior || !Array.isArray(row.turns) || !Array.isArray(row.turnOrder)) return null;
    const ids = new Set(row.turnOrder);
    if (ids.size !== row.turnOrder.length || new Set(row.turns.map(t => t.id)).size !== row.turns.length ||
        row.turns.some(t => !ids.has(t.id))) return null;
    const turns = new Map((prior.turns || []).map((t) => [t.id, t]));
    for (const turn of row.turns) turns.set(turn.id, turn);
    if (!row.turnOrder?.every((id) => turns.has(id))) return null;
    const same = prior && !row.turns?.length && prior.turns?.length === row.turnOrder.length &&
      row.turnOrder.every((id, index) => prior.turns[index].id === id);
    threads.push({ ...row, turns: same ? prior.turns : row.turnOrder.map((id) => turns.get(id)) });
  }
  return { ...state, threads };
}
