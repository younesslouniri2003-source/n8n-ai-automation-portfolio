// End-to-end customer journey through the REAL n8n workflows (webhooks -> n8n -> PostgreSQL).
// Every guest/staff action goes over HTTP to n8n exactly like the frontend does.
// The database is only used to (a) move the test clock and (b) read back state for assertions.
// Scheduled jobs (RG 06, RG 07) are started with the n8n CLI, the same way the schedule would.
//
// Needs: local PostgreSQL + a running n8n with the workflows imported and published (see README "Run the tests").
// Env: N8N_WEBHOOK_URL (default http://127.0.0.1:5678/webhook), N8N_CLI (command that runs the n8n CLI).
// Run: npm run test:e2e
import { test, describe, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { resetDatabase, connect, setClockDays, q, uuid, STAFF, MANAGER } from './lib/db.mjs';

const BASE = process.env.N8N_WEBHOOK_URL || 'http://127.0.0.1:5678/webhook';
const N8N_CLI = process.env.N8N_CLI || '/home/user/n8n-local/start.sh';
const WF_DAILY = process.env.WF_DAILY_ID || 'rgEmberThyme0006';
const WF_DISPATCH = process.env.WF_DISPATCH_ID || 'rgEmberThyme0007';

let admin;
const log = (...a) => console.log('   ', ...a);

async function api(method, path, body, headers = {}) {
  const res = await fetch(`${BASE}/${path}`, {
    method,
    headers: { 'content-type': 'application/json', ...headers },
    body: method === 'GET' ? undefined : JSON.stringify(body ?? {}),
  });
  const text = await res.text();
  let json;
  try { json = JSON.parse(text); } catch { json = { raw: text }; }
  // the workflow's Respond node must turn the DB function's http_status into the real HTTP status
  if (json.http_status !== undefined) assert.equal(res.status, json.http_status, `${path}: HTTP ${res.status} vs body ${json.http_status}`);
  return { ...json, http: res.status };
}
const post = (path, body, headers) => api('POST', path, body, headers);
const staff = (path, body, token = STAFF) => post(path, body, { 'x-staff-token': token });

/** Runs a workflow once through the n8n CLI (manual trigger) and returns the last node's first item. */
function runWorkflow(id) {
  const out = execFileSync(N8N_CLI, ['execute', `--id=${id}`, '--rawOutput'], {
    encoding: 'utf8',
    env: { ...process.env, N8N_RUNNERS_BROKER_PORT: '5690', N8N_PORT: '5691' },
    maxBuffer: 50 * 1024 * 1024,
  });
  const start = out.search(/^\{/m);
  const run = JSON.parse(out.slice(start));
  assert.equal(run.status ?? (run.finished ? 'success' : 'error'), 'success', `workflow ${id} failed`);
  const runData = run.data.resultData.runData;
  return { lastNode: run.data.resultData.lastNodeExecuted, runData };
}
const nodeJson = (runData, name) => (runData[name]?.[0]?.data?.main?.flatMap((o) => o ?? []) ?? []).map((i) => i.json);

const today = async (offsetDays = 0) =>
  (await q(admin, `select to_char(rg.local_today() + $1::int, 'YYYY-MM-DD') d`, [offsetDays]))[0].d;

before(async () => {
  resetDatabase();
  admin = await connect(false);
  await setClockDays(admin, 0);
});
after(async () => admin?.end());

describe('Customer journey through n8n: Alice and her friend Bob at "Ember & Thyme"', () => {
  const aliceSession = uuid();
  let alice, aliceReferralCode, orderId, reviewToken, bob;

  test('Day 0 · Alice scans the QR code on table T04 and taps YES', async () => {
    let r = await post('rg/scan', { session_id: aliceSession, table_code: 'T04' });
    assert.equal(r.http, 200, JSON.stringify(r));
    r = await post('rg/scan', { session_id: aliceSession, table_code: 'T04', choice: 'yes' });
    assert.equal(r.http, 200);
    log('scan logged, choice=yes');
  });

  test('Day 0 · an invalid form is rejected field by field (nothing is created)', async () => {
    const r = await post('rg/register', {
      session_id: aliceSession, table_code: 'T04', full_name: 'A', phone: '12', email: 'not-an-email', date_of_birth: '2099-01-01',
      marketing_consent: true, consent_text_version: 'v1',
    });
    assert.equal(r.http, 422);
    assert.deepEqual(Object.keys(r.fields).sort(), ['date_of_birth', 'email', 'full_name', 'phone']);
    log('422 with fields:', Object.keys(r.fields).join(', '));
  });

  test('Day 0 · Alice registers: unique ID, unique reward code, valid 24 days, exact confirmation text', async () => {
    alice = await post('rg/register', {
      session_id: aliceSession, table_code: 'T04', full_name: 'Alice Martin', phone: '06 11 22 33 44',
      email: 'alice@example.com', date_of_birth: '1994-05-17', marketing_consent: true, consent_text_version: 'v1',
    });
    assert.equal(alice.http, 201, JSON.stringify(alice));
    assert.match(alice.customer.id, /^[0-9a-f-]{36}$/);
    assert.match(alice.reward.code, /^WLC-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$/);
    assert.equal(alice.reward.valid_until_local, await today(24));
    assert.equal(alice.message,
      'Congratulations! Your complimentary appetizer is waiting for you on your next visit. Your reward is valid for 24 days.');
    log(`customer ${alice.customer.id.slice(0, 8)}…, reward ${alice.reward.code}, valid until ${alice.reward.valid_until_local}`);
  });

  test('Day 0 · submitting again (other phone format) does not create a duplicate or a second reward', async () => {
    const r = await post('rg/register', {
      session_id: uuid(), table_code: 'T04', full_name: 'Alice Martin', phone: '+33611223344',
      email: 'ALICE@example.com', date_of_birth: '1994-05-17', marketing_consent: true, consent_text_version: 'v1',
    });
    assert.equal(r.http, 200);
    assert.equal(r.already_registered, true);
    assert.equal(r.reward, undefined);
    assert.equal((await q(admin, `select count(*)::int n from rg.customers`))[0].n, 1);
    assert.equal((await q(admin, `select count(*)::int n from rg.rewards`))[0].n, 1);
    log('already_registered=true, still 1 customer and 1 reward');
  });

  test('Day 0 · the menu comes from the database; the AI assistant fails safe when the model is unreachable', async () => {
    const menu = await api('GET', 'rg/menu');
    assert.equal(menu.http, 200);
    assert.equal(menu.items.length, 18);
    // Locally n8n has no OpenAI key, so this exercises the outage path: the guest gets a safe
    // answer and staff are alerted. The model itself is tested separately in n8n cloud.
    const chat = await post('rg/chat', { session_id: aliceSession, table_code: 'T04', message: 'Is the hummus gluten free?', device_token: alice.device_token });
    assert.equal(chat.http, 200);
    assert.equal(chat.escalated, true);
    assert.deepEqual(chat.dishes, []);
    log(`menu: ${menu.items.length} dishes; chat fallback: "${chat.reply}"`);
  });

  test('Day 0 · Alice orders from her phone; prices are computed server-side; a retry does not duplicate', async () => {
    const menu = await api('GET', 'rg/menu');
    const shawarma = menu.items.find((i) => i.slug === 'chicken-shawarma');
    const lemonade = menu.items.find((i) => i.slug === 'mint-lemonade');
    const body = {
      session_id: aliceSession, table_code: 'T04', device_token: alice.device_token, idempotency_key: 'e2e-alice-0001',
      items: [{ menu_item_id: shawarma.id, quantity: 2, modifiers: ['Extra chicken'], price_cents: 1 }, { menu_item_id: lemonade.id, quantity: 1 }],
    };
    const r = await post('rg/order', body);
    assert.equal(r.http, 201, JSON.stringify(r));
    assert.equal(r.subtotal_cents, 2 * (1750 + 400) + 450);
    orderId = r.order_id;
    const again = await post('rg/order', body);
    assert.equal(again.duplicate, true);
    assert.equal(again.order_id, orderId);
    const [o] = await q(admin, `select customer_id from rg.orders where id=$1`, [orderId]);
    assert.equal(o.customer_id, alice.customer.id);
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='staff_new_order'`))[0].n, 1);
    log(`order ${orderId.slice(0, 8)}… €${(r.subtotal_cents / 100).toFixed(2)} linked to Alice + table T04; staff notified once`);
  });

  test('Day 0 · staff board, status updates, invalid jump refused', async () => {
    const board = await staff('rg/staff/board', {});
    assert.equal(board.http, 200);
    assert.ok(board.orders.some((o) => o.order_id === orderId));
    assert.equal((await staff('rg/staff/order-status', { order_id: orderId, status: 'served' })).http, 409);
    for (const s of ['accepted', 'preparing', 'served']) {
      assert.equal((await staff('rg/staff/order-status', { order_id: orderId, status: s })).http, 200);
    }
    assert.equal((await post('rg/staff/board', {}, { 'x-staff-token': 'wrong' })).http, 401);
    log('new -> accepted -> preparing -> served; bad token = 401');
  });

  test('Day 0 · the welcome reward cannot be used on the same visit ("next visit")', async () => {
    const r = await staff('rg/staff/redeem', { code: alice.reward.code, phone_last4: '3344', table_code: 'T04' });
    assert.equal(r.http, 409);
    assert.equal(r.error, 'not_yet_valid');
    log('redeem today -> 409 not_yet_valid');
  });

  test('Day 0 · staff close table T04: visit completed, points, delayed review request, referral code', async () => {
    const r = await staff('rg/staff/close-table', { table_code: 'T04' });
    assert.equal(r.http, 200, JSON.stringify(r));
    const v = r.visits[0];
    assert.equal(v.points_awarded, 10 + 47);
    assert.equal(v.review_requested, true);
    assert.match(v.referral_code, /^ALICE-[A-HJ-NP-Z2-9]{4}$/);
    aliceReferralCode = v.referral_code;
    const again = await staff('rg/staff/close-table', { table_code: 'T04' });
    assert.equal(again.visits.length, 0);
    const [n] = await q(admin, `select payload from rg.notifications where type='review_request'`);
    reviewToken = n.payload.review_token;
    log(`+${v.points_awarded} points, review request queued, referral code ${aliceReferralCode}`);
  });

  test('Day 0 +3h · dispatcher (dry run) handles the due messages; reward code is scrubbed from the outbox', async () => {
    await setClockDays(admin, 0.15);
    const { runData } = runWorkflow(WF_DISPATCH);
    const marked = nodeJson(runData, 'Mark notification').map((x) => x.r);
    assert.ok(marked.length >= 3, JSON.stringify(marked));
    assert.ok(marked.every((m) => m.ok));
    const rows = await q(admin, `select type, status, payload from rg.notifications order by created_at`);
    const welcome = rows.find((x) => x.type === 'welcome_confirmation');
    assert.equal(welcome.status, 'dry_run');
    assert.equal(welcome.payload.reward_code, undefined);
    assert.equal(rows.find((x) => x.type === 'review_request').status, 'dry_run');
    const previews = nodeJson(runData, 'Status: dry_run').map((x) => x.preview);
    log(`${marked.length} messages marked dry_run:`, previews.join(' || '));
    const second = runWorkflow(WF_DISPATCH);
    assert.equal(nodeJson(second.runData, 'Mark notification').length, 0, 'nothing is processed twice');
  });

  test('Day 0 +3h · Alice leaves a review once; the public review link is offered regardless of rating', async () => {
    const ctx = await post('rg/review-context', { token: reviewToken });
    assert.equal(ctx.first_name, 'Alice');
    const r = await post('rg/review', { token: reviewToken, rating: 5, comment: 'Lovely shawarma!' });
    assert.equal(r.http, 201);
    assert.ok(r.public_review_url);
    assert.equal((await post('rg/review', { token: reviewToken, rating: 4 })).http, 409);
    log('review stored once; second submit 409');
  });

  test('Day 25 · daily job: unredeemed welcome reward extended once by 7 days + one reminder', async () => {
    await setClockDays(admin, 25);
    const { runData } = runWorkflow(WF_DAILY);
    const [summary] = nodeJson(runData, 'Run summary');
    assert.equal(summary.rewards_extended_with_reminder, 1);
    log('RG 06 run summary:', JSON.stringify(summary));
    assert.equal((await q(admin, `select count(*)::int n from rg.reward_events where event='extended'`))[0].n, 1);
    const [rw] = await q(admin, `select status, extensions_used, to_char(rg.local_date(expires_at - interval '1 second'),'YYYY-MM-DD') until
                                 from rg.rewards where customer_id=$1 and type='welcome'`, [alice.customer.id]);
    assert.deepEqual([rw.status, rw.extensions_used, rw.until], ['active', 1, await today(7)]);
    runWorkflow(WF_DAILY);  // same day again
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='reward_reminder'`))[0].n, 1);
    assert.equal((await q(admin, `select extensions_used from rg.rewards where customer_id=$1 and type='welcome'`, [alice.customer.id]))[0].extensions_used, 1);
    log(`extended to ${rw.until}; rerun same day: still 1 extension, 1 reminder`);
  });

  test('Day 26 · Bob scans table T08 with Alice\'s referral link and registers', async () => {
    await setClockDays(admin, 26);
    const bobSession = uuid();
    await post('rg/scan', { session_id: bobSession, table_code: 'T08', choice: 'yes', referral_code: aliceReferralCode });
    bob = await post('rg/register', {
      session_id: bobSession, table_code: 'T08', full_name: 'Bob Durand', phone: '+33622222222', email: 'bob@example.com',
      date_of_birth: '1992-11-02', marketing_consent: true, consent_text_version: 'v1', referral_code: aliceReferralCode.toLowerCase(),
    });
    assert.equal(bob.http, 201, JSON.stringify(bob));
    assert.equal(bob.referral.status, 'pending');
    bob.session = bobSession;
    log(`Bob registered, referral pending (code ${aliceReferralCode})`);
  });

  test('Day 26 · self-referral from Alice\'s own phone is rejected', async () => {
    const r = await post('rg/register', {
      session_id: uuid(), table_code: 'T08', full_name: 'Alicia Fake', phone: '+33633333333', email: 'fake@example.com',
      date_of_birth: '1990-01-01', marketing_consent: false, consent_text_version: 'v1', referral_code: aliceReferralCode,
      device_token: alice.device_token,
    });
    assert.equal(r.referral.status, 'rejected');
    assert.equal(r.referral.reason, 'self_referral_same_device');
    log('rejected: self_referral_same_device');
  });

  test('Day 26 · Alice is at Bob\'s table: staff redeem her (extended) appetizer with code + last 4 phone digits', async () => {
    assert.equal((await staff('rg/staff/redeem', { code: alice.reward.code, phone_last4: '0000', table_code: 'T08' })).error, 'ownership_mismatch');
    const lookup = await staff('rg/staff/lookup', { phone: '06 11 22 33 44' });
    assert.equal(lookup.http, 200);
    const r = await staff('rg/staff/redeem', { code: alice.reward.code.toLowerCase(), phone_last4: '3344', table_code: 'T08' });
    assert.equal(r.http, 200, JSON.stringify(r));
    assert.equal(r.redeemed.status, 'redeemed');
    const twice = await staff('rg/staff/redeem', { code: alice.reward.code, phone_last4: '3344', table_code: 'T08' });
    assert.equal(twice.error, 'already_redeemed');
    log(`redeemed (+${r.points_awarded} pts); wrong digits refused; second use refused`);
  });

  test('Day 26 · Bob orders, staff close T08: referral cycle completes, both get 15% off once', async () => {
    const order = await post('rg/order', { session_id: bob.session, table_code: 'T08', device_token: bob.device_token, idempotency_key: 'e2e-bob-0001', items: [{ menu_item_id: 6, quantity: 1 }] });
    assert.equal(order.http, 201, JSON.stringify(order));
    const closed = await staff('rg/staff/close-table', { table_code: 'T08' });
    assert.equal(closed.http, 200);
    const bobVisit = closed.visits.find((v) => v.customer_id === bob.customer.id);
    assert.equal(bobVisit.referral.result, 'rewarded', JSON.stringify(closed));
    assert.match(bobVisit.referral_code, /^BOB-/);
    const discounts = await q(admin, `select c.full_name, r.value, r.status from rg.rewards r join rg.customers c on c.id=r.customer_id where r.type='referral_discount' order by 1`);
    assert.deepEqual(discounts.map((d) => [d.full_name, Number(d.value), d.status]), [['Alice Martin', 15, 'active'], ['Bob Durand', 15, 'active']]);
    const again = await staff('rg/staff/close-table', { table_code: 'T08' });
    assert.equal(again.visits.length, 0);
    assert.equal((await q(admin, `select count(*)::int n from rg.referrals where status='rewarded'`))[0].n, 1);
    log(`referral rewarded: Alice +50 pts & 15% off, Bob +25 pts & 15% off; Bob's own code ${bobVisit.referral_code}`);
  });

  test('Day 26 · "my rewards" for Alice and Bob', async () => {
    const a = await post('rg/me', { device_token: alice.device_token });
    const b = await post('rg/me', { device_token: bob.device_token });
    assert.equal(a.http, 200);
    assert.ok(a.rewards.some((r) => r.type === 'referral_discount'));
    assert.ok(b.rewards.some((r) => r.type === 'referral_discount'));
    log(`Alice: ${a.points} pts (${a.tier}); Bob: ${b.points} pts (${b.tier})`);
  });

  test('Birthday · 7 days before Bob\'s birthday he gets one message + one configurable reward', async () => {
    const [{ d }] = await q(admin, `select (make_date(extract(year from rg.local_today())::int + case when make_date(extract(year from rg.local_today())::int, 10, 26) < rg.local_today() then 1 else 0 end, 10, 26) - rg.local_today()) d`);
    await setClockDays(admin, 26 + Number(d));  // Bob born 2 Nov => 26 Oct is 7 days before
    runWorkflow(WF_DAILY);
    runWorkflow(WF_DAILY);
    const rows = await q(admin, `select r.title from rg.rewards r join rg.customers c on c.id=r.customer_id where r.type='birthday' and c.full_name='Bob Durand'`);
    assert.deepEqual(rows.map((r) => r.title), ['Free birthday dessert']);
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications n join rg.customers c on c.id=n.customer_id where n.type='birthday' and c.full_name='Bob Durand'`))[0].n, 1);
    log('1 birthday reward + 1 message after two job runs');
  });

  test('Owner dashboard: manager only, full funnel', async () => {
    assert.equal((await staff('rg/staff/dashboard', {})).http, 401);
    const d = await staff('rg/staff/dashboard', { from: '2020-01-01', to: '2099-12-31' }, MANAGER);
    assert.equal(d.http, 200, JSON.stringify(d));
    assert.ok(d.acquisition.new_registrations >= 2);
    log('dashboard sections:', Object.keys(d).filter((k) => !['ok', 'http_status', 'http'].includes(k)).join(', '));
  });

  test('Unsubscribe link withdraws marketing consent', async () => {
    const [c] = await q(admin, `select unsubscribe_token from rg.customers where id=$1`, [bob.customer.id]);
    assert.equal((await post('rg/unsubscribe', { token: c.unsubscribe_token })).http, 200);
    assert.equal((await q(admin, `select rg.has_marketing_consent($1) x`, [bob.customer.id]))[0].x, false);
    log('Bob unsubscribed; queued marketing cancelled');
  });
});
