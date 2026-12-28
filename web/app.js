import {
  parsePair,
  mergeWindow,
  actions,
  historyOnly,
  requestFor,
  visibleRows,
  cache,
  el,
  btn,
  select,
  loadScript,
} from './core.js';
import { dictate, endVoice, speaking, prepareOffline } from './voice.js';
import { markdown, preview } from './preview.js';

const $ = (id) => document.getElementById(id);
const modal = $('modal'),
  draft = $('draft'),
  historyView = $('history');
const operationId = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(16)), (n) => n.toString(16).padStart(2, '0')).join('');
const accessMode = document.querySelector('meta[name="codex-access"]')?.content;
const passwordMode = accessMode === 'password';
let lanPeer, lockedProfile;
let profiles = [];
try {
  const stored = JSON.parse(localStorage.codexRemoteProfiles || '[]');
  if (Array.isArray(stored))
    profiles = stored.filter((p) => p?.token && p.remember && Array.isArray(p.addresses));
} catch {}
let current, cleanup, toastTimer;
function toast(text, timeout = 4700) {
  const box = $('toast');
  (modal.open ? modal : document.body).append(box);
  box.textContent = text;
  box.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (box.hidden = true), timeout);
}
function report(e) {
  if (e.name !== 'AbortError') toast(e.message);
}
function show(title, wide = false) {
  cleanup?.();
  cleanup = null;
  $('dialogTitle').textContent = title;
  const out = el('div');
  $('content').replaceChildren(out);
  modal.classList.toggle('preview', wide);
  if (!modal.open) modal.showModal();
  return out;
}
$('close').onclick = () => modal.close();
modal.onclose = () => {
  cleanup?.();
  cleanup = null;
};
function persist() {
  try {
    localStorage.codexRemoteProfiles = JSON.stringify(profiles.filter((p) => p.remember));
  } catch {
    toast('浏览器未能保存授权，请检查网站存储权限');
  }
}
function save(s, key, value) {
  if (current === s) cache(s.p, 'write', key, value).catch(() => toast('本机缓存空间不足'));
}
function rememberAddress(p, a) {
  if (/^https:\/\/[0-9.]+:\d+$/.test(a) && !p.addresses.includes(a)) p.addresses.push(a);
}
function forget(p) {
  if (!profiles.includes(p)) return;
  profiles.splice(profiles.indexOf(p), 1);
  persist();
  cache(p, 'clear').catch(report);
}
function saved() {
  $('saved').replaceChildren(...profiles.map((p) => btn('连接 ' + p.name, () => openComputer(p), 'item')));
}
function leave() {
  lockedProfile = null;
  $('password').value = '';
  $('unlockForm').hidden = true;
  $('pairForm').hidden = false;
  endVoice(true);
  modal.close();
  clearTimeout(current?.retryTimer);
  clearTimeout(current?.openTimer);
  current?.abort.abort();
  current?.observer?.disconnect();
  clearImages();
  current = null;
  $('workspace').hidden = true;
  $('workspace').classList.remove('open');
  $('welcome').hidden = false;
  for (const id of ['threads', 'log', 'controls', 'extras', 'content', 'speech', 'title', 'computer'])
    $(id).replaceChildren();
  draft.value = '';
  $('pairError').textContent = '';
  saved();
}
$('pairForm').onsubmit = async (e) => {
  e.preventDefault();
  $('connect').disabled = true;
  $('pairError').textContent = '';
  try {
    if (lanPeer && !/^\d{8}$/.test($('pairData').value.trim())) throw Error('请输入 Mac 上显示的 8 位配对码');
    const { address, fingerprint, code } = lanPeer
      ? { ...lanPeer, code: $('pairData').value.trim() }
      : parsePair($('pairData').value);
    $('pairData').value = '';
    const result = await requestFor({ address, fingerprint })('pair', {
      data: { code, name: '网页控制端', ...(lanPeer ? { remember: $('remember').checked } : {}) },
    });
    const p = {
      id: operationId(),
      token: result.token,
      name: result.deviceName || 'Codex 电脑',
      deviceId: result.deviceId,
      fingerprint,
      address,
      addresses: [address],
      remember: $('remember').checked,
      cacheHistory: !lanPeer,
    };
    if (lanPeer && p.remember) {
      for (const old of [...profiles]) if (old.fingerprint === fingerprint) forget(old);
    }
    profiles.push(p);
    persist();
    openComputer(p);
  } catch (e) {
    $('pairError').textContent = e.message;
  } finally {
    $('connect').disabled = false;
  }
};
async function readQr(source) {
  const canvas = el('canvas');
  const w = source.videoWidth || source.width,
    h = source.videoHeight || source.height;
  if (!w || !h) return false;
  const ratio = Math.min(1, 1500 / Math.max(w, h));
  canvas.width = w * ratio;
  canvas.height = h * ratio;
  const ctx = canvas.getContext('2d');
  ctx.drawImage(source, 0, 0, canvas.width, canvas.height);
  const qr = window.jsQR(
    ctx.getImageData(0, 0, canvas.width, canvas.height).data,
    canvas.width,
    canvas.height
  );
  if (!qr) return false;
  const data = parsePair(qr.data);
  $('pairData').value = JSON.stringify(data);
  modal.close();
  $('pairError').textContent = '请核对目标地址 ' + data.address + '，然后连接';
  return true;
}
$('qrFile').onclick = () => $('qrInput').click();
$('qrInput').onchange = async (e) => {
  try {
    const file = e.target.files[0];
    e.target.value = '';
    if (!file) return;
    if (!window.jsQR) await loadScript('/qr.js');
    const bitmap = await createImageBitmap(file);
    try {
      if (!(await readQr(bitmap))) throw Error('没有找到二维码');
    } finally {
      bitmap.close();
    }
  } catch (e) {
    report(e);
  }
};
$('scanBtn').onclick = async () => {
  const out = show('扫描电脑配对码'),
    video = el('video');
  video.muted = true;
  video.playsInline = true;
  out.append(video);
  try {
    if (!window.jsQR) await loadScript('/qr.js');
    const stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } });
    const stop = () => stream.getTracks().forEach((t) => t.stop());
    if (!modal.open || !out.isConnected) {
      stop();
      return;
    }
    let timer;
    cleanup = () => {
      clearTimeout(timer);
      stop();
    };
    video.srcObject = stream;
    await video.play();
    while (modal.open && out.isConnected && !document.hidden) {
      if (await readQr(video)) return;
      await new Promise((resolve) => (timer = setTimeout(resolve, 200)));
    }
    stop();
  } catch (e) {
    cleanup?.();
    out.replaceChildren(el('p', '无法扫码，请检查相机权限或导入二维码图片'));
  }
};

