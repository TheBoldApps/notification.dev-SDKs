const { test } = require('node:test');
const assert = require('node:assert/strict');
const { NotificationDevClient, SdkException } = require('../build/client');

function fixture() {
  const calls = [];
  let callback;
  let attached = 0;
  const native = {
    async invoke(method, json) {
      calls.push([method, JSON.parse(json)]);
      if (method === 'track') return JSON.stringify('event-id');
      if (method === 'getEmail') return 'null';
      if (method === 'openPushSettings') return 'true';
      return null;
    },
    addListener(name, cb) { assert.equal(name, 'onEvent'); callback = cb; attached++; return { remove() { attached--; } }; },
  };
  return {
    client: new NotificationDevClient(native), native, calls,
    emit(name, value) { callback({ name, json: JSON.stringify(value) }); },
    attached: () => attached,
  };
}

test('initialization is shared and failed initialization can be retried', async () => {
  const f = fixture();
  await assert.rejects(f.client.getState(), { code: 'NOT_INITIALIZED' });
  const first = f.client.initialize();
  assert.equal(first, f.client.initialize());
  assert.equal(await first, f.client);
  assert.equal(f.calls.length, 1);
  let attempts = 0;
  f.native.invoke = async () => { if (!attempts++) throw { code: 'INVALID_CONFIGURATION', message: 'Invalid config' }; return null; };
  const retry = new NotificationDevClient(f.native);
  await assert.rejects(retry.initialize(), { code: 'INVALID_CONFIGURATION' });
  await retry.initialize();
  assert.equal(attempts, 2);
});

test('bridge preserves tag/event values and native results', async () => {
  const f = fixture();
  await f.client.initialize();
  await f.client.setTags({ count: 3, premium: true, plan: 'pro' });
  assert.equal(await f.client.track('checkout', { nested: [null, true, { total: 42 }] }), 'event-id');
  assert.equal(await f.client.getEmail(), null);
  assert.equal(await f.client.openPushSettings(), true);
  assert.deepEqual(f.calls[1], ['setTags', { values: { count: 3, premium: true, plan: 'pro' } }]);
  assert.deepEqual(f.calls[2], ['track', { name: 'checkout', properties: { nested: [null, true, { total: 42 }] } }]);
});

test('foreground suppression stays in native code and advanced tap data survives', async () => {
  const f = fixture();
  await f.client.initialize();
  await f.client.suppressForegroundNotifications({ conversationId: 'chat:1', nested: { values: [null, false, 0] } });
  await f.client.suppressForegroundNotifications(null);
  assert.deepEqual(f.calls.slice(1), [
    ['suppressForegroundNotifications', { matchingData: { conversationId: 'chat:1', nested: { values: [null, false, 0] } } }],
    ['suppressForegroundNotifications', { matchingData: null }],
  ]);
  let result;
  f.client.addListener('pendingOpens', value => { result = value; });
  const opens = [{ interactionId: 'opened', openedAt: 1, notification: {
    version: 1, deliveryId: 'delivery', associationId: 'association', expiresAt: 1900000000000,
    title: 'Title', body: 'Body', data: { nested: [1, true, null] },
    collapseId: 'chat:1', threadId: 'chat:1', ttlSeconds: 60, priority: 'normal',
    ios: { sound: null, badge: 0, subtitle: 'Chat', mutableContent: true, interruptionLevel: 'passive' },
    android: { channelId: 'chat', groupKey: 'chat:1', groupSummary: 'Two messages' },
    imageUrl: 'https://example.com/image.jpg', contentAvailable: true,
  } }];
  f.emit('pendingOpens', opens);
  assert.deepEqual(result, opens);
  assert.ok(Object.isFrozen(result[0].notification.ios));
});

