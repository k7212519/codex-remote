const $ = (id) => document.getElementById(id);
const token = location.hash.slice(1) || sessionStorage.token;
sessionStorage.token = token;
history.replaceState(null, '', '/');
let until = 0,
  revision = 0,
  busy = false,
  stamp;
const pages = [...document.querySelectorAll('[data-page]')];
const navigation = [...document.querySelectorAll('nav [data-go]')];
function showPage(id) {
  const selected = navigation.find(button => button.dataset.go === id);
  if (!selected) return;
  if (id !== 'home') setAddingDevice(false);
  for (const page of pages) page.hidden = page.id !== id;
  for (const button of navigation) button.removeAttribute('aria-current');
  selected.setAttribute('aria-current', 'page');
  $('title').textContent = [...selected.childNodes].find(n => n.nodeType === Node.TEXT_NODE).textContent;
  $('content').scrollTop = 0;
  $('error').textContent = '';
}
document.querySelectorAll('[data-go]').forEach(button => {
  button.onclick = () => showPage(button.dataset.go);
});
function symbol(id) {
  const icon = document.createElementNS('http://www.w3.org/2000/svg','svg');
  const use = document.createElementNS(icon.namespaceURI,'use');
  use.setAttribute('href','#' + id);
  icon.append(use);
  icon.setAttribute('aria-hidden','true');
  return icon;
}
$('rotate').prepend(symbol('scan'));
$('copyURL').onclick = async () => {
  try {
    await navigator.clipboard.writeText($('url').textContent);
    $('copyURL').textContent = '已复制';
    setTimeout(() => $('copyURL').replaceChildren(symbol('copy')), 1500);
  } catch {
    const range = document.createRange();
    range.selectNodeContents($('url'));
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    if (!document.execCommand('copy')) $('error').textContent = '地址已选中，请按 ⌘C 复制';
  }
};
// Contour lines are decorative and never overlap the QR code.
for (let i=0; i<36; i++) {
  const path = document.createElementNS('http://www.w3.org/2000/svg','path');
  path.setAttribute('d', 'M 65 ' + (278 + i*1.1) + ' C 285 ' + (271 - i*4.2) +
    ' 255 ' + (66 - i*5.3) + ' 410 ' + (113 - i*2.2) + ' S 545 ' +
    (170 + i*1.3) + ' 635 ' + (60 + i*4));
  $('waves').append(path);
}
async function call(path, data) {
  const r = await fetch('/api/' + path, {
    method: data ? 'POST' : 'GET',
    headers: { authorization: 'Bearer ' + token, 'content-type': 'application/json' },
    body: JSON.stringify(data),
  });
  const v = await r.json();
  if (!r.ok) throw Error(v.error);
  return v;
}
function qr(id, text) {
  const q = qrcode(0, 'M');
  q.addData(text);
  q.make();
  $(id).innerHTML = q.createSvgTag(4, 16);
}
let deviceCount = 0;
function setAddingDevice(expanded) {
  $('pairedSummary').hidden = !deviceCount;
  $('pairTitle').hidden = !!deviceCount;
  $('pairGuide').hidden = !!deviceCount && !expanded;
  $('addDevice').setAttribute('aria-expanded', String(expanded));
  $('addDevice').classList.toggle('primary', !expanded);
  $('addDevice').textContent = expanded ? '收起' : '添加设备';
}
$('addDevice').onclick = () => {
  const expand = $('pairGuide').hidden;
  setAddingDevice(expand);
  if (expand && until <= Date.now()) run(() => pair());
};

