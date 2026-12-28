import assert from 'node:assert/strict';
import test from 'node:test';
import { actions, historyOnly, mergeWindow, parsePair } from '../web/core.js';

test('cached history never inherits live controls', () => {
  const live = { ready: true, id: 'chat', capabilities: { start: true, interrupt: true, steer: true } };
  assert.equal(actions(live, true).send, 'start');
  assert.equal(actions(live, false).send, null);
  assert.equal(actions(historyOnly(live), true).send, null);
  const busy = actions({ ...live, activeTurnId: 'turn' }, true);
  assert.equal(busy.send, 'steer');
  assert.equal(busy.interrupt, true);
});

test('a linked window uses the Mac model and protects the desktop draft', () => {
  const window = { macSubmit: true, windowLinked: true };
  assert.equal(actions(window, true).model, false);
  assert.equal(actions(window, true).send, 'start');
  assert.equal(actions({ ...window, windowBlocked: true }, true).send, null);
  assert.equal(actions({ ...window, recordedActivity: {} }, true).send, null);
});

test('delta keeps unchanged rows, removes old ones and rejects version gaps', () => {
  const turns = [{ id: 'a' }, { id: 'b' }];
  const previous = { deviceId: 'mac', version: 1, threads: [{ id: 'chat', turns }] };
  const patch = (baseVersion, turnOrder, turns = []) => ({
    sync: 'delta', deviceId: 'mac', version: 2, baseVersion, threads: [{ id: 'chat', turns, turnOrder }],
  });
  assert.equal(mergeWindow(patch(0, ['a']), previous), null);
  assert.equal(mergeWindow(patch(1, ['missing']), previous), null);
  assert.equal(mergeWindow(patch(1, ['a', 'b']), previous).threads[0].turns, turns);
  const next = mergeWindow(patch(1, ['c', 'a'], [{ id: 'c' }]), previous).threads[0].turns;
  assert.deepEqual(next, [{ id: 'c' }, { id: 'a' }]);
  assert.equal(next[1], turns[0]);
});

test('pairing rejects stale codes and discards extra configuration fields', () => {
  const pair = { address: 'https://127.0.0.1:1234', fingerprint: 'a'.repeat(64), code: 'b'.repeat(32) };
  assert.deepEqual(parsePair(JSON.stringify({ ...pair, secret: 'test' })), pair);
  assert.throws(() => parsePair(JSON.stringify({ ...pair, expiresAt: new Date(0).toISOString() })));
});

test('live window updates preserve history and never elevate an AX session', () => {
  const row = { id: 'chat', ready: false, windowLinked: true, macSubmit: true, windowBusy: true,
    windowTurnId: 'turn', connectionMode: 'window', windowBlocked: true, windowDraft: false,
    turns: [{ id: 'turn', status: 'interrupted' }] };
  const base = { version: 40, deviceId: 'mac', threads: [row] };
  const patch = { sync: 'window', baseVersion: 40, version: 41, deviceId: 'mac',
    threads: [{ id: 'chat', connectionMode: 'window', ready: true, windowLinked: true,
      windowBusy: true, windowReply: 'hello', windowDraft: false, recordedActivity: { summary: 'working' } }] };
  const merged = mergeWindow(patch, base);
  const current = merged.threads[0];
  assert.equal(current.turns, row.turns);
  assert.equal(current.ready, false);
  assert.equal(current.windowReply, 'hello');
  assert.equal(actions(current, true).send, 'window-follow-up');
  assert.equal(actions({ ...current, windowDraft: true }, true).send, null);
  assert.equal(actions({ ...current, openingDesktop: true }, true).send, null);
  assert.equal(actions({ ...current, windowTurnId: null }, true).send, null);
  assert.equal(actions(historyOnly(current), true).send, null);
  assert.equal(actions(current, false).send, null);
  assert.equal(mergeWindow(patch, merged), null);
  assert.equal(mergeWindow({ ...patch, deviceId: 'other' }, base), null);
  assert.equal(mergeWindow(patch, { ...base, threads: [{...row, id:'other'}] }), null);
  const done = mergeWindow({ sync:'delta', deviceId:'mac', baseVersion:41, version:42, threads:[
    { id:'chat', turns:[{id:'turn',status:'completed'}], turnOrder:['turn'] }
  ]}, merged);
  assert.equal(done.threads[0].windowReply, undefined);
  assert.equal(done.threads[0].turns[0].status, 'completed');
});