test('invalid JSON is rejected before it can be silently changed by serialization', async () => {
  const f = fixture(); await f.client.initialize();
  const cycle = {}; cycle.self = cycle;
  for (const value of [NaN, Infinity, undefined, BigInt(1), new Date(), cycle, () => {}]) {
    await assert.rejects(f.client.track('event', { value }), { code: 'INVALID_ARGUMENT' });
  }
  for (const value of [null, [], {}, NaN]) await assert.rejects(f.client.setTags({ value }), { code: 'INVALID_ARGUMENT' });
  for (const values of [null, [], true]) await assert.rejects(f.client.setTags(values), { code: 'INVALID_ARGUMENT' });
  assert.equal(f.calls.length, 1);
});

test('one native subscription replays immutable state and opens, and cleans up after last removal', async () => {
  const f = fixture(); await f.client.initialize();
  const first = []; const second = []; const opens = []; const diagnostics = [];
  const a = f.client.addListener('states', value => first.push(value));
  f.emit('states', { user: { tags: { plan: 'pro' } } });
  const b = f.client.addListener('states', value => second.push(value));
  await Promise.resolve();
  assert.equal(second[0], first[0]);
  assert.ok(Object.isFrozen(second[0].user.tags));
  f.emit('pendingOpens', [{ interactionId: 'open' }]);
  const c = f.client.addListener('pendingOpens', value => opens.push(value));
  f.emit('diagnostics', { code: 'OLD', message: 'Old diagnostic' });
  const d = f.client.addListener('diagnostics', value => diagnostics.push(value));
  await Promise.resolve();
  assert.equal(opens[0][0].interactionId, 'open');
  assert.deepEqual(diagnostics, []);
  assert.equal(f.attached(), 1);
  a.remove(); a.remove(); b.remove(); c.remove();
  assert.equal(f.attached(), 1);
  d.remove(); assert.equal(f.attached(), 0);
  const e = f.client.addListener('states', () => {});
  assert.equal(f.attached(), 1);
  e.remove();
});

test('replay does not deliver stale state after a newer event or removal', async () => {
  const f = fixture(); await f.client.initialize();
  const a = f.client.addListener('states', () => {});
  f.emit('states', { syncing: false });
  const seen = [];
  const b = f.client.addListener('states', value => seen.push(value));
  f.emit('states', { syncing: true });
  await Promise.resolve();
  assert.deepEqual(seen, [{ syncing: true }]);
  const c = f.client.addListener('states', () => assert.fail('removed listener replayed'));
  c.remove(); await Promise.resolve();
  a.remove(); b.remove();
});

test('registrations using the same callback are independently removable', async () => {
  const f = fixture(); await f.client.initialize();
  const seen = [];
  const listener = value => seen.push(value);
  const first = f.client.addListener('diagnostics', listener);
  const second = f.client.addListener('diagnostics', listener);
  first.remove();
  f.emit('diagnostics', { code: 'LIVE', message: 'Current' });
  assert.equal(seen.length, 1);
  second.remove();
  assert.equal(f.attached(), 0);
});

test('invalid foreground filters cannot clear or change the native filter', async () => {
  const f = fixture();
  await f.client.initialize();
  const cycle = {}; cycle.self = cycle;
  for (const filter of [{}, [], true, '42', undefined, new Date(), {x:NaN}, {x:Infinity}, {x:undefined}, {x:cycle}]) {
    await assert.rejects(f.client.suppressForegroundNotifications(filter), {code:'INVALID_ARGUMENT'});
  }
  assert.equal(f.calls.length, 1);
});

