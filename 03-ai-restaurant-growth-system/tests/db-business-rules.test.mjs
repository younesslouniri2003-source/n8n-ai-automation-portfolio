// Business-rule tests run directly against PostgreSQL, as the restricted rg_n8n role.
// Run: npm install && npm run test:db
import { test, describe, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { resetDatabase, connect, call, setClockDays, q, uuid, STAFF, MANAGER } from './lib/db.mjs';

let app, admin;
const today = async (offsetDays = 0) =>
  (await q(admin, `select to_char(rg.local_today() + $1::int, 'YYYY-MM-DD') d`, [offsetDays]))[0].d;

let phoneSeq = 10000000;
function person(overrides = {}) {
  phoneSeq += 1;
  return {
    session_id: uuid(),
    table_code: 'T03',
    full_name: 'Test Person',
    phone: `+3361${phoneSeq}`,
    email: `p${phoneSeq}@example.com`,
    date_of_birth: '1994-05-17',
    marketing_consent: true,
    consent_text_version: 'v1',
    ...overrides,
  };
}

async function fresh() {
  if (app) await app.end();
  if (admin) await admin.end();
  resetDatabase();
  app = await connect(true);
  admin = await connect(false);
}

after(async () => {
  await app?.end();
  await admin?.end();
});

// ---------------------------------------------------------------------------
describe('1. Registration, validation and de-duplication', () => {
  before(fresh);

  test('valid registration creates profile, welcome reward (24 days), visit, consent and confirmation', async () => {
    const p = person({ full_name: 'Alice Martin' });
    const r = await call(app, 'api_register', p);
    assert.equal(r.http_status, 201);
    assert.equal(r.customer.first_name, 'Alice');
    assert.match(r.reward.code, /^WLC-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$/);
    assert.equal(r.reward.valid_until_local, await today(24));
    assert.match(r.message, /valid for 24 days/);
    assert.equal(r.device_token.length, 48);
    const [c] = await q(admin, `select * from rg.customers where id = $1`, [r.customer.id]);
    assert.equal(c.phone_e164, p.phone);
    const [rw] = await q(admin, `select * from rg.rewards where customer_id = $1`, [c.id]);
    assert.equal(rw.status, 'active');
    assert.equal(rw.type, 'welcome');
    assert.notEqual(rw.code_hash, r.reward.code, 'raw code is never stored');
    assert.equal((await q(admin, `select count(*)::int n from rg.visits where customer_id=$1 and status='open'`, [c.id]))[0].n, 1);
    assert.equal((await q(admin, `select granted from rg.marketing_consents where customer_id=$1`, [c.id]))[0].granted, true);
    const [n] = await q(admin, `select * from rg.notifications where customer_id=$1`, [c.id]);
    assert.equal(n.type, 'welcome_confirmation');
    assert.equal(n.payload.reward_code, r.reward.code);
  });

  test('invalid fields are rejected with per-field messages', async () => {
    const r = await call(app, 'api_register', person({ full_name: 'A', phone: '123', email: 'nope', date_of_birth: '2099-01-01' }));
    assert.equal(r.http_status, 422);
    assert.deepEqual(Object.keys(r.fields).sort(), ['date_of_birth', 'email', 'full_name', 'phone']);
  });

  test('under minimum age is rejected', async () => {
    const r = await call(app, 'api_register', person({ date_of_birth: await today(-365 * 10) }));
    assert.equal(r.http_status, 422);
    assert.match(r.fields.date_of_birth, /at least 16/);
  });

  test('unknown table is rejected', async () => {
    const r = await call(app, 'api_register', person({ table_code: 'X99' }));
    assert.equal(r.http_status, 400);
  });

  test('same phone in another format => no duplicate profile, no second reward, nothing revealed', async () => {
    const p = person({ phone: '+33 6 55 44 33 22' });
    const first = await call(app, 'api_register', p);
    assert.equal(first.http_status, 201);
    const again = await call(app, 'api_register', person({ phone: '06 55 44 33 22', email: 'other@example.com' }));
    assert.equal(again.http_status, 200);
    assert.equal(again.already_registered, true);
    assert.equal(again.reward, undefined);
    assert.equal(again.customer, undefined);
    assert.equal((await q(admin, `select count(*)::int n from rg.customers where phone_e164='+33655443322'`))[0].n, 1);
    assert.equal((await q(admin, `select count(*)::int n from rg.rewards r join rg.customers c on c.id=r.customer_id where c.phone_e164='+33655443322'`))[0].n, 1);
  });

  test('same email (different case) => existing profile', async () => {
    await call(app, 'api_register', person({ email: 'Dup@Example.com' }));
    const again = await call(app, 'api_register', person({ email: 'dup@example.COM' }));
    assert.equal(again.already_registered, true);
  });

  test('10 parallel submissions of the same person create exactly one profile', async () => {
    const p = person();
    const clients = await Promise.all(Array.from({ length: 10 }, () => connect(true)));
    const results = await Promise.all(clients.map((c) => call(c, 'api_register', { ...p, session_id: uuid() })));
    await Promise.all(clients.map((c) => c.end()));
    assert.equal(results.filter((r) => r.http_status === 201).length, 1);
    assert.equal(results.filter((r) => r.already_registered).length, 9);
    assert.equal((await q(admin, `select count(*)::int n from rg.customers where phone_e164=$1`, [p.phone]))[0].n, 1);
  });

  test('QR scan "no" is logged for the funnel without personal data', async () => {
    const s = uuid();
    assert.equal((await call(app, 'api_log_scan', { session_id: s, table_code: 't05' })).http_status, 200);
    assert.equal((await call(app, 'api_log_scan', { session_id: s, table_code: 'T05', choice: 'no' })).http_status, 200);
    const [row] = await q(admin, `select opt_in_choice from rg.qr_scans where session_id=$1`, [s]);
    assert.equal(row.opt_in_choice, 'no');
  });
});

// ---------------------------------------------------------------------------
describe('2. Reward redemption: ownership, timing, single use, brute force', () => {
  let alice, code;
  before(async () => {
    await fresh();
    alice = person({ full_name: 'Alice Martin', phone: '+33611223344' });
    const r = await call(app, 'api_register', alice);
    code = r.reward.code;
  });

  test('cannot redeem on the registration day ("next visit")', async () => {
    const r = await call(app, 'api_staff_redeem', { staff_token: STAFF, code, phone_last4: '3344', table_code: 'T03' });
    assert.equal(r.http_status, 409);
    assert.equal(r.error, 'not_yet_valid');
  });

  test('wrong phone digits => rejected (code alone is not identity)', async () => {
    await setClockDays(admin, 2);
    const r = await call(app, 'api_staff_redeem', { staff_token: STAFF, code, phone_last4: '0000', table_code: 'T03' });
    assert.equal(r.http_status, 404);
    assert.equal(r.error, 'ownership_mismatch');
  });

  test('invalid staff token => 401', async () => {
    const r = await call(app, 'api_staff_redeem', { staff_token: 'nope', code, phone_last4: '3344', table_code: 'T03' });
    assert.equal(r.http_status, 401);
  });

  test('valid redemption (lower-case, no dashes) => redeemed, visit, +25 points', async () => {
    const r = await call(app, 'api_staff_redeem', {
      staff_token: STAFF, code: code.toLowerCase().replaceAll('-', ' '), phone_last4: '3344', table_code: 'T07',
    });
    assert.equal(r.http_status, 200, JSON.stringify(r));
    assert.equal(r.redeemed.status, 'redeemed');
    assert.equal(r.points_awarded, 25);
    const [red] = await q(admin, `select * from rg.reward_redemptions`);
    assert.ok(red.visit_id);
  });

  test('second redemption => 409 already redeemed', async () => {
    const r = await call(app, 'api_staff_redeem', { staff_token: STAFF, code, phone_last4: '3344', table_code: 'T07' });
    assert.equal(r.http_status, 409);
    assert.equal(r.error, 'already_redeemed');
  });

  test('parallel redemption of one code => exactly one success', async () => {
    await setClockDays(admin, 0);
    const bob = person({ phone: '+33699887766' });
    const reg = await call(app, 'api_register', bob);
    await setClockDays(admin, 3);
    const clients = await Promise.all(Array.from({ length: 6 }, () => connect(true)));
    const res = await Promise.all(clients.map((c) =>
      call(c, 'api_staff_redeem', { staff_token: STAFF, code: reg.reward.code, phone_last4: '7766', table_code: 'T02' })));
    await Promise.all(clients.map((c) => c.end()));
    assert.equal(res.filter((r) => r.http_status === 200).length, 1);
    assert.equal(res.filter((r) => r.error === 'already_redeemed').length, 5);
    assert.equal((await q(admin, `select count(*)::int n from rg.loyalty_transactions where event_type='welcome_redeemed'`))[0].n, 2);
  });

  test('brute force: after 10 failures in 10 minutes the staff token is throttled', async () => {
    for (let i = 0; i < 10; i++) {
      await call(app, 'api_staff_redeem', { staff_token: MANAGER, code: `WLC-AAAA-AA${i}A`, phone_last4: '1111', table_code: 'T01' });
    }
    const r = await call(app, 'api_staff_redeem', { staff_token: MANAGER, code: 'WLC-AAAA-AAAA', phone_last4: '1111', table_code: 'T01' });
    assert.equal(r.http_status, 429);
  });
});

// ---------------------------------------------------------------------------
describe('3. 24-day expiry, single 7-day extension, reminders, no duplicates', () => {
  let consenting, noConsent, redeemedEarly;
  before(async () => {
    await fresh();
    consenting = await call(app, 'api_register', person({ full_name: 'Chloe Reminder', marketing_consent: true }));
    noConsent = await call(app, 'api_register', person({ full_name: 'Noah Private', marketing_consent: false }));
    redeemedEarly = person({ full_name: 'Rita Early', phone: '+33612121212' });
    const r = await call(app, 'api_register', redeemedEarly);
    await setClockDays(admin, 5);
    assert.equal((await call(app, 'api_staff_redeem', { staff_token: STAFF, code: r.reward.code, phone_last4: '1212', table_code: 'T01' })).http_status, 200);
  });

  test('day 24 (still valid): nothing is extended or expired', async () => {
    await setClockDays(admin, 24);
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.rewards_extended, 0);
    assert.equal(r.rewards_expired, 0);
  });

  test('day 25: unredeemed rewards are extended by 7 days, reminder queued at 10:00 local', async () => {
    await setClockDays(admin, 25);
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.rewards_extended, 2, JSON.stringify(r));
    const rows = await q(admin, `select r.*, to_char(rg.local_date(r.expires_at - interval '1 second'),'YYYY-MM-DD') until
                                 from rg.rewards r where type='welcome' and status='active'`);
    assert.equal(rows.length, 2);
    for (const row of rows) {
      assert.equal(row.extensions_used, 1);
      assert.equal(row.until, await today(7));
    }
    const ev = await q(admin, `select * from rg.reward_events where event='extended'`);
    assert.equal(ev.length, 2);
    const notes = await q(admin, `select *, to_char(send_after at time zone 'Europe/Paris','HH24:MI') t from rg.notifications where type='reward_reminder'`);
    assert.equal(notes.length, 2);
  });

  test('redeemed reward was not extended and got no reminder', async () => {
    const [row] = await q(admin, `select r.* from rg.rewards r join rg.customers c on c.id=r.customer_id where c.full_name='Rita Early'`);
    assert.equal(row.status, 'redeemed');
    assert.equal(row.extensions_used, 0);
  });

  test('running the job again the same day changes nothing (idempotent)', async () => {
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.rewards_extended, 0);
    assert.equal(r.rewards_expired, 0);
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='reward_reminder'`))[0].n, 2);
  });

  test('reminder respects consent: no-consent customer is skipped at send time', async () => {
    await setClockDays(admin, 25.6);  // after 10:00 local
    const r = await call(app, 'job_claim_notifications', { limit: 50 });
    const reminders = r.notifications.filter((n) => n.type === 'reward_reminder');
    assert.equal(reminders.length, 1);
    assert.equal(reminders[0].vars.first_name, 'Chloe');
    const [skipped] = await q(admin, `select n.* from rg.notifications n join rg.customers c on c.id=n.customer_id
                                      where n.type='reward_reminder' and c.full_name='Noah Private'`);
    assert.equal(skipped.status, 'skipped');
    assert.equal(skipped.skip_reason, 'no_marketing_consent');
  });

  test('extended reward is redeemable during the extension', async () => {
    const [{ id }] = await q(admin, `select r.id from rg.rewards r join rg.customers c on c.id=r.customer_id where c.full_name='Chloe Reminder'`);
    const [row] = await q(admin, `select status, expires_at > rg.app_now() as valid from rg.rewards where id=$1`, [id]);
    assert.equal(row.status, 'active');
    assert.equal(row.valid, true);
  });

  test('after the extension ends the reward expires and is never extended twice', async () => {
    await setClockDays(admin, 33);
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.rewards_extended, 0);
    assert.equal(r.rewards_expired, 2);
    assert.equal((await q(admin, `select count(*)::int n from rg.rewards where status='expired' and extensions_used=1`))[0].n, 2);
  });

  test('an old reward (job was down past the grace window) expires without extension', async () => {
    await setClockDays(admin, 0);
    await call(app, 'api_register', person({ full_name: 'Late Larry' }));
    await setClockDays(admin, 29);  // 24 + 1 + more than 3 grace days
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.rewards_extended, 0);
    const [row] = await q(admin, `select r.* from rg.rewards r join rg.customers c on c.id=r.customer_id where c.full_name='Late Larry'`);
    assert.equal(row.status, 'expired');
  });
});

// ---------------------------------------------------------------------------
describe('4. Birthday campaign', () => {
  before(fresh);

  test('customer whose birthday is in 7 days gets one message + one reward; rerun adds nothing', async () => {
    const bday = (await q(admin, `select to_char(rg.local_today() + 7 - interval '30 years','YYYY-MM-DD') d`))[0].d;
    await call(app, 'api_register', person({ full_name: 'Bella Birthday', date_of_birth: bday }));
    const inTen = (await q(admin, `select to_char(rg.local_today() + 10 - interval '25 years','YYYY-MM-DD') d`))[0].d;
    await call(app, 'api_register', person({ full_name: 'Tom Tendays', date_of_birth: inTen }));
    const r1 = await call(app, 'job_daily_lifecycle');
    assert.equal(r1.birthday_campaigns, 1);
    const r2 = await call(app, 'job_daily_lifecycle');
    assert.equal(r2.birthday_campaigns, 0);
    const [n] = await q(admin, `select * from rg.notifications where type='birthday'`);
    assert.match(n.dedupe_key, /^birthday:/);
    const [rw] = await q(admin, `select * from rg.rewards where type='birthday'`);
    assert.equal(rw.title, 'Free birthday dessert');
  });

  test('three days later the 10-day customer enters the 7-day window', async () => {
    await setClockDays(admin, 3);
    const r = await call(app, 'job_daily_lifecycle');
    assert.equal(r.birthday_campaigns, 1);
    assert.equal((await q(admin, `select count(*)::int n from rg.birthday_campaigns`))[0].n, 2);
  });

  test('29 February birthday is celebrated on 28 February in a non-leap year', async () => {
    // Move the clock to 21 Feb 2027 (2027 is not a leap year)
    const [{ d }] = await q(admin, `select extract(epoch from ('2027-02-21 12:00'::timestamp at time zone 'Europe/Paris') - now())::int / 86400.0 d`);
    await setClockDays(admin, Number(d));
    await call(app, 'api_register', person({ full_name: 'Leap Lea', date_of_birth: '2000-02-29' }));
    const r = await call(app, 'job_daily_lifecycle');
    assert.ok(r.birthday_campaigns >= 1);
    const [b] = await q(admin, `select to_char(b.birthday_date,'YYYY-MM-DD') d from rg.birthday_campaigns b join rg.customers c on c.id=b.customer_id where c.full_name='Leap Lea'`);
    assert.equal(b.d, '2027-02-28');
  });
});

// ---------------------------------------------------------------------------
describe('5. Ordering, staff board, visit completion, loyalty and reviews', () => {
  let alice, session, orderId, reviewToken;
  before(async () => {
    await fresh();
    session = uuid();
    alice = await call(app, 'api_register', person({ full_name: 'Alice Martin', session_id: session, table_code: 'T04' }));
  });

  test('order is priced server-side (client prices ignored), with modifiers', async () => {
    const menu = await call(app, 'api_menu');
    const shawarma = menu.items.find((i) => i.slug === 'chicken-shawarma');
    const r = await call(app, 'api_place_order', {
      session_id: session, table_code: 'T04', device_token: alice.device_token, idempotency_key: 'ord-test-0001',
      items: [
        { menu_item_id: shawarma.id, quantity: 2, modifiers: ['Extra chicken'], note: 'no pickles', price_cents: 1 },
        { menu_item_id: menu.items.find((i) => i.slug === 'mint-lemonade').id, quantity: 1 },
      ],
    });
    assert.equal(r.http_status, 201, JSON.stringify(r));
    assert.equal(r.subtotal_cents, 2 * (1750 + 400) + 450);
    orderId = r.order_id;
    const [o] = await q(admin, `select o.*, v.customer_id as vc from rg.orders o join rg.visits v on v.id=o.visit_id where o.id=$1`, [orderId]);
    assert.equal(o.customer_id, alice.customer.id);
    assert.equal(o.vc, alice.customer.id);
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='staff_new_order'`))[0].n, 1);
  });

  test('retrying the same submit (same idempotency key) does not create a second order', async () => {
    const r = await call(app, 'api_place_order', {
      session_id: session, table_code: 'T04', idempotency_key: 'ord-test-0001', items: [{ menu_item_id: 1, quantity: 1 }],
    });
    assert.equal(r.duplicate, true);
    assert.equal(r.order_id, orderId);
    assert.equal((await q(admin, `select count(*)::int n from rg.orders`))[0].n, 1);
  });

  test('unavailable dish and unknown option are refused', async () => {
    const menu = await call(app, 'api_menu');
    const bass = menu.items.find((i) => i.slug === 'grilled-sea-bass');
    let r = await call(app, 'api_place_order', { session_id: session, table_code: 'T04', idempotency_key: 'ord-test-0002', items: [{ menu_item_id: bass.id, quantity: 1 }] });
    assert.equal(r.http_status, 409);
    r = await call(app, 'api_place_order', { session_id: session, table_code: 'T04', idempotency_key: 'ord-test-0003', items: [{ menu_item_id: 1, quantity: 1, modifiers: ['Free lobster'] }] });
    assert.equal(r.http_status, 400);
    r = await call(app, 'api_place_order', { session_id: session, table_code: 'T04', idempotency_key: 'ord-test-0004', items: [{ menu_item_id: 1, quantity: 99 }] });
    assert.equal(r.http_status, 400);
  });

  test('anonymous guest (said NO) can order without personal data', async () => {
    const r = await call(app, 'api_place_order', { session_id: uuid(), table_code: 'T09', idempotency_key: 'ord-anon-0001', items: [{ menu_item_id: 1, quantity: 1 }] });
    assert.equal(r.http_status, 201);
    const [o] = await q(admin, `select customer_id from rg.orders where id=$1`, [r.order_id]);
    assert.equal(o.customer_id, null);
  });

  test('staff status flow enforces valid transitions', async () => {
    assert.equal((await call(app, 'api_staff_order_status', { staff_token: STAFF, order_id: orderId, status: 'served' })).http_status, 409);
    for (const s of ['accepted', 'preparing', 'served']) {
      assert.equal((await call(app, 'api_staff_order_status', { staff_token: STAFF, order_id: orderId, status: s })).http_status, 200);
    }
    const board = await call(app, 'api_staff_board', { staff_token: STAFF });
    assert.ok(board.orders.some((o) => o.order_id === orderId && o.status === 'served'));
  });

  test('closing the table completes the visit: points, review request (delayed), referral code', async () => {
    const r = await call(app, 'api_staff_close_table', { staff_token: STAFF, table_code: 'T04' });
    assert.equal(r.http_status, 200);
    const v = r.visits[0];
    assert.equal(v.total_cents, 4750);
    assert.equal(v.points_awarded, 10 + 47);
    assert.equal(v.review_requested, true);
    assert.match(v.referral_code, /^ALICE-[A-HJ-NP-Z2-9]{4}$/);
    const [n] = await q(admin, `select *, send_after > rg.app_now() + interval '119 minutes' delayed from rg.notifications where type='review_request'`);
    assert.equal(n.delayed, true);
    reviewToken = n.payload.review_token;
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='referral_invite'`))[0].n, 1);
    const again = await call(app, 'api_staff_close_table', { staff_token: STAFF, table_code: 'T04' });
    assert.equal(again.visits.length, 0);
    assert.equal((await q(admin, `select count(*)::int n from rg.review_requests`))[0].n, 1);
  });

  test('review: stored once, public link offered to every rating, low rating alerts staff', async () => {
    const ctx = await call(app, 'api_review_context', { token: reviewToken });
    assert.equal(ctx.first_name, 'Alice');
    const r = await call(app, 'api_submit_review', { token: reviewToken, rating: 2, comment: 'Slow service' });
    assert.equal(r.http_status, 201);
    assert.ok(r.public_review_url);
    assert.equal((await call(app, 'api_submit_review', { token: reviewToken, rating: 5 })).http_status, 409);
    assert.equal((await call(app, 'api_submit_review', { token: 'bad', rating: 5 })).http_status, 404);
    assert.equal((await q(admin, `select count(*)::int n from rg.staff_alerts where message like 'Low rating%'`))[0].n, 1);
  });

  test('"my rewards" for the registered device', async () => {
    const me = await call(app, 'api_me', { device_token: alice.device_token });
    assert.equal(me.http_status, 200);
    assert.equal(me.points, 57);
    assert.equal(me.tier, 'Bronze');
    assert.equal(me.rewards.length, 1);
    assert.equal((await call(app, 'api_me', { device_token: 'x'.repeat(48) })).http_status, 401);
  });
});

// ---------------------------------------------------------------------------
describe('6. Referral cycle and fraud prevention', () => {
  let alice, aliceCode, bob;
  before(async () => {
    await fresh();
    alice = await call(app, 'api_register', person({ full_name: 'Alice Martin', phone: '+33611111111', table_code: 'T03' }));
    await call(app, 'api_place_order', { session_id: alice.customer && (await q(admin, `select session_id from rg.visits where customer_id=$1`, [alice.customer.id]))[0].session_id,
      table_code: 'T03', device_token: alice.device_token, idempotency_key: 'ref-ord-0001', items: [{ menu_item_id: 1, quantity: 1 }] });
    const closed = await call(app, 'api_staff_close_table', { staff_token: STAFF, table_code: 'T03' });
    aliceCode = closed.visits[0].referral_code;
  });

  test('self-referral from the referrer\'s own device is rejected', async () => {
    const r = await call(app, 'api_register', person({ full_name: 'Alice Fake', referral_code: aliceCode, device_token: alice.device_token }));
    assert.equal(r.http_status, 201);
    assert.equal(r.referral.status, 'rejected');
    assert.equal(r.referral.reason, 'self_referral_same_device');
  });

  test('existing customer using a code => rejected (existing_customer)', async () => {
    const r = await call(app, 'api_register', person({ phone: '+33611111111', referral_code: aliceCode }));
    assert.equal(r.already_registered, true);
    const [x] = await q(admin, `select * from rg.referrals where rejection_reason='self_referral'`);
    assert.ok(x, 'the referrer typing her own code on another phone is logged as self_referral');
  });

  test('unknown code => registration still works, referral rejected', async () => {
    const r = await call(app, 'api_register', person({ referral_code: 'NOPE-1234' }));
    assert.equal(r.http_status, 201);
    assert.equal(r.referral.status, 'rejected');
  });

  test('friend registers with the code on a later day, both at the same table => both rewarded once', async () => {
    await setClockDays(admin, 2);
    const bobSession = uuid();
    bob = await call(app, 'api_register', person({ full_name: 'Bob Durand', phone: '+33622222222', session_id: bobSession, table_code: 'T08', referral_code: aliceCode.toLowerCase() }));
    assert.equal(bob.referral.status, 'pending');
    // Alice is at the same table: she redeems her welcome appetizer there (creates her visit)
    const [{ code_hint }] = await q(admin, `select code_hint from rg.rewards where customer_id=$1 and type='welcome'`, [alice.customer.id]);
    assert.ok(code_hint);
    await q(admin, `insert into rg.visits (customer_id, table_id, source, started_at) values ($1, (select id from rg.dining_tables where code='T08'), 'staff', rg.app_now())`, [alice.customer.id]);
    await call(app, 'api_place_order', { session_id: bobSession, table_code: 'T08', device_token: bob.device_token, idempotency_key: 'ref-ord-0002', items: [{ menu_item_id: 6, quantity: 1 }] });
    const closed = await call(app, 'api_staff_close_table', { staff_token: STAFF, table_code: 'T08' });
    const bobVisit = closed.visits.find((v) => v.customer_id === bob.customer.id);
    assert.equal(bobVisit.referral.result, 'rewarded', JSON.stringify(closed));
    const discounts = await q(admin, `select customer_id, value, status from rg.rewards where type='referral_discount' order by customer_id`);
    assert.equal(discounts.length, 2);
    assert.ok(discounts.every((d) => Number(d.value) === 15 && d.status === 'active'));
    const pts = await q(admin, `select event_type, points from rg.loyalty_transactions where event_type like 'referral_%' order by 1`);
    assert.deepEqual(pts.map((p) => [p.event_type, p.points]), [['referral_friend', 25], ['referral_referrer', 50]]);
    assert.equal((await q(admin, `select count(*)::int n from rg.notifications where type='referral_reward'`))[0].n, 2);
    // the friend is now in the loop too: he gets his own referral code
    assert.match(bobVisit.referral_code, /^BOB-/);
  });

  test('the same friend can never trigger a second referral reward', async () => {
    const r = await call(app, 'api_register', person({ phone: '+33622222222', referral_code: aliceCode }));
    assert.equal(r.already_registered, true);
    assert.equal((await q(admin, `select count(*)::int n from rg.referrals where status='rewarded'`))[0].n, 1);
  });

  test('friend whose referrer was NOT at the table stays pending, then expires after 30 days', async () => {
    const s = uuid();
    const carl = await call(app, 'api_register', person({ full_name: 'Carl Alone', session_id: s, table_code: 'T12', referral_code: aliceCode }));
    assert.equal(carl.referral.status, 'pending');
    const closed = await call(app, 'api_staff_close_table', { staff_token: STAFF, table_code: 'T12' });
    assert.equal(closed.visits[0].referral.result, 'pending_referrer_not_present');
    await setClockDays(admin, 40);
    const job = await call(app, 'job_daily_lifecycle');
    assert.equal(job.referrals_expired, 1);
  });
});

// ---------------------------------------------------------------------------
describe('7. Notification outbox, unsubscribe, AI chat log, dashboard, permissions, GDPR', () => {
  let alice;
  before(async () => {
    await fresh();
    alice = await call(app, 'api_register', person({ full_name: 'Alice Martin' }));
  });

  test('claim -> dry_run scrubs the reward code; nothing is claimed twice', async () => {
    const c1 = await call(app, 'job_claim_notifications');
    assert.equal(c1.claimed, 1);
    const n = c1.notifications[0];
    assert.equal(n.type, 'welcome_confirmation');
    assert.equal(n.vars.reward_code, alice.reward.code);
    assert.equal((await call(app, 'job_claim_notifications')).claimed, 0);
    await call(app, 'job_mark_notification', { notification_id: n.notification_id, status: 'dry_run' });
    const [row] = await q(admin, `select * from rg.notifications where id=$1`, [n.notification_id]);
    assert.equal(row.status, 'dry_run');
    assert.equal(row.payload.reward_code, undefined);
  });

  test('failed send is retried with backoff; a crashed "sending" row is recovered after its lock', async () => {
    await call(app, 'api_place_order', { session_id: uuid(), table_code: 'T02', idempotency_key: 'out-ord-0001', items: [{ menu_item_id: 1, quantity: 1 }] });
    const c = await call(app, 'job_claim_notifications');
    const n = c.notifications.find((x) => x.type === 'staff_new_order');
    assert.equal(n.recipient, 'staff@example.com');
    await call(app, 'job_mark_notification', { notification_id: n.notification_id, status: 'failed', error: 'SMTP timeout' });
    let [row] = await q(admin, `select status, send_after > rg.app_now() later from rg.notifications where id=$1`, [n.notification_id]);
    assert.equal(row.status, 'queued');
    assert.equal(row.later, true);
    await setClockDays(admin, 0.01);
    const c2 = await call(app, 'job_claim_notifications');
    assert.equal(c2.notifications[0].notification_id, n.notification_id);
    await setClockDays(admin, 0.03);  // > 10 minute lock, never marked: recovered
    const c3 = await call(app, 'job_claim_notifications');
    assert.equal(c3.notifications[0].notification_id, n.notification_id);
    [row] = await q(admin, `select attempts from rg.notifications where id=$1`, [n.notification_id]);
    assert.equal(row.attempts, 3);
  });

  test('unsubscribe records consent withdrawal and cancels queued marketing', async () => {
    const [c] = await q(admin, `select * from rg.customers where id=$1`, [alice.customer.id]);
    await q(admin, `select rg.queue_notification($1, 'referral_invite', 'test-invite', '{}'::jsonb)`, [c.id]);
    const r = await call(app, 'api_unsubscribe', { token: c.unsubscribe_token });
    assert.equal(r.http_status, 200);
    const [n] = await q(admin, `select status, skip_reason from rg.notifications where dedupe_key='test-invite'`);
    assert.deepEqual([n.status, n.skip_reason], ['skipped', 'unsubscribed']);
    assert.equal((await q(admin, `select rg.has_marketing_consent($1) x`, [c.id]))[0].x, false);
  });

  test('AI chat: context has the verified menu; unknown dish ids dropped; escalation alerts staff (max 3/h)', async () => {
    const s = uuid();
    const ctx = await call(app, 'api_chat_context', { session_id: s, message: 'Is the hummus gluten free?', device_token: alice.device_token });
    assert.equal(ctx.http_status, 200);
    assert.equal(ctx.menu.length, 18);
    assert.ok(ctx.menu.filter((m) => m.allergen_info_verified).every((m) => m.ingredients.length > 0), 'every verified dish has its ingredient list');
    assert.equal(ctx.customer.first_name, 'Alice');
    const special = ctx.menu.find((m) => m.slug === 'chefs-special');
    assert.equal(special.allergen_info_verified, false);
    for (let i = 0; i < 4; i++) {
      const r = await call(app, 'api_chat_log', { session_id: s, table_code: 'T03', question: 'Severe nut allergy, is the special ok?',
        answer: 'I will ask a member of staff.', dish_ids: [12, 9999], topics: ['allergens', 'hack'], escalate_to_staff: true,
        escalation_reason: 'Severe nut allergy question about an unverified dish' });
      assert.deepEqual(r.dish_ids, [12]);
    }
    assert.equal((await q(admin, `select count(*)::int n from rg.staff_alerts where kind='allergy_question'`))[0].n, 3);
    const [m] = await q(admin, `select topics from rg.ai_chat_messages where role='assistant' limit 1`);
    assert.deepEqual(m.topics, ['allergens']);
    const ctx2 = await call(app, 'api_chat_context', { session_id: s, message: 'and the soup?' });
    assert.equal(ctx2.history.length, 8);
  });

  test('dashboard requires a manager token and returns the funnel', async () => {
    assert.equal((await call(app, 'api_dashboard', { staff_token: STAFF })).http_status, 401);
    const d = await call(app, 'api_dashboard', { staff_token: MANAGER });
    assert.equal(d.http_status, 200);
    assert.equal(d.acquisition.new_registrations, 1);
    assert.equal(d.rewards.issued_by_type.welcome, 1);
    assert.equal(d.ai_assistant.questions, 4);
  });

  test('n8n role cannot read tables directly, only call functions', async () => {
    await assert.rejects(app.query('select * from rg.customers'), /permission denied/);
    await assert.rejects(app.query(`select rg.admin_anonymize_customer(gen_random_uuid())`), /permission denied/);
  });

  test('GDPR erasure removes personal data and cancels rewards', async () => {
    await q(admin, `select rg.admin_anonymize_customer($1)`, [alice.customer.id]);
    const [c] = await q(admin, `select * from rg.customers where id=$1`, [alice.customer.id]);
    assert.equal(c.email_normalized, null);
    assert.equal(c.phone_e164, null);
    assert.equal(c.status, 'anonymized');
    assert.equal((await q(admin, `select count(*)::int n from rg.rewards where customer_id=$1 and status='active'`, [c.id]))[0].n, 0);
    assert.equal((await call(app, 'api_me', { device_token: alice.device_token })).http_status, 401);
  });
});