function promptPassword(p) {
  leave();
  lockedProfile = p;
  $('pairForm').hidden = true;
  $('unlockForm').hidden = false;
  $('pairedName').textContent = p.name + ' 已配对。请输入访问密码继续。';
  $('account').value = p.name;
  $('loginError').textContent = '';
}
$('backToPair').onclick = leave;
$('unlockForm').onsubmit = async event => {
  event.preventDefault();
  const p = lockedProfile;
  if (!p || !passwordMode) return;
  $('unlock').disabled = true;
  $('loginError').textContent = '';
  try {
    await requestFor(p)('unlock', {data:{password:$('password').value}});
    if (lockedProfile === p) await openComputer(p);
  } catch (e) {
    if (lockedProfile !== p) return;
    $('password').value = '';
    if (e.status === 401) {
      forget(p);
      leave();
      $('pairError').textContent = '设备授权已失效，请重新配对';
    } else $('loginError').textContent = e.message;
  } finally {
    $('unlock').disabled = false;
  }
};
async function openComputer(p) {
  leave();
  if (passwordMode) {
    lockedProfile = p;
    try {
      await requestFor(p)('access');
    } catch (e) {
      if (lockedProfile !== p) return;
      if (e.status === 423) return promptPassword(p);
      if (e.status === 401) forget(p);
      leave();
      $('pairError').textContent = e.message;
      return;
    }
    if (lockedProfile !== p) return;
    lockedProfile = null;
  }
  $('welcome').hidden = true;
  $('workspace').hidden = false;
  $('computer').textContent = '▣　' + p.name + '　⌄';
  $('search').value = '';
  const abort = new AbortController();
  const s = (current = {
    p,
    abort,
    api: requestFor(p, abort.signal),
    rows: [],
    drafts: new Map(),
    meta: new Map(),
    epoch: 0,
    online: false,
    usage: {},
    cached: new Map(),
  });
  render(s);

  const rows = await cache(p, 'read', 'catalog').catch(() => null);
  if (s !== current) return;
  s.rows = rows || [];
  renderRail(s);
  if (s.rows.length) loadCached(s, s.rows.find((r) => r.id === p.last) || s.rows[0]);
  synchronize(s);
}
function revoked(s, error) {
  if (s !== current) return true;
  if (error.status === 423 && passwordMode) {
    promptPassword(s.p);
    return true;
  }
  if (error.status !== 401) return false;
  forget(s.p);
  leave();
  $('pairError').textContent = '电脑已撤销授权，请重新配对';
  return true;
}
let railState;
function renderRail(s) {
  const filter = $('search').value.trim().toLowerCase();
  const drafts = new Set();
  for (const [id, d] of s.drafts) {
    if (id && id !== s.id && (d.text.trim() || d.files.length || d.skill)) drafts.add(id);
  }
  const key = JSON.stringify([
    s.id, s.online, filter, [...drafts],
    Array.from(s.meta, ([id, t]) => [id, waiting(t), isWorking(t)]),
  ]);
  const rail = $('threads');
  if (railState?.rows === s.rows && railState.key === key) return;
  const list = document.createDocumentFragment();
  let group;
  for (const row of s.rows) {
    if (!(row.name + ' ' + (row.groupName || '')).toLowerCase().includes(filter)) continue;
    if (group !== (row.groupId || 'other')) {
      group = row.groupId || 'other';
      list.append(el('small', row.groupName || '聊天'));
    }
    const meta = s.meta.get(row.id);
    const label = waiting(meta) ? '◆ ' : isWorking(meta) ? '● ' : '';
    const button = btn(label + row.name, () => choose(s, row), s.id === row.id ? 'selected' : '');
    if (drafts.has(row.id)) button.prepend(el('span', '草稿 ', 'draft-label'));
    button.title = row.name;
    list.append(button);
  }
  if (!list.children.length)
    list.append(el('p', filter ? '没有匹配的聊天' : s.online ? '暂无已授权聊天' : '等待连接电脑'));
  rail.replaceChildren(list);
  railState = { rows: s.rows, key };
}
function switchDraft(s, id) {
  if (s.id === id) return;
  endVoice(true);
  modal.close();
  if (s.id) s.draft.text = draft.value;
  s.id = id;
  s.lastSync = null;
  s.thread = null;
  s.controlKey = null;
  s.logKey = null;
  s.draft = s.drafts.get(id) || { text: '', files: [] };
  s.drafts.set(id, s.draft);
  draft.value = s.draft.text;
  resize();
}
async function loadCached(s, row) {
  switchDraft(s, row.id);
  render(s);
  const cached = await cache(s.p, 'read', 'chat/' + row.id).catch(() => null);
  if (s === current && s.id === row.id && !s.thread && cached) {
    s.thread = historyOnly(cached);
    render(s);
  }
}
function choose(s, row) {
  if (s.busy) return toast('请等待当前操作结束');
  $('workspace').classList.remove('open');
  s.p.last = row.id;
  persist();
  loadCached(s, row);
  synchronize(s,row.id);
}
function waiting(t) {
  return !!(t?.questions?.length || t?.approvals?.length || t?.attentionRequests?.length);
}
function updateMeta(s, threads) {
  const previous = s.meta;
  s.meta = new Map(threads.map((t) => [t.id, t]));
  for (const t of threads) {
    const old = previous.get(t.id);
    if (!old || !localStorage.notify || window.Notification?.permission !== 'granted') continue;
    const note =
      waiting(t) && !waiting(old)
        ? '等待回答或授权'
        : old.activeTurnId && t.ready && !t.activeTurnId
          ? '任务已结束'
          : '';
    if (note)
      try {
        const n = new Notification(note, { body: t.name, tag: s.p.id + t.id });
        n.onclick = () => {
          if (s === current && !s.busy) {
            window.focus();
            choose(s, t);
          }
        };
      } catch {
        navigator.serviceWorker
          ?.register('/notifications.js')
          .then(() => navigator.serviceWorker.ready)
          .then((reg) => reg.showNotification(note, { body: t.name, tag: s.p.id + t.id }))
          .catch(() => toast('浏览器无法显示通知'));
      }
  }
}
async function background(s, epoch) {
  if (!s.p.remember || s.p.cacheHistory === false || s.prefetching) return;
  s.prefetching = true;
  try {
    for (const row of s.rows) {
      if (current !== s || epoch !== s.epoch || !s.online) return;
      if (s.id === row.id || (s.cached.has(row.id) && s.cached.get(row.id) === row.updatedAt)) continue;
      try {
        const { thread } = await s.api('history?' + new URLSearchParams({ threadId: row.id }));
        if (s === current && s.epoch === epoch && row.id !== s.id && thread.id === row.id && s.rows.some(r => r.id === row.id)) {
          save(s, 'chat/' + row.id, historyOnly(thread));
          s.cached.set(row.id, row.updatedAt);
        }
      } catch (e) {
        if (revoked(s, e)) return;
      }
      await new Promise((resolve) => setTimeout(resolve, 450));
    }
  } finally {
    s.prefetching = false;
  }
}
function syncSignal(s) {
  return AbortSignal.any([s.poll.signal, s.abort.signal, AbortSignal.timeout(40000)]);
}
async function catalog(s, alive) {
  const result = await s.api('threads', { abort: syncSignal(s) });
  if (!alive()) return;
  s.create = result.canCreateThreads;
  const key = JSON.stringify(result.threads);
  if (s.catalogKey !== key) {
    s.catalogKey = key;
    s.rows = result.threads;
    const ids = new Set(s.rows.map((r) => r.id));
    const removed = s.id && !ids.has(s.id);
    if (removed) {
      switchDraft(s, '');
      s.meta.clear();
      clearImages();
      s.online = false;
      s.error = '此聊天已不在授权列表中';
      render(s);
      toast(s.error);
    }
    for (const map of [s.cached, s.drafts, s.meta])
      for (const id of map.keys()) if (id && !ids.has(id)) map.delete(id);
    if (s.p.last && !ids.has(s.p.last)) {
      delete s.p.last;
      persist();
    }
    cache(s.p, 'catalog', 'catalog', s.rows).catch(() => toast('本机缓存更新失败'));
    if (removed) {
      synchronize(s);
      return;
    }
  }
  renderRail(s);
}
async function synchronize(s, openDesktopId, failures = 0) {
  clearTimeout(s.retryTimer);
  s.retryTimer = null;
  const epoch = ++s.epoch;
  s.poll?.abort();
  s.poll = new AbortController();
  const alive = () => s === current && s.epoch === epoch;
  s.online = false;
  s.error = '连接中';
  s.meta.clear();
  render(s);
  try {
    await catalog(s, alive);
    if (!alive()) return;
    const match = s.rows.find((r) => r.id === (s.id || s.p.last));
    if (openDesktopId && match?.id !== openDesktopId)
      throw Object.assign(Error('该聊天已不在授权列表，请重新选择'), {status:404});
    const row = match || s.rows[0];
    if (row) {
      loadCached(s, row);
      const selection = await s.api('select', {
        data: { threadId: row.id, ...(openDesktopId ? {openDesktop:true} : {}) },
        abort: syncSignal(s),
      });
      if (!alive()) return;
      if (selection?.desktopError) toast(selection.desktopError);
      if (selection?.opening) {
        s.openingUntil=Date.now()+6000;
        s.error='正在切换 Mac 会话';
        render(s);
      } else s.openingUntil=0;
    } else {
      switchDraft(s, '');
      s.thread = null;
    }
    let previous,
      refresh = 0;
    while (alive()) {
      const options = s.id ? 'delta=1&window=1&stream=1&idle=1' : 'list=1';
      const payload = await s.api('state?' + options + (previous ? '&after=' + previous.version : ''), {
        abort: syncSignal(s),
      });
      if (!alive()) return;
      const state = mergeWindow(payload, previous);
      if (!state) {
        if (!previous) throw Error('同步数据不完整');
        s.online = false;
        s.error = '正在重新获取聊天记录';
        render(s);
        previous = null;
        continue;
      }
      if (s.p.deviceId && state.deviceId !== s.p.deviceId) throw Error('电脑标识已更改，请重新配对');
      failures = 0;
      s.lastSync = new Date();
      const skipRender = state.sync === 'idle' && s.online && !s.thread?.openingDesktop &&
        state.dictation === previous.dictation && state.macOffline === previous.macOffline;
      previous = state;
      s.online = true;
      s.version = state.desktopVersion;
      s.dictation = state.dictation === 'codex-realtime';
      s.macOffline = state.macOffline === true;
      if (lanPeer?.updatesEnabled && localStorage.autoUpdate && !s.checked) {
        s.checked = true;
        updates(s, false);
      }
      for (const address of Object.values(state.connectionAddresses || {})) rememberAddress(s.p, address);
      if (!skipRender) {
        updateMeta(s, state.threads);
        const active = s.meta.get(s.id);
        if (active && !active.metadataOnly) {
          const historyChanged = s.thread?.turns !== active.turns;
          s.thread = active;
          if (active.windowLinked || active.ready || active.windowPermission) s.openingUntil = 0;
          if (s.openingUntil > Date.now()) {
            s.thread = { ...active, windowBlocked: true, openingDesktop: true };
            const until = s.openingUntil;
            clearTimeout(s.openTimer);
            s.openTimer = setTimeout(() => {
              if (alive() && s.openingUntil === until && s.thread?.openingDesktop && s.online) {
                s.openingUntil = 0;
                s.thread = active;
                render(s);
              }
            }, until - Date.now());
          }
          if (historyChanged && (active.turns.length || active.historyReady)) save(s, 'chat/' + s.id, historyOnly(active));
        } else if (s.id) {
          throw Error('聊天选择已变化');
        }
        render(s);
      }
      if (Date.now() > refresh) {
        if (refresh) await catalog(s, alive);
        if (!alive()) return;
        refresh = Date.now() + 30000;
        persist();
        background(s, epoch);
        s.api('usage', { abort: syncSignal(s) })
          .then((data) => {
            if (alive()) {
              s.usage = data;
            }
          })
          .catch((error) => { if (alive()) revoked(s, error); });
      }
    }
  } catch (e) {
    if (!alive() || revoked(s, e)) return;
    s.online = false;
    s.error = e.name === 'TimeoutError' ? '连接超时' : e.message;
    s.meta.clear();
    if (e.status !== 403 && e.status !== 404) {
      const seconds = Math.min(30, 2 ** Math.min(failures, 5));
      s.error += ' · ' + seconds + ' 秒后重试';
      s.retryTimer = setTimeout(() => {
        if (alive()) synchronize(s, undefined, failures + 1);
      }, seconds * 1000);
    }
    render(s);
  }
}
$('search').oninput = () => renderRail(current);
$('menu').onclick = $('shade').onclick = () => $('workspace').classList.toggle('open');
function retryConnection() {
  if (current?.retryTimer && !current.busy && !document.hidden) synchronize(current);
}
window.addEventListener('online', retryConnection);
document.addEventListener('visibilitychange', retryConnection);
$('sync').onclick = () => {
  toast('正在重新同步…');
  synchronize(current);
};