test('Live Activity facade preserves configuration, grants, JSON content and dismissal timestamps', async () => {
  const f = fixture();
  await assert.rejects(f.client.liveActivities.getCapabilities(), {code:'NOT_INITIALIZED'});
  await f.client.initialize();
  await f.client.liveActivities.configure({providerConfigurationId:'provider'});
  await f.client.liveActivities.start({activityId:'order-1',attributes:{name:'Delivery'},content:{items:[0,false,null]},registrationToken:'g'.repeat(43)});
  await f.client.liveActivities.getActivities();
  await f.client.liveActivities.end('order-1', {status:'Delivered'}, 1900000000000);
  assert.deepEqual(f.calls.slice(1), [
    ['liveActivities.configure', {providerConfigurationId:'provider',enablePushToStart:true,enablePushToUpdate:true}],
    ['liveActivities.start', {activityId:'order-1',attributes:{name:'Delivery'},content:{items:[0,false,null]},registrationToken:'g'.repeat(43)}],
    ['liveActivities.getActivities', {}],
    ['liveActivities.end', {activityId:'order-1',content:{status:'Delivered'},dismissalDate:1900000000000}],
  ]);
  await f.client.liveActivities.end('order-1');
  assert.deepEqual(f.calls.at(-1), ['liveActivities.end', {activityId:'order-1',content:{}}]);
});

test('Live Activity state replays, remains immutable and clears after account changes', async () => {
  const f = fixture();
  await f.client.initialize();
  const first = [], second = [];
  const a = f.client.liveActivities.addListener(value => first.push(value));
  const snapshot = [{activityId:'order-1',nativeActivityId:'native-1',state:'active',attributes:{name:'Delivery'},content:{items:[null,false,0]}}];
  f.emit('liveActivities', snapshot);
  const b = f.client.liveActivities.addListener(value => second.push(value));
  await Promise.resolve();
  assert.deepEqual(second, [snapshot]);
  assert.ok(Object.isFrozen(second[0][0].content.items));
  f.emit('liveActivities', []);
  assert.deepEqual(first.at(-1), []);
  assert.deepEqual(second.at(-1), []);
  a.remove(); b.remove();
  assert.equal(f.attached(), 0);
});

test('Live Activity calls reject lossy JSON and retain native unsupported and grant errors', async () => {
  const f = fixture();
  await f.client.initialize();
  await assert.rejects(f.client.liveActivities.start({activityId:'id',attributes:{},content:{value:NaN},registrationToken:'g'.repeat(43)}),{code:'INVALID_ARGUMENT'});
  await assert.rejects(f.client.liveActivities.end('id', {}, Infinity),{code:'INVALID_ARGUMENT'});
  assert.equal(f.calls.length, 1);
  f.native.invoke = async () => { throw {code:'UNSUPPORTED_PLATFORM',message:'iOS required'}; };
  await assert.rejects(f.client.liveActivities.configure({providerConfigurationId:'provider'}),{code:'UNSUPPORTED_PLATFORM'});
  f.native.invoke = async () => { throw {code:'INVALID_LIVE_ACTIVITY_GRANT',message:'Grant expired'}; };
  await assert.rejects(f.client.liveActivities.start({activityId:'id',attributes:{},content:{},registrationToken:'g'.repeat(43)}),{code:'INVALID_LIVE_ACTIVITY_GRANT'});
});

test('login forwards an optional identity token', async () => {
  const f = fixture();
  await f.client.initialize();
  await f.client.login('user-1');
  await f.client.login('user-1', 'jwt-token');
  assert.deepEqual(f.calls.slice(1), [
    ['login', { externalId: 'user-1' }],
    ['login', { externalId: 'user-1', identityToken: 'jwt-token' }],
  ]);
});

test('identity token provider answers native token requests', async () => {
  const f = fixture();
  await f.client.initialize();
  const asked = [];
  await f.client.setIdentityTokenProvider(async (externalId) => { asked.push(externalId); return `token:${externalId}`; });
  f.emit('identityTokenRequest', { requestId: 'r1', externalId: 'user-1' });
  await new Promise((resolve) => setImmediate(resolve));
  f.client.setIdentityTokenProvider(() => { throw new Error('signed out'); });
  await new Promise((resolve) => setImmediate(resolve));
  f.emit('identityTokenRequest', { requestId: 'r2', externalId: 'user-2' });
  await new Promise((resolve) => setImmediate(resolve));
  await f.client.setIdentityTokenProvider(null);
  assert.deepEqual(asked, ['user-1']);
  assert.deepEqual(f.calls.slice(1), [
    ['setIdentityTokenProvider', { enabled: true }],
    ['resolveIdentityToken', { requestId: 'r1', token: 'token:user-1' }],
    ['setIdentityTokenProvider', { enabled: true }],
    ['resolveIdentityToken', { requestId: 'r2', error: 'signed out' }],
    ['setIdentityTokenProvider', { enabled: false }],
  ]);
  assert.equal(f.attached(), 0);
  await assert.rejects(f.client.setIdentityTokenProvider('token'), { code: 'INVALID_ARGUMENT' });
});