test('minimized updates keep protocol queue separate from desktop editing', () => {
  const row = { id: 'c', macSubmit: true, ready: false, connectionMode: 'window', windowLinked: true,
    windowBusy: true, windowTurnId: 't', windowDraft: true, protocolQueue: true };
  const patch = { ...row, windowMinimized: true };
  const result = mergeWindow({ sync: 'window', deviceId: 'd', version: 2, baseVersion: 1, threads: [patch] },
    { deviceId: 'd', version: 1, threads: [row] }).threads[0];
  assert.equal(result.windowMinimized, true);
  assert.equal(actions(result, true).queue, true);
  assert.equal(actions(result, true).interrupt, true);
  assert.equal(actions(result, true).send, null);
  assert.equal(actions({ ...result, protocolQueue: false }, true).queue, false);
  for (const invalid of [{ ...result, windowTurnId: null }, { ...result, openingDesktop: true }, historyOnly(result)]) {
    assert.ok(!actions(invalid, true).interrupt && !actions(invalid, true).queue);
  }
  assert.ok(!actions(result, false).interrupt && !actions(result, false).queue);
});

test('protocol previews are scoped to a device, session baseline and active turn', () => {
  const thread = {id:'a', ready:true, streaming:true, activeTurnId:'turn', connectionMode:'appServer',
    capabilities:{steer:true,interrupt:true}, turns:[]};
  const before = {deviceId:'mac', version:4, threads:[thread]};
  const row = {id:'a', activeTurnId:'turn', streamReply:'逐字', capabilities:{start:true}};
  const patch = {sync:'stream', deviceId:'mac', version:5, baseVersion:4, threads:[row]};
  const current = mergeWindow(patch,before).threads[0];
  assert.equal(current.streamReply,'逐字');
  assert.equal(current.turns,thread.turns);
  assert.equal(actions(current,true).send,'steer');
  assert.equal(actions(current,true).interrupt,true);
  assert.equal(current.capabilities.start,undefined);
  for (const changes of [{deviceId:'b'}, {baseVersion:2}, {threads:[{...row,id:'b'}]},
    {threads:[{...row,activeTurnId:'next'}]}]) assert.equal(mergeWindow({...patch,...changes},before),null);
  assert.equal(mergeWindow(patch,{...before,threads:[historyOnly(thread)]}),null);
});

test('idle reuses only the acknowledged live snapshot and rejects malformed patches', () => {
  const prior = { deviceId: 'mac', version: 1, threads: [{ id: 'chat', turns: [{ id: 'a' }] }] };
  const idle = { deviceId: 'mac', version: 2, baseVersion: 1, sync: 'idle', threads: [] };
  const next = mergeWindow(idle, prior);
  assert.equal(next.threads, prior.threads);
  assert.equal(next.version, 2);
  assert.equal(mergeWindow(idle, next), null);
  for (const bad of [{deviceId:'other'}, {sync:'unknown'}, {version:1}, {threads:prior.threads}])
    assert.equal(mergeWindow({...idle,...bad}, prior), null);
  const patch = { id: 'chat', turns: [], turnOrder: ['a'] };
  for (const bad of [{id:'other'}, {turnOrder:['a','a']}, {turns:[{id:'b'}]},
    {turns:[{id:'a'},{id:'a'}]}, {turns:null}])
    assert.equal(mergeWindow({...idle, sync:'delta', threads:[{...patch,...bad}]}, prior), null);
  assert.equal(mergeWindow({...idle, sync:'delta', deviceId:'other', threads:[patch]}, prior), null);
});