function clearCode(action = '生成配对码', message = '') {
  until = 0;
  $('pin').textContent = '';
  $('expires').textContent = message;
  $('rotate').hidden = !action;
  $('rotate').replaceChildren(symbol('scan'), action);
}
async function update(init = false, refresh = false) {
  const rev = ++revision,
    s = await call('status');
  if (rev !== revision) return;
  const c = s.config || {},
    g = s.gateway;
  if (init) {
    for (const k of ['name', 'port', 'webPort', 'codexBinary']) if (c[k]) $(k).value = c[k];
    $('all').checked = c.allowSelectedChats !== false;
    $('ids').value = (c.threads || []).map((t) => t.id).join('\n');
  }
  if (init || refresh) {
    const old = $('host').value || c.host;
    $('host').replaceChildren(...s.addresses.map((a) => new Option(a.name + ' · ' + a.address, a.address)));
    if (s.addresses.some((a) => a.address === old)) $('host').value = old;
    if (!s.addresses.length) $('error').textContent = '未发现局域网地址，请连接 Wi-Fi 后刷新。';
  }
  if (init || enabled !== !!s.passwordEnabled) {
    enabled = !!s.passwordEnabled;
    $('requirePassword').checked = enabled;
    $('publicOrigin').value = s.publicOrigin || '';
    passwordFields();
  }
  if (init) {
    $('tlsEnabled').checked = !!s.webTls?.enabled;
    for (const field of ['cert','key','domain']) $(field).value = s.webTls?.[field] || '';
    tlsFields(false);
  }
  $('tlsStatus').textContent = s.webTls?.enabled ? '当前使用 HTTPS · 证书由你自行管理' : '当前使用 HTTP · 密码、配对凭据及聊天内容会明文传输，仅适用于可信网络。';
  $('webCert').hidden = !g.webFingerprint;
  $('webFingerprint').textContent = g.webFingerprint || '';
  $('state').textContent = g.running ? '服务运行中' : '服务未开启';
  $('offline').hidden = g.running;
  $('computer').textContent = c.name || '我的 Mac';
  $('version').textContent = 'Codex Remote ' + s.version;
  $('count').textContent = g.devices.length || '';
  $('authSummary').textContent = enabled ? '已开启' : '未开启';
  $('scheme').textContent = s.webTls?.enabled ? 'HTTPS' : 'HTTP';
  $('deviceHint').hidden = !g.devices.length;
  const paired = g.devices.length ? '已配对 ' + g.devices.length + ' 台设备' : '';
  $('deviceTitle').textContent = paired || '设备列表';
  $('pairedCount').querySelector('span').textContent = paired;
  if (init || deviceCount !== g.devices.length) {
    const expanded = g.devices.length < deviceCount && g.devices.length > 0 && !$('pairGuide').hidden;
    deviceCount = g.devices.length;
    setAddingDevice(expanded);
  }
  $('state').className = g.running ? 'on' : '';
  $('live').hidden = !g.running;
  if (g.running && !g.pinAvailable && until) {
    if (until <= Date.now()) tick();
    else clearCode();
  }
  $('start').textContent = g.running ? '应用设置并生成新码' : '启用局域网访问';
  if (g.running && g.webAddress) {
    const link = g.pairingURL || g.webAddress;
    if ($('qr').dataset.link !== link) {
      $('qr').dataset.link = link;
      $('url').textContent = g.webAddress;
      qr('qr', link);
    }
  } else clearCode();
  $('desktop').textContent =
    g.chats.some((c) => c.appServer) ? '已直连 Codex 运行时' :
    g.chats.some((c) => c.macRun) ? 'Mac 正在实时执行手机任务' :
    g.chats.some((c) => c.ready)
    ? '桌面会话已就绪'
    : g.chats.some((c) => c.windowLinked)
      ? '正在同步桌面窗口'
      : g.running ? '尚未连接实时桌面会话' : '服务已停止';
  const key = JSON.stringify([g.running,g.devices.map((d) => [d.id, d.recentlyOnline, Math.floor(d.lastSeen / 60000)])]);
  if (key !== stamp) {
    stamp = key;
    $('devices').replaceChildren();
    if (!g.devices.length) {
      const text = document.createElement('p');
      text.className = 'empty';
      text.textContent = g.running ? '暂无已配对设备' : '开启服务后可管理已配对设备';
      $('devices').append(text);
    }
    for (const d of g.devices) {
      const row = document.createElement('div'),
        b = document.createElement('button');
      row.className = 'device';
      const status = document.createElement('span');
      status.textContent = d.recentlyOnline ? '在线' : '离线';
      if (d.recentlyOnline) status.className = 'online';
      const identity = document.createElement('div');
      identity.textContent = d.name;
      const when = d.lastSeen || d.createdAt;
      if (when) {
        const time = document.createElement('small');
        time.textContent = (d.lastSeen ? '上次访问 ' : '配对于 ') +
          new Date(when).toLocaleString('zh-CN', {month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'});
        identity.append(time);
      }
      row.append(symbol('phone'),identity,status);
      b.textContent = '撤销';
      b.onclick = () => run(() => call('revoke', { id: d.id }));
      row.append(b);
      $('devices').append(row);
    }
  }
}
async function run(fn) {
  if (busy) return;
  busy = true;
  revision++;
  $('error').textContent = '';
  try {
    await fn();
    await update();
  } catch (e) {
    $('error').textContent = e.message;
  } finally {
    busy = false;
  }
}
async function pair(config) {
  clearCode('', '正在生成配对码…');
  try {
    const p = await call('pairing', { mode: 'existing', rotate: true, apply: !!config, config });
    until = Date.parse(p.expiresAt);
    if (!p.pin || !Number.isFinite(until)) throw Error('未获取到配对码，请重试。');
    $('pin').textContent = p.pin;
  } catch (error) {
    clearCode('重试');
    throw error;
  }
  if (config) {
    showPage('home');
    if (deviceCount) setAddingDevice(true);
  }
  tick();
}
function tick() {
  if (!until) return;
  const seconds = Math.ceil((until - Date.now()) / 1000);
  if (seconds <= 0) clearCode('重新生成', '配对码已过期');
  else $('expires').textContent = '剩余 ' + seconds + ' 秒 · 仅限一次';
}
$('settings').onsubmit = (e) => {
  e.preventDefault();
  run(() =>
    pair({
      mode: 'existing',
      host: $('host').value,
      port: +$('port').value,
      webPort: +$('webPort').value,
      name: $('name').value,
      codexBinary: $('codexBinary').value,
      allowSelectedChats: $('all').checked,
      threads: $('all').checked
        ? []
        : $('ids')
            .value.split(/\s+/)
            .filter(Boolean)
            .map((id) => ({ id })),
    })
  );
};
$('rotate').onclick = () => run(() => pair());
$('stop').onclick = () => run(() => call('stop', {}));
$('refresh').onclick = () => run(() => update(false, true));
function tlsFields(changed) {
  const checked = $('tlsEnabled').checked;
  $('tlsFields').hidden = !checked;
  $('cert').required = $('key').required = checked;
  $('applyTls').hidden = !changed && !checked;
  $('tlsResult').textContent = '';
}
$('tlsEnabled').onchange = () => tlsFields(true);
for (const field of ['cert', 'key']) {
  const button = $(field === 'cert' ? 'chooseCert' : 'chooseKey');
  const picker = window.webkit?.messageHandlers?.choosePEM;
  button.hidden = !picker;
  button.onclick = () => picker.postMessage(field);
}
$('tlsForm').onsubmit = event => {
  event.preventDefault();
  run(async () => {
    const enabled = $('tlsEnabled').checked;
    try {
      await call('web-tls', {enabled, cert:$('cert').value.trim(), key:$('key').value.trim(), domain:$('domain').value.trim()});
      clearCode();
      tlsFields(false);
      $('tlsResult').textContent = '已应用。更换协议或域名后，请用新地址重新配对。';
    } catch (e) {
      $('tlsResult').textContent = e.message;
    }
  });
};
let enabled;
function passwordFields() {
  const checked = $('requirePassword').checked;
  $('passwordState').textContent = enabled
    ? '已开启 · 更改密码后所有浏览器需要重新登录，设备配对保留。'
    : '未开启 · 当前仅需设备配对。';
  $('passwordForm').hidden = !enabled && !checked;
  $('passwordFields').hidden = !checked;
  $('newPassword').required = $('confirmPassword').required = checked;
  $('publicOrigin').disabled = !checked;
  $('savePassword').textContent = !checked ? '确认关闭访问密码' : enabled ? '更改访问密码' : '启用访问密码';
  $('passwordNotice').textContent = checked
    ? '保存会重启连接服务。网页协议不变，使用 HTTP 时密码将明文传输。'
    : '关闭后将停用公网代理，网页协议保持不变。之前已配对的设备可直接访问。';
}
$('requirePassword').onchange = () => {
  $('passwordResult').textContent = '';
  $('newPassword').value = $('confirmPassword').value = '';
  passwordFields();
};
$('passwordForm').onsubmit = e => {
  e.preventDefault();
  run(async () => {
    const check = $('requirePassword').checked;
    const password = $('newPassword').value;
    if (check && password !== $('confirmPassword').value) {
      $('passwordResult').textContent = '两次输入的密码不一致';
      return;
    }
    try {
      await call('password', check ? {action:'set', password, origin:$('publicOrigin').value.trim()} : {action:'disable'});
      clearCode();
      if ($('publicOrigin').value && check) $('publicOrigin').value = $('publicOrigin').value.trim();
      $('passwordResult').textContent = check
        ? (enabled ? '密码已更新，请在已配对的设备上重新登录。' : '已开启。已配对设备下次连接需要输入密码。')
        : '已关闭访问密码';
    } catch (error) {
      $('passwordResult').textContent = error.message;
    } finally {
      $('newPassword').value = $('confirmPassword').value = '';
    }
  });
};
run(() => update(true));
setInterval(tick, 1000);
setInterval(() => {
  if (!busy) update().catch((e) => ($('error').textContent = e.message));
}, 3500);