const { BackgroundActions, BACKGROUND_ACTION_TASK } = require('../build/backgroundActions');
const tick = () => new Promise((resolve) => setImmediate(resolve));
const actionNotification = {
  version: 1, deliveryId: 'delivery', associationId: 'association', expiresAt: 1900000000000,
  title: 'Order shipped', body: 'Track it', data: { orderId: 'o-1' },
  actions: [
    { id: 'track', title: 'Track', deepLink: 'app://orders/o-1', opensApp: true, destructive: false, requiresUnlock: false },
    { id: 'received', title: 'Mark received', opensApp: false, destructive: false, requiresUnlock: true },
  ],
};
const actionEvent = { actionId: 'received', deliveryId: 'delivery', notification: actionNotification, occurredAt: 1800000000000 };

function backgroundFixture(platform) {
  const f = fixture();
  const tasks = new Map();
  const registry = { registerHeadlessTask(key, provider) { tasks.set(key, provider); } };
  // Enabled-flag calls are recorded separately so the handshake assertions stay focused.
  const enabled = [];
  const invoke = f.native.invoke.bind(f.native);
  f.native.invoke = async (method, json) => {
    if (method === 'setBackgroundActionHandlerEnabled') { enabled.push(JSON.parse(json).enabled); return null; }
    return invoke(method, json);
  };
  return { ...f, tasks, enabled, actions: new BackgroundActions(f.native, platform, registry) };
}

test('onBackgroundAction tells native whether a handler is registered, for the next cold start', () => {
  const f = backgroundFixture('android');
  f.actions.setHandler(async () => {});
  f.actions.setHandler(null);
  f.actions.setHandler(async () => {});
  assert.deepEqual(f.enabled, [true, false, true]);
});

test('button payloads and button opens keep actions and actionId', async () => {
  const f = fixture();
  await f.client.initialize();
  let result;
  f.client.addListener('pendingOpens', (value) => { result = value; });
  const opens = [
    { interactionId: 'action:delivery:track', actionId: 'track', openedAt: 2, notification: actionNotification },
    { interactionId: 'open:delivery', openedAt: 1, notification: actionNotification },
  ];
  f.emit('pendingOpens', opens);
  assert.deepEqual(result, opens);
  assert.equal(result[0].actionId, 'track');
  assert.equal(result[1].actionId, undefined);
  assert.ok(Object.isFrozen(result[0].notification.actions[1]));
});

test('Android registers one SDK-owned headless task that runs the handler and reports completion', async () => {
  const f = backgroundFixture('android');
  const seen = [];
  f.actions.setHandler(async (event) => { seen.push(event); });
  f.actions.setHandler(async (event) => { seen.push(['second', event.actionId]); });
  assert.deepEqual([...f.tasks.keys()], [BACKGROUND_ACTION_TASK]);
  assert.equal(BACKGROUND_ACTION_TASK, 'NotificationDevBackgroundAction');
  assert.equal(f.attached(), 0);
  await f.tasks.get(BACKGROUND_ACTION_TASK)()({ id: 'r1', json: JSON.stringify(actionEvent), deadline: Date.now() + 9000 });
  assert.deepEqual(seen, [['second', 'received']]);
  assert.deepEqual(f.calls, [['completeBackgroundAction', { id: 'r1' }]]);
});