const images = new Map();
function clearImages() {
  for (const url of images.values()) URL.revokeObjectURL(url);
  images.clear();
}
function fileBlob(s, id, file) {
  return s.api('file?' + new URLSearchParams({ threadId: id, id: file.id }), { binary: true });
}
async function openFile(s, id, file) {
  const out = show(file.name, true);
  out.append(el('p', '正在读取…'));
  try {
    const blob = await fileBlob(s, id, file);
    if (!out.isConnected || !modal.open) return;
    out.replaceChildren();
    const dispose = await preview(file, blob, out);
    if (!out.isConnected || !modal.open) dispose();
    else cleanup = dispose;
  } catch (e) {
    out.textContent = e.message;
  }
}
function thumbnail(button, file, url) {
  const img = el('img');
  img.alt = file.name;
  img.src = url;
  button.replaceChildren(img);
}
function fileButton(s, id, file) {
  const b = btn('↗ ' + file.name, () => openFile(s, id, file), 'file');
  if (file.kind === 'image') b.classList.add('thumbnail');
  if (file.kind === 'image' && s.online) {
    if (images.has(file.id)) {
      thumbnail(b, file, images.get(file.id));
      return b;
    }
    b.file = file;
    s.observer.observe(b);
  }
  return b;
}
function insertRow(article, row, s) {
  const user = row.type === 'user',
    tool = row.type === 'tool';
  const node = el(tool ? 'details' : 'div', null, user ? 'user' : tool ? 'tool' : 'reply');
  if (tool) {
    node.append(
      el(
        'summary',
        [
          row.agentName,
          row.activityLabel || row.title,
          row.actionLabel,
          row.status === 'inProgress' ? '执行中' : '',
        ]
          .filter(Boolean)
          .join(' · ')
      )
    );
    for (const item of row.commands || [row]) {
      if (!item.input && !item.output) continue;
      const lines = [item.input, item.output];
      if (item.exitCode) lines.push('退出码 ' + item.exitCode);
      if (item.truncated) lines.push('… 已截断');
      node.append(el('pre', lines.filter(Boolean).join('\n')));
    }
    if (row.files?.some((f) => f.kind === 'image')) node.open = true;
  } else {
    for (const quote of row.quotes || []) node.append(el('blockquote', quote));
    if (user) {
      let value = row.text || '';
      if (
        row.files?.length &&
        value.startsWith('# Files mentioned by the user:') &&
        value.includes('## My request:')
      )
        value = value.split('## My request:').slice(1).join('## My request:').trimStart();
      if (value.startsWith('<send_user_message_question_reply>'))
        try {
          const answers = JSON.parse(
            value.replace(/^<send_user_message_question_reply>|<\/send_user_message_question_reply>\s*$/g, '')
          );
          value = [answers]
            .flat()
            .map((a) => a.question + '\n' + a.answer)
            .join('\n');
        } catch {}
      if (value) node.append(document.createTextNode(value));
    } else node.append(markdown(row.text || ''));
  }
  for (const file of row.files || []) {
    const button = fileButton(s, s.id, file);
    if (user && file.kind === 'image') node.prepend(button);
    else node.append(button);
  }
  if (user && node.childNodes.length === 1 && node.firstChild.matches?.('.thumbnail'))
    node.classList.add('image-only');
  article.append(node);
  return node;
}
// Only combine consecutive generic shell calls. Preserve named steps, files,
// agent labels and the order of public progress messages.
function groupedCommands(rows) {
  const result = [];
  for (const row of rows) {
    if (row.type !== 'tool' || row.title !== '执行命令' || row.files?.length ||
        row.activityLabel || row.agentName || row.actionLabel) {
      result.push(row);
      continue;
    }
    let group = result.at(-1);
    if (!group?.commands) {
      group = { type: 'tool', id: row.id, title: row.title, commands: [] };
      result.push(group);
    }
    group.commands.push(row);
    if (group.commands.length > 1) group.title = group.commands.length + ' 条命令';
    if (row.status === 'inProgress') group.status = row.status;
    if (row.status === 'failed' || row.exitCode) group.actionLabel = '有命令失败';
  }
  return result;
}
function transcript(s) {
  const log = $('log'),
    t = s.thread,
    turns = t?.turns || [];
  const running = s.online && isWorking(t);
  const progress = running && (t.ready ? t.activity : t.recordedActivity);
  const key = JSON.stringify([s.id, s.online, running,
    running && t.activeTurnId, progress?.summary, running && waiting(t)]);
  function updateReply() {
    const reply = t?.streamReply || t?.turnProgress || t?.windowReply;
    const existing = log.querySelector('.window-reply');
    if (!reply || turns.at(-1)?.timeline?.some(r => r.type === 'message' && r.text === reply && (!t.windowBusy || r.phase !== 'commentary'))) {
      existing?.remove();
      return;
    }
    if (existing?.textContent === reply) return;
    const node = existing || el('div', null, 'reply window-reply');
    node.textContent = reply;
    if (!existing) log.append(node);
  }
  const bottom =
    s.logKey == null || historyView.scrollHeight - historyView.scrollTop - historyView.clientHeight < 90;
  if (key === s.logKey && turns === s.renderedTurns) {
    updateReply();
    if (bottom) historyView.scrollTop = historyView.scrollHeight;
    return;
  }
  if (s.imageId !== s.id || !s.online) {
    clearImages();
    s.imageId = s.id;
  }
  s.logKey = key;
  s.renderedTurns = turns;
  s.observer?.disconnect();
  const id = s.id;
  let queue = Promise.resolve();
  s.observer = new IntersectionObserver(
    (entries) => {
      for (const { isIntersecting, target: b } of entries) {
        if (!isIntersecting) continue;
        s.observer.unobserve(b);
        queue = queue
          .then(async () => {
            if (!b.isConnected) return;
            const file = b.file;
            let url = images.get(file.id);
            if (!url) {
              const blob = await fileBlob(s, id, file);
              if (!b.isConnected) return;
              url = URL.createObjectURL(blob);
              images.set(file.id, url);
            }
            thumbnail(b, file, url);
          })
          .catch(() => {
            b.textContent = '重试 · ' + b.file.name;
          });
      }
    },
    { root: historyView }
  );
  // A newly inserted tool must not inherit a different turn's expanded state.
  const opened = new Map();
  const scroll = historyView.scrollTop;
  if (s.lastLogId === s.id)
    for (const n of log.querySelectorAll('details[data-key]')) opened.set(n.dataset.key, n.open);
  function restore(node, key) {
    node.dataset.key = key;
    if (opened.has(key)) node.open = opened.get(key);
  }
  log.replaceChildren();
  if (!turns.length && !running)
    log.append(
      el('p', s.online && t?.ready ? '开始一段新对话' : s.online ? '等待桌面会话…' : '暂无聊天内容')
    );
  function indicator() {
    const line = el('span');
    line.id = 'activity';
    const label = el('span', waiting(t) ? '等待输入' : '正在思考…');
    label.setAttribute('role', 'status');
    line.append(label, el('span', '', 'elapsed'));
    return line;
  }
  const latest = turns.at(-1);
  const active = running && (t.activeTurnId
    ? turns.find(turn => turn.id === t.activeTurnId)
    : latest?.status !== 'completed' && latest);
  function work(article, turn, key, rows, live) {
    const summary = live && progress?.summary;
    if (!rows.length && !summary) {
      if (live) article.append(indicator());
      return;
    }
    const group = el('details', null, 'work');
    restore(group, key);
    const head = el('summary');
    if (live) head.append(indicator());
    else head.textContent = turn.status === 'completed' && turn.durationMs
      ? '已完成 · 用时 ' + duration(turn.durationMs) : '工作过程';
    const count = rows.filter(row => row.type === 'tool').length;
    if (count) head.append(el('span', count + ' 项操作', 'work-count'));
    group.append(head);
    for (const [i, row] of groupedCommands(rows).entries()) {
      const node = insertRow(group, row, s);
      if (row.type === 'tool') restore(node, JSON.stringify([key, row.id ?? i]));
    }
    if (summary) group.append(el('p', summary, 'work-summary'));
    article.append(group);
  }
  for (const [index, turn] of turns.entries()) {
    const article = el('article');
    let pending = [], section = 0;
    function flush(live) {
      work(article, turn, JSON.stringify([turn.id ?? index, section++]), pending, live);
      pending = [];
    }
    for (const row of visibleRows(turn)) {
      if (row.type === 'tool' || (row.phase === 'commentary' && !row.questions && row.delivery !== 'async')) {
        pending.push(row);
      } else {
        if (pending.length) flush(false);
        insertRow(article, row, s);
      }
    }
    flush(turn === active);
    if (turn.failureReason) article.append(el('p', turn.failureReason, 'danger'));
    log.append(article);
  }
  if (running && !active) {
    const article = el('article');
    work(article, {}, 'pending', [], true);
    log.append(article);
  }
  updateReply();
  s.lastLogId = s.id;
  historyView.scrollTop = bottom ? historyView.scrollHeight : scroll;
}
async function mutate(s, task) {
  if (s !== current || s.busy || !s.online) return;
  s.busy = true;
  buttons(s);
  try {
    await task();
  } catch (e) {
    if (!revoked(s, e)) report(e);
  } finally {
    s.busy = false;
    if (s === current) buttons(s);
  }
}
function command(s, op, fields = {}) {
  return s.api('command', { data: { threadId: s.id, op, ...fields }, key: operationId() });
}
function act(s, op, fields) {
  return mutate(s, async () => {
    await command(s, op, fields);
    if (s === current) toast('已提交，等待电脑更新');
  });
}
function questionPanel(s, request, enabled) {
  const panel = el('details', null, 'panel');
  panel.open = true;
  panel.append(
    el('summary', request.submitting ? '回答已提交' : '等待回答 · ' + request.questions.length + ' 题')
  );
  const inputs = [];
  for (const q of request.questions) {
    panel.append(el('strong', q.title));
    const choices = select([
      ['', '请选择'],
      ...q.options.map((o) => [o.label, o.label + (o.description ? ' · ' + o.description : '')]),
    ]);
    if (q.options.length) panel.append(choices);
    const input = el('input');
    input.type = q.isSecret ? 'password' : 'text';
    input.autocomplete = 'off';
    input.placeholder = q.placeholder || '输入回答';
    input.oninput = () => (choices.value = '');
    choices.onchange = () => (input.value = '');
    if (q.isOther || !q.options.length) panel.append(input);
    choices.disabled = input.disabled = !enabled || request.readOnly || request.submitting;
    if (!q.isSecret)
      for (const f of [input, choices])
        f.dataset.answer = JSON.stringify([s.id, request.turnId, request.id, q.id, f.tagName]);
    inputs.push({ q, input, choices });
  }
  panel.ontoggle = () => {
    if (!panel.open)
      for (const { q, input, choices } of inputs)
        if (q.isSecret) {
          input.value = '';
          choices.value = '';
        }
  };
  if (!enabled || request.readOnly) panel.append(el('p', '请在电脑 Codex 中回答'));
  else if (!request.submitting)
    panel.append(
      btn(
        '提交回答',
        () => {
          const answers = Object.fromEntries(
            inputs.map(({ q, input, choices }) => [q.id, { answers: [input.value.trim() || choices.value] }])
          );
          if (Object.values(answers).some((a) => !a.answers[0])) return toast('请回答全部问题');
          mutate(s, async () => {
            await command(s, 'answer', { requestId: request.id, turnId: request.turnId, answers });
            panel.replaceChildren(el('small', '回答已提交'));
          });
        },
        'primary'
      ),
      btn('暂不回复', () => (panel.open = false))
    );
  return panel;
}
function controls(s) {
  const box = $('controls'),
    t = s.thread,
    cap = actions(t, s.online);
  const key = JSON.stringify([
    s.id,
    s.online,
    t?.ready,
    t?.questions,
    t?.approvals,
    t?.attentionRequests,
    t?.queuedMessages,
    cap,
  ]);
  if (s.controlKey === key) return;
  const answers = new Map(
    [...box.querySelectorAll('[data-answer]')]
      .filter((f) => f.type !== 'password')
      .map((f) => [f.dataset.answer, f.value])
  );
  s.controlKey = key;
  box.replaceChildren();
  if (!s.online || !t) return;
  if (t.queuedMessages?.length) {
    const q = el('details', null, 'panel');
    q.append(el('summary', '排队消息 · ' + t.queuedMessages.length));
    for (const [i, row] of t.queuedMessages.entries()) {
      const p = el('p', i + 1 + '. ' + (row.text ?? row.prompt ?? ''));
      if (row.removable && cap.queue)
        p.append(btn('移出', () => act(s, 'queue-remove', { messageId: row.id })));
      q.append(p);
    }
    box.append(q);
  }
  if (!t.ready) return;
  for (const a of t.attentionRequests || []) box.append(el('p', a.title + ' · 请在电脑上处理'));
  for (const a of t.approvals || []) {
    const panel = el('div', null, 'panel');
    panel.append(
      el('strong', a.kind === 'file' ? '审批文件修改' : '审批命令'),
      el(
        'pre',
        [a.reason, a.cwd, a.command, ...a.changes.map((c) => c.path + '\n' + (c.diff || ''))]
          .filter(Boolean)
          .join('\n')
      )
    );
    if (cap.approvals && !a.submitting)
      for (const decision of a.decisions)
        panel.append(
          btn({ accept: '允许', decline: '拒绝', cancel: '取消' }[decision], () => {
            if (decision !== 'accept' || confirm('确认允许上述操作？'))
              act(s, 'approve', { requestId: a.id, turnId: a.turnId, decision });
          })
        );
    box.append(panel);
  }
  for (const q of t.questions || []) box.append(questionPanel(s, q, cap.answer));
  for (const field of box.querySelectorAll('[data-answer]')) {
    if (answers.has(field.dataset.answer)) field.value = answers.get(field.dataset.answer);
  }
}
function isWorking(t) {
  return t?.ready && t.connectionMode !== 'offline'
    ? !!t.activeTurnId || t.runtimeStatus === 'active'
    : !!t?.recordedActivity;
}
function duration(ms) {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  return (seconds >= 60 ? Math.floor(seconds / 60) + ' 分 ' : '') + (seconds % 60) + ' 秒';
}
function activity() {
  const timer = $('activity')?.querySelector('.elapsed');
  if (!timer) return;
  const t = current?.thread;
  const a = t?.ready ? t.activity : t?.recordedActivity;
  timer.textContent = a?.persistent ? '∞' :
    Number.isFinite(a?.startedAtMs) ? duration(Date.now() - a.startedAtMs) : '';
}
setInterval(activity, 1000);
function buttons(s) {
  const t = s.thread,
    cap = actions(t, s.online),
    d = s.draft;
  const locked = s.busy || speaking();
  const empty = !draft.value.trim() && !d?.skill && !d?.files.length;
  $('newChat').disabled = !s.create || !s.online || !!s.busy;
  $('send').disabled =
    locked ||
    !cap.send ||
    (cap.send === 'window-follow-up' && (!!d?.skill || !!d?.next)) ||
    empty ||
    (cap.send === 'start' && !!d?.next && !cap.model) ||
    (!!d?.files.length && !cap.attachments);
  $('send').title = !cap.send ? '桌面尚未开放发送' : d?.next && !cap.model ? '请移除自选模型，跟随电脑设置' : '';
  $('send').textContent = cap.send === 'steer' ? '插话' : cap.send === 'window-follow-up' ? '跟进' : '发送';
  $('stop').hidden = !cap.interrupt;
  $('stop').disabled = !!s.busy;
  $('queue').hidden = !cap.queue || !(t.activeTurnId || t.windowTurnId);
  $('queue').disabled = locked || empty || !!d?.skill || (t?.windowLinked && !!d?.next) || (!!d?.files.length && !cap.queueAttachments);
  $('attach').disabled = !!s.busy || !s.id;
  $('models').disabled = !!s.busy || !s.id;
  $('models').textContent = [d?.next?.model || t?.model || '模型', d?.next?.effort || t?.reasoningEffort]
    .filter(Boolean)
    .join(' · ');
  $('commands').disabled = !!s.busy || !s.id;
  $('sync').disabled = !!s.busy;
  $('speak').disabled = !!s.busy || !s.id;
  $('speak').classList.toggle('recording', speaking());
  draft.disabled = !!s.busy || !s.id;
  $('extras').replaceChildren();
  if (!d) return;
  const chip = (name, remove) => {
    const b = btn(
      name + ' ×',
      () => {
        remove();
        buttons(s);
      },
      'pill'
    );
    b.disabled = !!s.busy;
    $('extras').append(b);
  };
  if (d.next)
    chip(t?.windowLinked ? '移除自选模型以跟随电脑' : '下一轮自选模型', () => {
      delete d.next;
      render(s);
    });
  if (d.skill) chip('/' + d.skill.name, () => delete d.skill);
  d.files.forEach((f, i) => chip(f.name, () => d.files.splice(i, 1)));
}
function render(s) {
  const t = s.thread;
  $('title').textContent = t?.name || s.rows.find((r) => r.id === s.id)?.name || s.p.name;
  const live = s.online && t?.ready && t.connectionMode !== 'offline';
  $('status').classList.toggle('live', !!live || !!(s.online && t?.windowLinked));
  $('status').textContent = !s.online
    ? (s.error || '连接中') + (t ? ' · 缓存只读' : '')
    : t?.openingDesktop ? '正在切换 Mac 会话…'
    : t?.windowPending ? '任务结束 · 等待窗口更新'
    : t?.windowLinked ? (t.windowMinimized ? '最小化同步 · ' : '桌面窗口同步 · ')+(t.windowBusy || t.recordedActivity ? '执行中' : t.windowBlocked ? '有草稿' : '就绪')
    : t?.macSubmit
      ? t.recordedActivity
        ? 'Mac · 最近任务进行中'
        : 'Mac · 可提交新任务'
      : t?.connectionMode === 'macRun'
        ? 'Mac · 实时执行中'
        : !live
          ? t?.historyReady
            ? t.recordedActivity
              ? '仅查看历史 · 最近任务进行中'
              : '仅查看历史'
            : '等待桌面连接'
          : (t.connectionMode === 'appServer' ? 'Codex 协议直连' : '桌面已连接') +
            ' · ' +
            (waiting(t)
              ? '等待输入'
              : isWorking(t)
                ? '执行中'
                : t.writable
                  ? '就绪'
                  : '只读');
  $('hint').textContent = !s.online
    ? '未连接电脑，无法发送'
    : t?.openingDesktop ? '正在核对电脑窗口，请稍候'
    : live && t.streaming ? '实时接收回复 · 插话将发送给当前任务'
    : t?.windowMinimized && t.windowBusy && t.protocolQueue ? (t.windowDraft ? '电脑有草稿，可使用协议排队' : '同步已记录的进度，建议使用协议排队')
    : t?.windowBusy && t.protocolQueue && t.windowDraft ? '电脑有草稿，仍可通过协议排队'
    : t?.windowBusy && t.protocolQueue ? '排队通过 Codex 协议提交，跟进使用电脑窗口'
    : t?.windowBusy && t.windowDraft ? '电脑有草稿，已暂停手机发送'
    : t?.windowBusy && actions(t, s.online).send === 'window-follow-up' ? '跟进仅支持文字，使用电脑上的插话或排队'
    : t?.windowPermission ? '在 Mac 菜单栏授权桌面会话同步，即可发送到已打开的聊天'
    : !live && !t?.macSubmit && t?.historyReady
      ? '桌面实时连接未就绪，可编辑草稿，暂不能发送'
      : s.draft?.next && !actions(t, s.online).model
        ? '自选模型仅保存在草稿，桌面暂不支持发送此选择'
        : t?.connectionNotice || (!live ? '等待桌面连接' : 'Enter 发送 · Shift + Enter 换行');
  renderRail(s);
  transcript(s);
  activity();
  controls(s);
  buttons(s);
}
function resize() {
  draft.style.height = 'auto';
  draft.style.height = Math.min(draft.scrollHeight + 3, innerHeight * 0.24) + 'px';
}
function attach(files) {
  const s = current;
  if (s.busy || !s.id) return;
  if (!actions(s.thread, s.online).attachments) toast('附件已暂存在草稿中，尚未上传');
  for (const file of files) {
    if (s.draft.files.length >= 8 || !file.size || file.size > 33554432) {
      toast('最多 8 个非空文件，每个不超过 32 MiB');
      break;
    }
    s.draft.files.push(file);
  }
  buttons(s);
}
async function computerFiles(s, id, dir = '') {
  const out = show('引用电脑项目文件');
  out.append(el('p', '正在读取目录…'));
  try {
    const { rows, truncated } = await s.api('project-files?' + new URLSearchParams({ threadId: id, dir }));
    if (!out.isConnected || current !== s || s.id !== id) return;
    out.replaceChildren(el('p', dir || '当前项目'));
    if (dir)
      out.append(btn('‹ 上一级', () => computerFiles(s, id, dir.split('/').slice(0, -1).join('/')), 'item'));
    const search = el('input'),
      list = el('div');
    search.placeholder = '筛选当前目录';
    out.append(search, list);
    search.oninput = () => {
      list.replaceChildren();
      for (const row of rows.filter((r) => r.name.toLowerCase().includes(search.value.toLowerCase()))) {
        const path = [dir, row.name].filter(Boolean).join('/');
        list.append(
          btn(
            row.dir ? '▸ ' + row.name : row.name,
            () => {
              if (current !== s || s.id !== id) return;
              if (row.dir) return computerFiles(s, id, path);
              const mention = '@' + (/\s|"/.test(path) ? JSON.stringify(path) : path) + ' ';
              if (draft.value.length + mention.length > draft.maxLength) return toast('草稿已达到长度上限');
              draft.setRangeText(mention, draft.selectionStart, draft.selectionEnd, 'end');
              modal.close();
              resize();
              buttons(s);
              draft.focus();
            },
            'item'
          )
        );
      }
      if (!list.children.length) list.append(el('p', '没有匹配的文件'));
      if (truncated) list.append(el('p', '仅列出前 1000 项'));
    };
    search.oninput();
  } catch (e) {
    out.textContent = e.message;
  }
}
$('attach').onclick = () => {
  const s = current,
    id = s.id;
  const out = show('添加文件');
  out.append(
    btn(
      '＠ 引用电脑项目文件',
      () => (s.thread?.projectFiles ? computerFiles(s, id) : toast('此聊天尚未提供项目目录')),
      'item'
    ),
    btn(
      '从手机上传文件',
      () => {
        modal.close();
        $('uploads').click();
      },
      'item'
    )
  );
};
$('uploads').onchange = (e) => {
  attach(e.target.files);
  e.target.value = '';
};
draft.onpaste = (e) => {
  if (e.clipboardData.files.length) {
    e.preventDefault();
    attach(e.clipboardData.files);
  }
};
draft.ondragover = (e) => e.preventDefault();
draft.ondrop = (e) => {
  e.preventDefault();
  attach(e.dataTransfer.files);
};
function send(queue = false) {
  const s = current,
    cap = actions(s.thread, s.online),
    d = s.draft;
  if ((queue ? $('queue') : $('send')).disabled) return;
  if (!queue && /^\/[a-z]+$/i.test(draft.value.trim()) && !d.skill)
    return commands(draft.value.trim().slice(1));
  const op = queue ? (s.thread.windowLinked ? 'window-queue' : 'queue') : cap.send,
    fields = { text: draft.value };
  if (op === 'window-queue') {
    if (!confirm('将这条文字加入电脑的 Codex 队列？当前任务结束后可自动执行。')) return;
    fields.turnId = s.thread.windowTurnId;
    fields.desktopWindow = true;
  }
  if (op === 'window-follow-up') {
    if (!confirm('跟进电脑上的当前任务？优先使用插话，其次排队。如果电脑没有对应按钮，文字会留在电脑草稿中。')) return;
    fields.turnId = s.thread.windowTurnId;
    fields.desktopWindow = true;
  }
  if (op === 'steer' && ['macRun', 'appServer'].includes(s.thread.connectionMode)) fields.turnId = s.thread.activeTurnId;
  if (d.skill) fields.skillId = d.skill.id;
  if (op === 'start' && s.thread.windowLinked) fields.desktopWindow = true;
  if (s.thread.connectionMode === 'appServer') fields.requireAppServer = true;
  if (op === 'start' && d.next) Object.assign(fields, d.next);
  const threadId = s.id;
  mutate(s, async () => {
    const ids = [];
    let receipt;
    try {
      for (const file of d.files) {
        const upload = await s.api('attachments?' + new URLSearchParams({ threadId, name: file.name }), {
          file,
        });
        ids.push(upload.id);
      }
      if (ids.length) fields.attachmentIds = ids;
      if (current !== s || s.id !== threadId || !s.online) throw Error('会话已变化，已取消发送');
      receipt = await command(s, op, fields);
    } catch (e) {
      for (const id of ids)
        s.api('attachments?' + new URLSearchParams({ threadId, id }), { method: 'DELETE' }).catch(() => {});
      throw e;
    }
    if (current !== s || s.id !== threadId || s.draft !== d) return;
    d.files = [];
    delete d.skill;
    if (op === 'start') delete d.next;
    draft.value = d.text = '';
    resize();
    if (receipt?.via === 'protocolQueue') toast('已加入 Codex 队列', 1800);
    else if (receipt?.delivery === 'draft') toast('文字已放入电脑草稿，尚未发送');
    else if (receipt?.delivery === 'steered') toast('已向当前任务插话', 1600);
    else toast(queue || receipt?.delivery === 'queued' ? '已排队' : '已发送', 1300);
  });
}
$('send').onclick = () => send();
$('queue').onclick = () => send(true);
$('stop').onclick = () => {
  const s = current, t = s.thread;
  if (!actions(t, s.online).interrupt || s.busy) return;
  if (t.windowLinked) {
    if (confirm('停止电脑上「' + t.name + '」正在执行的任务？'))
      act(s, 'window-interrupt', { turnId: t.windowTurnId, desktopWindow: true, confirmed: true });
  } else if (t.connectionMode === 'appServer') {
    if (confirm('通过 Codex 协议停止「' + t.name + '」的当前任务？'))
      act(s, 'interrupt', { turnId: t.activeTurnId, requireAppServer: true, confirmed: true });
  } else if (confirm('停止当前任务？')) act(s, 'interrupt', { turnId: t.activeTurnId });
};
draft.oninput = (e) => {
  resize();
  buttons(current);
  if (draft.value === '/' && !e.isComposing && !$('commands').disabled) commands();
};
draft.onkeydown = (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing && e.keyCode !== 229) {
    e.preventDefault();
    send();
  }
};
async function downloadVoice() {
  const out = show('离线中文模型');
  out.textContent = '正在下载并加载离线模型…';
  try {
    await prepareOffline(() => {});
    out.textContent = '离线模型已就绪，可选择录音转写。';
  } catch (e) {
    out.textContent = e.message;
  }
}
$('speak').onclick = () => {
  if (speaking()) return endVoice();
  if (navigator.mediaDevices?.getUserMedia) return startVoice();
  const out = show('语音转写'),
    s = current,
    id = s.id;
  const picker = el('input');
  picker.type = 'file';
  picker.accept = 'audio/*,.m4a,.mp3,.wav';
  picker.hidden = true;
  picker.onchange = () => {
    if (picker.files.length && s === current && s.id === id) {
      modal.close();
      startVoice(picker.files[0]);
    }
  };
  out.append(
    el('p', '此网页无法直接打开麦克风。可使用键盘听写，或选择 60 秒内的录音。'),
    btn('选择录音转写', () => picker.click(), 'primary'),
    btn('下载离线中文模型', downloadVoice, 'item'),
    picker
  );
};
function startVoice(file) {
  const s = current,
    id = s.id;
  if (speaking()) return endVoice();
  let engine = localStorage.voiceChoice || (s.dictation ? 'codex' : localStorage.voice || 'offline');
  if (file && engine === 'browser') engine = 'offline';
  if (engine === 'mac') {
    if (!s.online || !s.macOffline) return toast('请连接带离线中文模型的 Mac 服务');
    if (
      !s.localConsent &&
      !confirm('将录音转发给「' + s.p.name + '」的本地中文模型？语音由这台 Mac 离线处理。')
    )
      return;
    s.localConsent = true;
  } else if (engine === 'codex') {
    if (!s.online || !s.dictation)
      return toast('当前电脑没有提供 Codex 语音接口，请连接 Rust 版 Mac 服务或在设置中选择离线中文');
    if (!s.voiceConsent) {
      if (
        !confirm(
          '将本次及本连接期间的录音转发到「' +
            s.p.name +
            '」，由 Codex 实时语音在线转写，可能需要 API Key 并产生用量。每次最长 60 秒，只填入草稿。是否继续？'
        )
      )
        return;
      s.voiceConsent = true;
    }
  } else if (engine === 'offline' && !localStorage.voice) {
    localStorage.voice = 'offline';
  }
  dictate({
    file,
    engine,
    upload: async (file, signal) => {
      const options = { file, abort: AbortSignal.any([signal, s.abort.signal]) };
      try {
        return await s.api('dictation?engine=' + engine, options);
      } catch (e) {
        if (engine !== 'codex' || e.status !== 503 || signal.aborted || !s.macOffline) throw e;
        if (!confirm(e.message + '\n改用已配对 Mac 的离线中文模型转写同一段录音？')) throw e;
        $('speech').textContent = 'Mac 正在离线转写… 再点一次取消';
        return s.api('dictation?engine=mac', options);
      }
    },
    status: (text) => ($('speech').textContent = text),
    insert: (text) => {
      if (current !== s || id !== s.id) return;
      if (draft.value.length + text.length > 16000) return toast('草稿已达到长度上限');
      draft.setRangeText(text, draft.selectionStart, draft.selectionEnd, 'end');
      resize();
    },
    done: (message) => {
      if (message) toast(message);
      if (current === s) buttons(s);
    },
  });
  buttons(s);
}
function label(out, text, field) {
  const l = el('label', text);
  l.append(field);
  out.append(l);
  return field;
}
$('newChat').onclick = () => {
  const s = current,
    out = show('新建聊天');
  const base = label(
    out,
    '沿用已有聊天的项目目录',
    select(
      s.rows.map((row) => [row.id, (row.groupName || '聊天') + ' / ' + row.name]),
      s.id
    )
  );
  const input = label(out, '标题（可选）', el('input'));
  input.maxLength = 80;
  out.append(
    btn(
      '创建',
      () =>
        mutate(s, async () => {
          const result = await s.api('threads/new', {
            data: { baseThreadId: base.value, name: input.value },
            key: operationId(),
          });
          if (s !== current) return;
          modal.close();
          $('workspace').classList.remove('open');
          s.p.last = result.id;
          switchDraft(s, result.id);
          synchronize(s);
        }),
      'primary'
    )
  );
};
$('models').onclick = async () => {
  const s = current,
    id = s.id,
    out = show('模型与思考强度');
  out.append(el('p', '正在读取电脑可用模型…'));
  try {
    const result = await s.api('models?' + new URLSearchParams({ threadId: id }));
    if (!out.isConnected || s !== current || id !== s.id) return;
    const next = ['nextTurn', 'draft'].includes(result.modelSelectionMode),
      selected = s.draft.next || result.current || {};
    if (!s.draft.next && result.current?.model && s.thread) {
      s.thread.model = result.current.model;
      s.thread.reasoningEffort = result.current.effort;
      buttons(s);
    }
    if(result.modelSelectionMode==='window'){
      out.replaceChildren(el('p','桌面窗口 · '+(result.label||result.current.model||'跟随电脑')),el('p','此聊天直接使用电脑输入框的模型和思考强度。请在电脑端更改。'),btn('跟随电脑设置',()=>{delete s.draft.next;modal.close();render(s)},'primary'));
      return;
    }
    if (!result.models.length) throw Error('电脑没有返回可选模型');
    out.replaceChildren(
      el(
        'p',
        result.modelSelectionMode === 'draft'
          ? '已读取电脑的模型列表。仅保存为网页草稿，待桌面支持选择模型后随新任务发送。'
          : next
            ? '仅应用于下一条新任务，插话和排队不改变模型。'
            : '将更新电脑上的聊天设置。'
      )
    );
    if (next)
      out.append(
        el(
          'p',
          result.current?.model
            ? '电脑当前设置 · ' + [result.current.model, result.current.effort || '默认强度'].join(' · ')
            : '此聊天尚未指定模型，默认跟随电脑设置。'
        )
      );
    const model = label(
      out,
      '模型',
      select(
        result.models.map((m) => [m.model, m.displayName || m.model]),
        selected.model
      )
    );
    const fields = el('div');
    out.append(fields);
    let effort, speed;
    model.onchange = () => {
      const row = result.models.find((m) => m.model === model.value);
      fields.replaceChildren();
      effort = label(
        fields,
        '思考强度',
        select(row.efforts, row.efforts.includes(selected.effort) ? selected.effort : row.defaultEffort)
      );
      speed =
        !next && row.serviceTiers?.some((t) => t.id === 'priority')
          ? label(
              fields,
              '速度',
              select(
                [
                  ['default', '标准'],
                  ['priority', '快速'],
                ],
                selected.serviceTier
              )
            )
          : null;
    };
    model.onchange();
    if (next)
      out.append(
        btn(
          '跟随电脑设置',
          () => {
            delete s.draft.next;
            modal.close();
            render(s);
          },
          'item'
        )
      );
    out.append(
      btn(
        result.modelSelectionMode === 'draft' ? '保存到草稿' : '应用',
        () => {
          if (s !== current || id !== s.id) return;
          const params = { model: model.value, effort: effort.value };
          if (next) {
            s.draft.next = params;
            render(s);
          } else act(s, 'model', { ...params, ...(speed ? { serviceTier: speed.value } : {}) });
          modal.close();
        },
        'primary'
      )
    );
  } catch (e) {
    out.textContent = e.message;
  }
};
async function commands(action) {
  const s = current,
    id = s.id,
    out = show('命令与技能');
  out.append(el('p', '正在读取可用命令…'));
  try {
    const data = actions(s.thread, s.online).send
      ? await s.api('commands?' + new URLSearchParams({ threadId: id }))
      : {
          commands: Object.entries({
            model: '选择模型',
            status: '查看聊天状态',
            usage: '查看用量',
            search: '定位对话',
            settings: '打开设置',
            sync: '重新同步',
            new: '新建聊天',
          }).map(([name, description]) => ({ name, action: name, description })),
        };
    if (s !== current || id !== s.id || !modal.open || !out.isConnected) return;
    function skills() {
      const list = show('电脑技能');
      const search = el('input');
      search.placeholder = '搜索技能';
      const matches = el('div');
      list.append(search, matches);
      search.oninput = () => {
        matches.replaceChildren();
        for (const skill of data.skills.filter((row) =>
          (row.name + row.description).toLowerCase().includes(search.value.toLowerCase())
        )) {
          const b = btn(
            '/' + skill.name,
            () => {
              s.draft.skill = skill;
              modal.close();
              buttons(s);
              draft.focus();
            },
            'item'
          );
          b.append(el('p', skill.description));
          matches.append(b);
        }
        if (!matches.children.length) matches.append(el('p', '没有可用技能'));
      };
      search.oninput();
      search.focus();
    }
    const run = (name) => {
      const handlers = {
        new: () => $('newChat').click(),
        usage: () => $('usage').click(),
        skills,
        help: () => commands(),
        status: () =>
          show('聊天状态').append(
            el('p', $('status').textContent),
            el('p', s.lastSync ? '上次同步 ' + s.lastSync.toLocaleTimeString() : '等待首次同步'),
            el('p', $('hint').textContent),
            el('p', $('models').textContent)
          ),
        model: () => $('models').click(),
        settings: () => $('settings').click(),
        sync: () => synchronize(s),
        search: () => {
          $('workspace').classList.add('open');
          $('search').focus();
        },
        queue: () => {
          const q = $('controls').querySelector('details');
          if (s.thread?.queuedMessages?.length && q) q.open = true;
          else toast('没有排队消息');
        },
        compact: () => {
          if (confirm('在电脑压缩当前上下文？')) act(s, 'compact');
        },
      };
      if (/^\/[a-z]*$/i.test(draft.value.trim())) draft.value = '';
      modal.close();
      buttons(s);
      handlers[name]?.();
    };
    out.replaceChildren();
    for (const cmd of data.commands) {
      if (
        (cmd.action === 'new' && !s.create) ||
        (cmd.action === 'skills' && !data.skills?.length) ||
        (cmd.action === 'compact' && s.thread?.activeTurnId)
      )
        continue;
      if (action === cmd.name) return run(cmd.action);
      out.append(btn('/' + cmd.name + '　' + cmd.description, () => run(cmd.action), 'item'));
    }
    if (action) out.prepend(el('p', '未找到可用命令，请选择下方命令或技能'));
  } catch (e) {
    out.textContent = e.message;
  }
}
$('commands').onclick = () => commands();
function windows(s) {
  return [s.usage.primary, s.usage.secondary].filter(Boolean);
}
$('usage').onclick = () => {
  const s = current,
    out = show('账户剩余额度');
  for (const w of windows(s)) {
    const m = w.windowDurationMins;
    out.append(
      el(
        'h3',
        (m === 10080 ? '每周' : m ? (m % 60 === 0 ? m / 60 + ' 小时' : m + ' 分钟') : '可用额度') +
          ' · ' +
          Math.round(w.remainingPercent) +
          '%'
      )
    );
    if (w.resetsAt) out.append(el('p', '下次重置 ' + new Date(w.resetsAt * 1000).toLocaleString()));
  }
  if (!windows(s).length) out.append(el('p', '暂时没有可用额度信息'));
  if (s.usage.stale || !s.online) out.append(el('p', '仅显示上次读取结果'));
};
$('computer').onclick = () => {
  const s = current,
    p = s.p;
  if (s.busy) return;
  const out = show('切换电脑');
  if (passwordMode) out.append(btn('锁定访问，保留配对', async () => {
    try {
      await s.api('lock', {data:{}});
      if (current === s) promptPassword(p);
    } catch (e) { if (!revoked(s,e)) report(e); }
  }, 'item'));
  for (const computer of profiles)
    out.append(btn((p === computer ? '✓　' : '') + computer.name, () => openComputer(computer), 'item'));
  out.append(btn('＋ 配对其他电脑', leave));
  if (!passwordMode) {
  const addresses = label(out, '局域网地址', select(p.addresses, p.address));
  const input = el('input');
  input.value = p.address;
  out.append(input);
  addresses.onchange = () => (input.value = addresses.value);
  out.append(
    btn('切换地址', () => {
      const address = input.value.trim();
      rememberAddress(p, address);
      if (!p.addresses.includes(address)) return toast('请填写 https://内网IP:端口');
      p.address = address;
      persist();
      openComputer(p);
    }),
    el('p', '请连接同一局域网。切换地址时仍校验原电脑的证书指纹。')
  );
  }
  out.append(
    btn('清除本地记录', () => {
      if (confirm('删除本浏览器中的授权和缓存？电脑端仍需单独撤销授权。')) {
        forget(p);
        leave();
      }
    }),
    btn(
      '撤销授权',
      async () => {
        if (!confirm('从电脑撤销此网页的访问权限，并清除本地记录？')) return;
        try {
          await s.api('session', { method: 'DELETE' });
          if (current === s) {
            forget(p);
            leave();
          }
        } catch (e) {
          if (!revoked(s, e)) report(e);
        }
      },
      'danger'
    )
  );
};
const cities = {
  北京: [39.9, 116.4],
  上海: [31.2, 121.5],
  广州: [23.1, 113.3],
  深圳: [22.5, 114.1],
  成都: [30.6, 104.1],
  杭州: [30.3, 120.2],
  重庆: [29.6, 106.6],
  武汉: [30.6, 114.3],
  西安: [34.3, 108.9],
  香港: [22.3, 114.2],
  台北: [25, 121.5],
  新加坡: [1.3, 103.8],
  东京: [35.7, 139.7],
  纽约: [40.7, -74],
  伦敦: [51.5, -0.1],
};
// Same fractional-year solar calculation as Android SolarTheme.
function night([lat, lon]) {
  const now = new Date(),
    year = now.getUTCFullYear(),
    start = Date.UTC(year, 0);
  const a = (2 * Math.PI * (now - start - 43200000)) / (Date.UTC(year + 1, 0) - start);
  const { sin, cos, PI } = Math;
  const eq =
    229.18 *
    (0.000075 + 0.001868 * cos(a) - 0.032077 * sin(a) - 0.014615 * cos(2 * a) - 0.040849 * sin(2 * a));
  const dec =
    0.006918 -
    0.399912 * cos(a) +
    0.070257 * sin(a) -
    0.006758 * cos(2 * a) +
    0.000907 * sin(2 * a) -
    0.002697 * cos(3 * a) +
    0.00148 * sin(3 * a);
  const angle = ((now.getUTCHours() * 60 + now.getUTCMinutes() + eq + 4 * lon - 720) * PI) / 720;
  const rad = (lat * PI) / 180;
  return sin(rad) * sin(dec) + cos(rad) * cos(dec) * cos(angle) < cos((90.833 * PI) / 180);
}
function theme() {
  const mode = localStorage.theme || 'system';
  const dark =
    mode === 'system'
      ? matchMedia('(prefers-color-scheme:dark)').matches
      : mode === 'solar'
        ? night(cities[localStorage.city] || cities['北京'])
        : mode === 'dark';
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  document.documentElement.style.setProperty('--font', (localStorage.font || 16) + 'px');
}
$('settings').onclick = () => {
  const s = current,
    out = show('设置');
  const release = new URL(import.meta.url).pathname.match(/^\/ui\/([a-f0-9]{64})\//)?.[1] || 'builtin';
  const labelFor = id => id === 'builtin' ? '内置' : id.slice(0, 12);
  const version = el('small', '网页版本 ' + labelFor(release) + ' · 电脑端 ' + (s.version || '未知'));
  const refresh = btn('刷新至新版', () => {
    if (s.busy || speaking()) return toast('请等待当前操作完成');
    if (draft.value || [...s.drafts.values()].some(d => (d !== s.draft && d.text) || d.files.length || d.skill || d.next))
      return toast('有未发送的草稿，请先处理后再更新');
    location.reload();
  });
  refresh.hidden = true;
  out.append(version, refresh);
  fetch('/', {cache: 'no-store', redirect: 'error', signal: s.abort.signal}).then(async response => {
    const id = response.headers.get('X-Codex-Web-Version');
    await response.body?.cancel();
    if (!response.ok || !id || id === release || !/^(builtin|[a-f0-9]{64})$/.test(id)) return;
    refresh.textContent = '刷新至网页版本 ' + labelFor(id);
    refresh.hidden = false;
  }).catch(() => {});
  function pref(key, title, options, fallback) {
    const field = label(out, title, select(options, localStorage[key] || fallback));
    field.onchange = () => {
      localStorage[key] = field.value;
      theme();
    };
    return field;
  }
  pref(
    'theme',
    '外观',
    [
      ['system', '跟随系统'],
      ['light', '明亮'],
      ['dark', '深色'],
      ['solar', '按日出日落切换'],
    ],
    'system'
  );
  pref('city', '日出日落城市', Object.keys(cities), '北京');
  pref('font', '消息字号', ['14', '16', '18', '20', '22'], '16');
  const voice = pref(
    'voiceChoice',
    '语音输入',
    [
      ['codex', '转发给 Mac · Codex 实时语音'],
      ['mac', '转发给 Mac · 离线中文'],
      ['offline', '离线中文 · Vosk'],
      ['browser', '浏览器听写'],
    ],
    s.dictation ? 'codex' : localStorage.voice || 'offline'
  );
  voice.onchange = () => {
    endVoice(true);
    if (voice.value === 'browser' && !confirm('浏览器听写可能把音频发送给浏览器厂商的识别服务，是否继续？')) {
      voice.value = localStorage.voiceChoice || (s.dictation ? 'codex' : 'offline');
      return;
    }
    localStorage.voiceChoice = voice.value;
  };
  out.append(
    el(
      'p',
      s.dictation
        ? 'Mac 支持接收录音。Codex 实时语音需要可用的 API Key，转写仅进入草稿。'
        : '当前电脑未提供远程转写，仍可使用离线中文。'
    )
  );
  pref(
    'language',
    '浏览器听写语言',
    [
      ['zh-CN', '普通话'],
      ['zh-HK', '粤语'],
      ['en-US', '英语'],
      ['ja-JP', '日语'],
    ],
    'zh-CN'
  );
  out.append(
    btn('下载离线中文模型', downloadVoice, 'item'),
    el('p', 'Mac 离线模式使用随包的中文模型。浏览器离线模式首次需准备约 42 MB 的模型。转写只填入草稿。')
  );
  out.append(
    btn(localStorage.notify ? '关闭通知' : '开启任务与追问通知', async (e) => {
      if (localStorage.notify) {
        delete localStorage.notify;
        e.target.textContent = '开启任务与追问通知';
      } else if (window.Notification && (await Notification.requestPermission()) === 'granted') {
        localStorage.notify = '1';
        e.target.textContent = '关闭通知';
      } else toast('浏览器未提供通知权限');
    })
  );
  if (lanPeer?.updatesEnabled) out.append(
    btn(localStorage.autoUpdate ? '关闭自动检查' : '自动检查项目更新', (e) => {
      if (localStorage.autoUpdate) {
        delete localStorage.autoUpdate;
        e.target.textContent = '自动检查项目更新';
      } else {
        localStorage.autoUpdate = '1';
        e.target.textContent = '关闭自动检查';
        updates(s, false);
      }
    }),
    btn('检查更新', () => updates(s, true))
  );
  out.append(btn('切换电脑', () => $('computer').click()));
};
async function updates(s, manual) {
  try {
    const res = await fetch('/updates', { headers: { 'x-codex-web': '1' } });
    if (!res.ok) throw Error('检查失败，请稍后重试');
    const { latest, installed, repo } = await res.json();
    if (s !== current || !latest || !repo) return;
    const compare = (v) => latest.localeCompare(v || installed, 'en', { numeric: true }) > 0;
    const upgrade = compare(installed) || compare(s.version);
    if (
      !manual &&
      (!upgrade ||
        modal.open ||
        localStorage.ignore === latest ||
        latest.split('.').slice(0, 2).join('.') === installed.split('.').slice(0, 2).join('.'))
    )
      return;
    const out = show(upgrade ? '有新版本' : '版本信息');
    out.append(
      el('p', '本地项目 ' + installed + ' · 最新发布 ' + latest + ' · 电脑插件 ' + (s.version || '未知'))
    );
    const link = el('a', '查看发布说明和下载');
    link.href = 'https://github.com/' + repo + '/releases/latest';
    link.target = '_blank';
    link.rel = 'noopener noreferrer';
    out.append(link);
    if (upgrade)
      out.append(
        btn('下次提醒', () => modal.close()),
        btn('忽略此版本', () => {
          localStorage.ignore = latest;
          modal.close();
        })
      );
  } catch (e) {
    if (manual) report(e);
  }
}
theme();
setInterval(theme, 60000);
saved();

if (accessMode || (location.protocol === 'http:' && location.hostname !== '127.0.0.1' && location.hostname !== 'localhost')) {
  document.querySelector('.trust').textContent = '局域网 HTTP · 仅在可信 Wi-Fi 下使用';
  document.querySelector('#pairForm p').textContent = '输入 Mac 菜单栏设置中的 8 位配对码。当前连接未加密。';
  if (location.protocol === 'https:') {
    document.querySelector('.trust').textContent = 'HTTPS · 设备配对';
    document.querySelector('#pairForm p').textContent = '输入 Mac 菜单栏设置中的 8 位配对码。';
  }
  if (passwordMode) {
    document.querySelector('.trust').textContent = location.protocol === 'https:' ? 'HTTPS · 设备配对与密码验证' : 'HTTP 未加密 · 密码和聊天将明文传输';
    document.querySelector('#pairForm p').textContent = '先输入 Mac 上的 8 位配对码，再使用访问密码登录。';
    document.querySelector('label[for="pairData"]').textContent = '一次性配对码';
  }
  $('remember').checked = true;
  $('remember').closest('label').lastChild.textContent = '记住此设备，直到撤销授权';
  $('scanBtn').parentElement.hidden = true;
  $('pairData').placeholder = '8 位配对码';
  $('pairData').inputMode = 'numeric';
  $('pairData').rows = 1;
  $('connect').disabled = true;
  fetch('/lan.json')
    .then((r) => r.json())
    .then((peer) => {
      if (!!peer.passwordRequired !== passwordMode)
        throw Error('访问模式已更改，请刷新网页');
      lanPeer = peer;
      const savedPeer = profiles.find(
        (p) => p.fingerprint === peer.fingerprint && p.address === peer.address
      );
      if (savedPeer && !current) openComputer(savedPeer);
      $('connect').disabled = false;
    })
    .catch(() => toast('未找到网页网关，请检查地址并刷新'));
}