test('handler errors are reported to native and never reject the headless task', async () => {
  const f = backgroundFixture('android');
  f.actions.setHandler(() => { throw new Error('offline'); });
  await f.tasks.get(BACKGROUND_ACTION_TASK)()({ id: 'r1', json: JSON.stringify(actionEvent) });
  f.actions.setHandler(async () => Promise.reject('not an error'));
  await f.tasks.get(BACKGROUND_ACTION_TASK)()({ id: 'r2', json: JSON.stringify(actionEvent) });
  f.native.invoke = async () => { throw new Error('runtime detached'); };
  await f.tasks.get(BACKGROUND_ACTION_TASK)()({ id: 'r3', json: JSON.stringify(actionEvent) });
  assert.deepEqual(f.calls, [
    ['completeBackgroundAction', { id: 'r1', error: 'offline' }],
    ['completeBackgroundAction', { id: 'r2', error: 'onBackgroundAction failed' }],
  ]);
});

test('a removed handler waits for a new one until the deadline, then reports unhandled', async () => {
  const f = backgroundFixture('android');
  f.actions.setHandler(async () => {});
  f.actions.setHandler(null);
  const run = f.tasks.get(BACKGROUND_ACTION_TASK)();
  const late = run({ id: 'late', json: JSON.stringify(actionEvent), deadline: Date.now() + 5000 });
  await tick();
  const seen = [];
  f.actions.setHandler(async (event) => { seen.push(event.actionId); });
  await late;
  f.actions.setHandler(null);
  await run({ id: 'expired', json: JSON.stringify(actionEvent), deadline: Date.now() + 20 });
  assert.deepEqual(seen, ['received']);
  assert.deepEqual(f.calls, [
    ['completeBackgroundAction', { id: 'late' }],
    ['completeBackgroundAction', { id: 'expired', error: 'No NotificationDev.onBackgroundAction handler is registered' }],
  ]);
  assert.throws(() => f.actions.setHandler('handler'), { code: 'INVALID_ARGUMENT' });
});

test('iOS listens before reporting ready, then runs emitted taps and completes each by id', async () => {
  const f = backgroundFixture('ios');
  const seen = [];
  let release;
  f.actions.setHandler(async () => assert.fail('replaced handler ran'));
  f.actions.setHandler(async (event) => {
    seen.push(event);
    if (event.actionId === 'received') await new Promise((resolve) => { release = resolve; });
  });
  assert.equal(f.attached(), 1);
  assert.equal(f.tasks.size, 0);
  await tick();
  assert.deepEqual(f.calls, [['backgroundActionHandlerReady', {}]]);
  f.emit('states', { syncing: false });
  f.emit('backgroundAction', { id: 'r1', json: JSON.stringify(actionEvent), deadline: Date.now() + 24000 });
  f.emit('backgroundAction', { id: 'r2', json: JSON.stringify({ ...actionEvent, actionId: 'other' }), deadline: Date.now() + 24000 });
  await tick();
  assert.deepEqual(seen.map((event) => event.actionId), ['received', 'other']);
  assert.deepEqual(seen[0], actionEvent);
  assert.ok(Object.isFrozen(seen[0].notification.data));
  assert.deepEqual(f.calls.slice(1), [['completeBackgroundAction', { id: 'r2' }]]);
  release();
  await tick();
  assert.deepEqual(f.calls.slice(2), [['completeBackgroundAction', { id: 'r1' }]]);
});

test('background actions need no initialize and do nothing without a native module or on other platforms', async () => {
  const f = backgroundFixture('web');
  f.actions.setHandler(async () => {});
  assert.equal(f.tasks.size, 0);
  assert.equal(f.attached(), 0);
  const tasks = new Map();
  const missing = new BackgroundActions(null, 'android', { registerHeadlessTask: (key, provider) => tasks.set(key, provider) });
  missing.setHandler(async () => {});
  assert.equal(tasks.size, 0);
});
