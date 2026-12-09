-- =====================================================================
-- AI Restaurant Growth System: business logic
--
-- Every rule that must never be broken (one welcome reward per person, one
-- redemption per reward, one review request per visit, one birthday message
-- per birthday, one referral reward per friend...) is enforced here, inside a
-- transaction, backed by a UNIQUE constraint. n8n orchestrates (webhooks,
-- schedules, AI, email) and calls these functions; it never writes tables
-- directly. Running any job twice is therefore harmless.
--
-- Convention: api_* functions take one jsonb argument and return jsonb with
-- {"ok": bool, "http_status": <code>, ...}. n8n passes "http_status" straight to
-- "Respond to Webhook".
-- =====================================================================
set search_path = rg, public, extensions;

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function cfg(p_key text) returns jsonb
language sql stable as $$ select value from rg.settings where key = p_key $$;

-- The clock. A test offset is honoured only outside production, so the
-- end-to-end test can jump 25 days ahead without touching real data paths.
create or replace function app_now() returns timestamptz
language sql stable as $$
  select now() + case
    when coalesce(rg.cfg('environment') #>> '{}', 'production') <> 'production'
    then make_interval(secs => coalesce((rg.cfg('test_clock_offset_seconds') #>> '{}')::int, 0))
    else interval '0' end
$$;

create or replace function tz() returns text
language sql stable as $$ select coalesce(rg.cfg('timezone') #>> '{}', 'UTC') $$;

create or replace function local_date(p_ts timestamptz) returns date
language sql stable as $$ select (p_ts at time zone rg.tz())::date $$;

create or replace function local_today() returns date
language sql stable as $$ select rg.local_date(rg.app_now()) $$;

-- Start of a local calendar day, as a UTC instant (DST-safe).
create or replace function local_day_start(p_day date) returns timestamptz
language sql stable as $$ select (p_day::timestamp at time zone rg.tz()) $$;

-- Local wall-clock time on a given local day, e.g. 10:00 for "send reminders at 10".
create or replace function local_at(p_day date, p_time time) returns timestamptz
language sql stable as $$ select ((p_day + p_time)::timestamp at time zone rg.tz()) $$;

create or replace function sha256_hex(p text) returns text
language sql immutable as $$ select encode(digest(p, 'sha256'), 'hex') $$;

-- Unbiased random code from an alphabet without look-alike characters (no 0/O, 1/I/L).
create or replace function random_code(p_len int) returns text
language plpgsql volatile as $$
declare
  v_alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';  -- 31 symbols
  v_out text := '';
  v_b int;
begin
  while length(v_out) < p_len loop
    v_b := get_byte(gen_random_bytes(1), 0);
    if v_b < 248 then                                   -- 248 = 31*8, rejection sampling
      v_out := v_out || substr(v_alphabet, (v_b % 31) + 1, 1);
    end if;
  end loop;
  return v_out;
end $$;

create or replace function canonical_code(p text) returns text
language sql immutable as $$ select upper(regexp_replace(coalesce(p,''), '[^A-Za-z0-9]', '', 'g')) $$;

create or replace function normalize_email(p text) returns text
language sql immutable as $$
  select case when lower(btrim(p)) ~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$' and length(btrim(p)) <= 254
              then lower(btrim(p)) end
$$;

-- "+33 6 12 34 56 78", "0033612345678" and "06 12 34 56 78" (with default country 33) => "+33612345678"
create or replace function normalize_phone(p text) returns text
language plpgsql stable as $$
declare
  v text := regexp_replace(coalesce(p,''), '[\s\-\.\(\)]', '', 'g');
  v_cc text := coalesce(rg.cfg('restaurant') ->> 'default_country_code', '33');
begin
  if v like '00%' then v := '+' || substr(v, 3); end if;
  if v like '0%' then v := '+' || v_cc || substr(v, 2); end if;
  if v !~ '^\+' then v := '+' || v; end if;
  if v ~ '^\+[1-9][0-9]{7,14}$' then return v; end if;
  return null;
end $$;

create or replace function resp(p_status int, p_body jsonb default '{}') returns jsonb
language sql immutable as $$
  select coalesce(p_body, '{}') || jsonb_build_object('ok', p_status < 300, 'http_status', p_status)
$$;

create or replace function err(p_status int, p_code text, p_message text, p_extra jsonb default '{}') returns jsonb
language sql immutable as $$
  select rg.resp(p_status, jsonb_build_object('error', p_code, 'message', p_message) || coalesce(p_extra,'{}'))
$$;

create or replace function first_name(p text) returns text
language sql immutable as $$ select split_part(btrim(p), ' ', 1) $$;

create or replace function customer_by_device(p_token text) returns uuid
language sql stable as $$
  select d.customer_id
  from rg.customer_devices d join rg.customers c on c.id = d.customer_id and c.status = 'active'
  where p_token is not null and length(p_token) >= 20 and d.token_hash = rg.sha256_hex(p_token)
$$;

create or replace function has_marketing_consent(p_customer uuid) returns boolean
language sql stable as $$
  select coalesce((select granted from rg.marketing_consents
                   where customer_id = p_customer and channel = 'email' and purpose = 'marketing'
                   order by recorded_at desc, id desc limit 1), false)
$$;

-- Staff authentication: per-person API tokens (only the hash is stored) and roles.
create or replace function staff_auth(p_token text, p_min_role text default 'staff') returns rg.staff_users
language plpgsql stable as $$
declare v rg.staff_users;
begin
  select * into v from rg.staff_users
  where token_hash = rg.sha256_hex(coalesce(p_token,'')) and active;
  if not found then return null; end if;
  if p_min_role = 'manager' and v.role <> 'manager' then return null; end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- Loyalty
-- ---------------------------------------------------------------------
create or replace view v_customer_loyalty as
select c.id as customer_id,
       coalesce(sum(t.points), 0)::int as points,
       (select name from rg.loyalty_tiers where min_points <= coalesce(sum(t.points),0)
        order by min_points desc limit 1) as tier,
       (select jsonb_build_object('name', name, 'min_points', min_points) from rg.loyalty_tiers
        where min_points > coalesce(sum(t.points),0) order by min_points limit 1) as next_tier
from rg.customers c left join rg.loyalty_transactions t on t.customer_id = c.id
group by c.id;

-- Awards points according to loyalty_rules. Idempotent per (customer, event, source).
create or replace function award_points(p_customer uuid, p_event text, p_source_type text,
                                        p_source_id text, p_amount_cents int default null)
returns int language plpgsql as $$
declare
  r rg.loyalty_rules;
  v_points int;
begin
  select * into r from rg.loyalty_rules where event_type = p_event and active;
  if not found or p_customer is null then return 0; end if;
  if r.per_amount_cents is not null then
    v_points := floor(coalesce(p_amount_cents,0)::numeric / r.per_amount_cents) * r.points;
  else
    v_points := r.points;
  end if;
  if v_points <= 0 then return 0; end if;
  insert into rg.loyalty_transactions (customer_id, event_type, points, source_type, source_id)
  values (p_customer, p_event, v_points, p_source_type, p_source_id)
  on conflict (customer_id, event_type, source_id) do nothing;
  return case when found then v_points else 0 end;
end $$;

-- ---------------------------------------------------------------------
-- Notifications outbox
-- ---------------------------------------------------------------------
create or replace function queue_notification(p_customer uuid, p_type text, p_dedupe text,
                                              p_payload jsonb default '{}', p_send_after timestamptz default null,
                                              p_channel text default 'email')
returns uuid language plpgsql as $$
declare
  v_id uuid;
  v_recipient text;
begin
  if p_channel = 'staff' then
    v_recipient := rg.cfg('restaurant') ->> 'staff_email';
  else
    select email_normalized into v_recipient from rg.customers where id = p_customer;
    if v_recipient is null then return null; end if;     -- nothing to send to
  end if;
  insert into rg.notifications (customer_id, type, channel, recipient, payload, dedupe_key, send_after)
  values (p_customer, p_type, p_channel, v_recipient, coalesce(p_payload,'{}'), p_dedupe,
          coalesce(p_send_after, rg.app_now()))
  on conflict (dedupe_key) do nothing
  returning id into v_id;
  return v_id;                                            -- NULL = already queued before (dedupe)
end $$;

-- Reminders and campaigns go out at a polite local hour, never at midnight.
create or replace function marketing_send_time() returns timestamptz
language sql stable as $$
  select greatest(rg.app_now(),
                  rg.local_at(rg.local_today(), coalesce(rg.cfg('notifications') ->> 'marketing_send_local_time','10:00')::time))
$$;

-- ---------------------------------------------------------------------
-- Rewards
-- ---------------------------------------------------------------------
-- Issues a reward and returns (id, raw code). The raw code is never stored.
create or replace function issue_reward(p_customer uuid, p_type text, p_title text, p_value_type text,
                                        p_value numeric, p_valid_from timestamptz, p_expires_at timestamptz,
                                        p_source_ref text, p_visit uuid default null, p_actor text default 'system',
                                        out reward_id uuid, out code text)
language plpgsql as $$
declare
  v_prefix text := case p_type when 'welcome' then 'WLC' when 'birthday' then 'BDY'
                               when 'referral_discount' then 'REF' else 'RWD' end;
begin
  code := v_prefix || '-' || rg.random_code(4) || '-' || rg.random_code(4);
  insert into rg.rewards (customer_id, type, title, value_type, value, code_hash, code_hint, status,
                          issued_at, valid_from, expires_at, original_expires_at, source_ref, issued_visit_id)
  values (p_customer, p_type, p_title, p_value_type, p_value, rg.sha256_hex(rg.canonical_code(code)), right(code, 4),
          'active', rg.app_now(), p_valid_from, p_expires_at, p_expires_at, p_source_ref, p_visit)
  on conflict do nothing
  returning id into reward_id;
  if reward_id is null then code := null; return; end if;  -- already issued for this source
  insert into rg.reward_events (reward_id, event, new_expires_at, actor, details)
  values (reward_id, 'issued', p_expires_at, p_actor, jsonb_build_object('type', p_type, 'source_ref', p_source_ref));
end $$;

create or replace function reward_json(r rg.rewards) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', r.id, 'type', r.type, 'title', r.title, 'value_type', r.value_type, 'value', r.value,
    'code_hint', r.code_hint, 'status', r.status,
    'valid_from', r.valid_from, 'expires_at', r.expires_at,
    'valid_until_local', to_char(rg.local_date(r.expires_at - interval '1 second'), 'YYYY-MM-DD'),
    'extensions_used', r.extensions_used)
$$;

-- ---------------------------------------------------------------------
-- Visits
-- ---------------------------------------------------------------------
create or replace function open_visit(p_table int, p_session uuid, p_customer uuid, p_source text default 'qr')
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  -- 1) the browser session already has an open visit
  if p_session is not null then
    select id into v_id from rg.visits where session_id = p_session and status = 'open' for update;
    if found then
      if p_customer is not null then
        -- attach the customer unless they already have another open visit
        update rg.visits set customer_id = p_customer
        where id = v_id and customer_id is null
          and not exists (select 1 from rg.visits where customer_id = p_customer and status = 'open');
      end if;
      return v_id;
    end if;
  end if;
  -- 2) the customer already has an open visit (e.g. second phone, or staff check-in)
  if p_customer is not null then
    select id into v_id from rg.visits where customer_id = p_customer and status = 'open' for update;
    if found then return v_id; end if;
  end if;
  -- 3) new visit
  insert into rg.visits (customer_id, table_id, session_id, source, started_at)
  values (p_customer, p_table, p_session, p_source, rg.app_now())
  returning id into v_id;
  return v_id;
end $$;

-- Assigns a shareable referral code once the customer is eligible. Returns the code or NULL.
create or replace function ensure_referral_code(p_customer uuid) returns text
language plpgsql as $$
declare
  v_cfg jsonb := rg.cfg('referral_program');
  v_code text;
  v_name text;
  v_visits int;
begin
  if not coalesce((v_cfg ->> 'enabled')::boolean, false) then return null; end if;
  select referral_code, full_name into v_code, v_name from rg.customers where id = p_customer and status = 'active' for update;
  if v_code is not null then return v_code; end if;
  select count(*) into v_visits from rg.visits where customer_id = p_customer and status = 'completed';
  if v_visits < coalesce((v_cfg ->> 'referrer_min_completed_visits')::int, 1) then return null; end if;
  v_name := left(regexp_replace(upper(translate(rg.first_name(v_name),
                 'ÀÁÂÄÃÅÇÈÉÊËÌÍÎÏÑÒÓÔÖÕÙÚÛÜÝàáâäãåçèéêëìíîïñòóôöõùúûüý',
                 'AAAAAACEEEEIIIINOOOOOUUUUYaaaaaaceeeeiiiinooooouuuuy')), '[^A-Z]', '', 'g'), 6);
  loop
    v_code := coalesce(nullif(v_name,''), 'FRIEND') || '-' || rg.random_code(4);
    begin
      update rg.customers set referral_code = v_code where id = p_customer;
      exit;
    exception when unique_violation then
      -- extremely unlikely collision: try another suffix
    end;
  end loop;
  perform rg.queue_notification(p_customer, 'referral_invite', 'referral_invite:' || p_customer,
            jsonb_build_object('referral_code', v_code,
                               'discount_percent', v_cfg ->> 'discount_percent'),
            rg.marketing_send_time());
  return v_code;
end $$;

-- Checks whether this completed visit qualifies a pending referral, and rewards both people.
create or replace function process_referral_for_visit(p_visit uuid) returns jsonb
language plpgsql as $$
declare
  v rg.visits;
  ref rg.referrals;
  v_cfg jsonb := rg.cfg('referral_program');
  v_validity int := coalesce((v_cfg ->> 'discount_validity_days')::int, 30);
  v_pct numeric := coalesce((v_cfg ->> 'discount_percent')::numeric, 15);
  v_title text := v_pct || '% off your next visit (friend referral)';
  v_valid_from timestamptz;
  v_expires timestamptz;
  v_r1 record; v_r2 record;
  v_recent int;
begin
  select * into v from rg.visits where id = p_visit;
  if v.customer_id is null then return null; end if;
  select * into ref from rg.referrals
  where referred_customer_id = v.customer_id and status = 'pending' for update;
  if not found then return null; end if;

  if ref.expires_at <= rg.app_now() then
    update rg.referrals set status = 'expired', resolved_at = rg.app_now() where id = ref.id;
    return jsonb_build_object('referral_id', ref.id, 'result', 'expired');
  end if;
  if v.total_cents < coalesce((v_cfg ->> 'min_friend_spend_cents')::int, 0) then
    return jsonb_build_object('referral_id', ref.id, 'result', 'pending_min_spend');
  end if;
  -- "visits with a friend": the referrer must have been at the same table that day
  if coalesce((v_cfg ->> 'require_referrer_same_table_same_day')::boolean, true) and not exists (
       select 1 from rg.visits rv
       where rv.customer_id = ref.referrer_customer_id and rv.table_id = v.table_id
         and rv.status in ('open','completed')
         and rg.local_date(rv.started_at) = rg.local_date(v.started_at)) then
    return jsonb_build_object('referral_id', ref.id, 'result', 'pending_referrer_not_present');
  end if;
  select count(*) into v_recent from rg.referrals
  where referrer_customer_id = ref.referrer_customer_id and status = 'rewarded'
    and resolved_at > rg.app_now() - interval '30 days';
  if v_recent >= coalesce((v_cfg ->> 'max_rewarded_per_referrer_per_30_days')::int, 5) then
    update rg.referrals set status = 'rejected', rejection_reason = 'referrer_cap_reached',
           resolved_at = rg.app_now() where id = ref.id;
    return jsonb_build_object('referral_id', ref.id, 'result', 'rejected_cap');
  end if;

  update rg.referrals set status = 'rewarded', qualifying_visit_id = v.id, resolved_at = rg.app_now()
  where id = ref.id;
  v_valid_from := rg.local_day_start(rg.local_today() + 1);              -- usable from the next visit
  v_expires := rg.local_day_start(rg.local_today() + 1 + v_validity);
  select * into v_r1 from rg.issue_reward(ref.referrer_customer_id, 'referral_discount', v_title, 'percent_off',
                         v_pct, v_valid_from, v_expires, 'referral:' || ref.id || ':referrer', v.id);
  select * into v_r2 from rg.issue_reward(ref.referred_customer_id, 'referral_discount', v_title, 'percent_off',
                         v_pct, v_valid_from, v_expires, 'referral:' || ref.id || ':friend', v.id);
  perform rg.award_points(ref.referrer_customer_id, 'referral_referrer', 'referral', ref.id::text);
  perform rg.award_points(ref.referred_customer_id, 'referral_friend', 'referral', ref.id::text);
  perform rg.queue_notification(ref.referrer_customer_id, 'referral_reward', 'referral_reward:' || ref.id || ':referrer',
            jsonb_build_object('reward_code', v_r1.code, 'discount_percent', v_pct,
                               'friend_first_name', (select rg.first_name(full_name) from rg.customers where id = ref.referred_customer_id),
                               'valid_until', to_char(rg.local_today() + v_validity, 'YYYY-MM-DD')));
  perform rg.queue_notification(ref.referred_customer_id, 'referral_reward', 'referral_reward:' || ref.id || ':friend',
            jsonb_build_object('reward_code', v_r2.code, 'discount_percent', v_pct,
                               'friend_first_name', (select rg.first_name(full_name) from rg.customers where id = ref.referrer_customer_id),
                               'valid_until', to_char(rg.local_today() + v_validity, 'YYYY-MM-DD')));
  return jsonb_build_object('referral_id', ref.id, 'result', 'rewarded',
                            'referrer_reward_id', v_r1.reward_id, 'friend_reward_id', v_r2.reward_id);
end $$;

-- Completes a visit: totals, loyalty, review request, referral qualification, referral code.
create or replace function complete_visit(p_visit uuid, p_actor text) returns jsonb
language plpgsql as $$
declare
  v rg.visits;
  v_total int;
  v_points int := 0;
  v_review_token text;
  v_referral jsonb;
  v_code text;
  v_delay int := coalesce((rg.cfg('reviews') ->> 'delay_minutes')::int, 120);
begin
  select * into v from rg.visits where id = p_visit for update;
  if not found or v.status <> 'open' then
    return jsonb_build_object('visit_id', p_visit, 'result', 'not_open');
  end if;

  -- orders still in the kitchen flow are closed with the visit
  insert into rg.order_status_history (order_id, from_status, to_status, changed_by)
  select id, status, 'completed', p_actor from rg.orders
  where visit_id = v.id and status not in ('completed','cancelled');
  update rg.orders set status = 'completed', updated_at = rg.app_now()
  where visit_id = v.id and status not in ('completed','cancelled');

  select coalesce(sum(subtotal_cents),0) into v_total from rg.orders
  where visit_id = v.id and status <> 'cancelled';

  update rg.visits set status = 'completed', completed_at = rg.app_now(), total_cents = v_total
  where id = v.id returning * into v;

  if v.customer_id is not null then
    update rg.customers set last_visit_at = v.completed_at where id = v.customer_id;
    v_points := rg.award_points(v.customer_id, 'visit_completed', 'visit', v.id::text)
              + rg.award_points(v.customer_id, 'spend', 'visit', v.id::text, v_total);

    -- one review request per visit (UNIQUE visit_id), sent after a delay
    insert into rg.review_requests (visit_id, customer_id) values (v.id, v.customer_id)
    on conflict (visit_id) do nothing returning token into v_review_token;
    if v_review_token is not null then
      perform rg.queue_notification(v.customer_id, 'review_request', 'review_request:' || v.id,
                jsonb_build_object('review_token', v_review_token),
                rg.app_now() + make_interval(mins => v_delay));
    end if;

    v_referral := rg.process_referral_for_visit(v.id);
    v_code := rg.ensure_referral_code(v.customer_id);
  end if;

  return jsonb_build_object('visit_id', v.id, 'result', 'completed', 'customer_id', v.customer_id,
                            'total_cents', v_total, 'points_awarded', v_points,
                            'review_requested', v_review_token is not null,
                            'referral', v_referral, 'referral_code', v_code);
end $$;

-- ---------------------------------------------------------------------
-- Menu (public + AI context). Allergen claims come only from verified data.
-- ---------------------------------------------------------------------
create or replace function menu_items_json(p_only_available boolean default false) returns jsonb
language sql stable as $$
  with pop as (
    select oi.menu_item_id, sum(oi.quantity) as qty
    from rg.order_items oi join rg.orders o on o.id = oi.order_id
    where o.status <> 'cancelled' and o.created_at > rg.app_now() - interval '60 days'
    group by 1
  ), ranked as (
    select menu_item_id, rank() over (order by qty desc) as rnk from pop
  )
  select coalesce(jsonb_agg(item order by sort_cat, sort_item), '[]'::jsonb) from (
    select c.sort as sort_cat, m.sort as sort_item, jsonb_build_object(
      'id', m.id, 'slug', m.slug, 'name', m.name, 'category', c.name,
      'description', m.description, 'price_cents', m.price_cents,
      'price', to_char(m.price_cents / 100.0, 'FM999990.00'),
      'image_url', m.image_url, 'available', m.is_available,
      'signature', m.is_signature, 'serves', m.serves, 'spice_level', m.spice_level,
      'popularity_rank', r.rnk,
      'dietary_tags', coalesce((select jsonb_agg(t.tag_code order by t.tag_code) from rg.menu_item_dietary_tags t where t.menu_item_id = m.id), '[]'),
      'ingredients', coalesce((select jsonb_agg(jsonb_build_object('name', i.name, 'removable', mi.removable) order by i.name)
                                from rg.menu_item_ingredients mi join rg.ingredients i on i.id = mi.ingredient_id
                                where mi.menu_item_id = m.id), '[]'),
      'allergens_contains', coalesce((select jsonb_agg(a.allergen_code order by a.allergen_code) from rg.menu_item_allergens a
                                       where a.menu_item_id = m.id and a.presence = 'contains'), '[]'),
      'allergens_may_contain', coalesce((select jsonb_agg(a.allergen_code order by a.allergen_code) from rg.menu_item_allergens a
                                       where a.menu_item_id = m.id and a.presence = 'may_contain'), '[]'),
      'allergen_info_verified', m.allergen_info_verified_at is not null,
      'allergen_info_verified_on', m.allergen_info_verified_at,
      'modifiers', coalesce((select jsonb_agg(jsonb_build_object('name', md.name, 'price_delta_cents', md.price_delta_cents) order by md.id)
                              from rg.menu_item_modifiers md where md.menu_item_id = m.id), '[]')
    ) as item
    from rg.menu_items m join rg.menu_categories c on c.id = m.category_id
    left join ranked r on r.menu_item_id = m.id
    where (not p_only_available or m.is_available)
  ) s
$$;

create or replace function api_menu(p jsonb default '{}') returns jsonb
language sql stable security definer set search_path = rg, public, extensions as $$
  select rg.resp(200, jsonb_build_object(
    'restaurant', rg.cfg('restaurant') - 'staff_email',
    'allergens', (select jsonb_object_agg(code, name) from rg.allergens),
    'items', rg.menu_items_json(false)))
$$;

-- ---------------------------------------------------------------------
-- API: QR scan + opt-in choice (funnel analytics)
-- ---------------------------------------------------------------------
create or replace function api_log_scan(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_table rg.dining_tables;
  v_session uuid;
  v_choice text := nullif(p ->> 'choice', '');
begin
  begin v_session := (p ->> 'session_id')::uuid;
  exception when others then return rg.err(400, 'invalid_session', 'session_id must be a UUID'); end;
  select * into v_table from rg.dining_tables where code = upper(p ->> 'table_code') and active;
  if v_session is null or not found then return rg.err(400, 'invalid_table', 'Unknown table'); end if;
  if v_choice is not null and v_choice not in ('yes','no') then
    return rg.err(400, 'invalid_choice', 'choice must be yes or no');
  end if;
  insert into rg.qr_scans (session_id, table_id, scanned_at, opt_in_choice, choice_at, referral_code)
  values (v_session, v_table.id, rg.app_now(), v_choice, case when v_choice is not null then rg.app_now() end,
          nullif(upper(p ->> 'referral_code'), ''))
  on conflict (session_id) do update
    set opt_in_choice = coalesce(excluded.opt_in_choice, rg.qr_scans.opt_in_choice),
        choice_at = coalesce(rg.qr_scans.choice_at, excluded.choice_at),
        referral_code = coalesce(rg.qr_scans.referral_code, excluded.referral_code);
  return rg.resp(200, jsonb_build_object('table', jsonb_build_object('code', v_table.code, 'label', v_table.label)));
end $$;

-- ---------------------------------------------------------------------
-- API: registration (reward opt-in)
-- ---------------------------------------------------------------------
create or replace function api_register(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_reg jsonb := rg.cfg('registration');
  v_wel jsonb := rg.cfg('welcome_reward');
  v_refcfg jsonb := rg.cfg('referral_program');
  v_session uuid;
  v_table rg.dining_tables;
  v_name text := btrim(regexp_replace(coalesce(p ->> 'full_name',''), '\s+', ' ', 'g'));
  v_phone text := rg.normalize_phone(p ->> 'phone');
  v_email text := rg.normalize_email(p ->> 'email');
  v_dob date;
  v_age int;
  v_consent boolean := coalesce((p ->> 'marketing_consent')::boolean, false);
  v_existing uuid;
  v_customer uuid;
  v_visit uuid;
  v_token text;
  v_reward record;
  v_valid_from timestamptz;
  v_expires timestamptz;
  v_ref_code text := nullif(rg.canonical_code(p ->> 'referral_code'), '');
  v_referrer rg.customers;
  v_device_customer uuid := rg.customer_by_device(p ->> 'device_token');
  v_ref_status text := null;
  v_ref_reason text;
  v_errors jsonb := '{}';
  v_recent int;
begin
  -- 1. Input validation ------------------------------------------------
  begin v_session := (p ->> 'session_id')::uuid; exception when others then v_session := null; end;
  select * into v_table from rg.dining_tables where code = upper(p ->> 'table_code') and active;
  if v_session is null or v_table.id is null then
    return rg.err(400, 'invalid_table', 'This QR code is not valid. Please ask a member of staff.');
  end if;
  if length(v_name) < 2 or length(v_name) > 100 or v_name !~ '[[:alpha:]]' then
    v_errors := v_errors || '{"full_name":"Please enter your full name."}';
  end if;
  if v_phone is null then v_errors := v_errors || '{"phone":"Please enter a valid phone number."}'; end if;
  if v_email is null then v_errors := v_errors || '{"email":"Please enter a valid email address."}'; end if;
  begin
    v_dob := (p ->> 'date_of_birth')::date;
    v_age := extract(year from age(rg.local_today(), v_dob));
  exception when others then v_dob := null; end;
  if v_dob is null or v_dob > rg.local_today() or v_age > 120 then
    v_errors := v_errors || '{"date_of_birth":"Please enter a valid date of birth."}';
  elsif v_age < coalesce((v_reg ->> 'min_age')::int, 16) then
    v_errors := v_errors || jsonb_build_object('date_of_birth',
                'You must be at least ' || coalesce(v_reg ->> 'min_age','16') || ' to join the rewards program.');
  end if;
  if v_errors <> '{}' then
    return rg.err(422, 'validation_failed', 'Please check the highlighted fields.', jsonb_build_object('fields', v_errors));
  end if;

  -- 2. Abuse limits ------------------------------------------------------
  select count(*) into v_recent from rg.customers
  where registered_table_id = v_table.id and registered_at > rg.app_now() - interval '1 hour';
  if v_recent >= coalesce((v_reg ->> 'max_per_table_per_hour')::int, 20) then
    return rg.err(429, 'rate_limited', 'Too many sign-ups from this table. Please ask a member of staff.');
  end if;

  -- 3. De-duplication (serialised per phone and per email) --------------
  perform pg_advisory_xact_lock(hashtext('phone:' || v_phone));
  perform pg_advisory_xact_lock(hashtext('email:' || v_email));
  select id into v_existing from rg.customers
  where status = 'active' and (phone_e164 = v_phone or email_normalized = v_email)
  order by (phone_e164 = v_phone) desc limit 1;

  if v_existing is not null then
    update rg.qr_scans set opt_in_choice = 'yes', choice_at = coalesce(choice_at, rg.app_now()),
           registered_customer_id = v_existing where session_id = v_session;
    -- A referral code typed by an existing customer is recorded as rejected (fraud analytics).
    if v_ref_code is not null then
      select * into v_referrer from rg.customers where rg.canonical_code(referral_code) = v_ref_code and status = 'active';
      if found then
        insert into rg.referrals (referrer_customer_id, referred_customer_id, referral_code, status, rejection_reason,
                                  expires_at, resolved_at)
        values (v_referrer.id, case when v_referrer.id <> v_existing then v_existing end, v_ref_code, 'rejected',
                case when v_referrer.id = v_existing then 'self_referral' else 'existing_customer' end,
                rg.app_now(), rg.app_now());
      end if;
    end if;
    -- Do not reveal anything about the existing profile (the visitor may not be its owner).
    return rg.resp(200, jsonb_build_object('already_registered', true,
      'message', 'You are already part of our rewards program. Your rewards are linked to your profile: just give your phone number to our staff on your next visit.'));
  end if;

  -- 4. Create the customer ------------------------------------------------
  insert into rg.customers (full_name, phone_e164, email_normalized, date_of_birth, source, registered_table_id, registered_at)
  values (v_name, v_phone, v_email, v_dob, case when v_ref_code is not null then 'referral' else 'qr' end,
          v_table.id, rg.app_now())
  returning id into v_customer;

  insert into rg.marketing_consents (customer_id, channel, purpose, granted, consent_text_version, source, recorded_at)
  values (v_customer, 'email', 'marketing', v_consent, coalesce(p ->> 'consent_text_version', 'unknown'),
          'registration_form', rg.app_now());

  v_token := encode(gen_random_bytes(24), 'hex');
  insert into rg.customer_devices (token_hash, customer_id) values (rg.sha256_hex(v_token), v_customer);

  v_visit := rg.open_visit(v_table.id, v_session, v_customer);

  update rg.qr_scans set opt_in_choice = 'yes', choice_at = coalesce(choice_at, rg.app_now()),
         registered_customer_id = v_customer
  where session_id = v_session;
  if not found then
    insert into rg.qr_scans (session_id, table_id, scanned_at, opt_in_choice, choice_at, registered_customer_id, referral_code)
    values (v_session, v_table.id, rg.app_now(), 'yes', rg.app_now(), v_customer, v_ref_code);
  end if;

  -- 5. Welcome reward: valid from the next local day, through the end of day +24 --
  v_valid_from := rg.local_day_start(rg.local_today() + coalesce((v_wel ->> 'min_days_before_redeem')::int, 1));
  v_expires := rg.local_day_start(rg.local_today() + coalesce((v_wel ->> 'validity_days')::int, 24) + 1);
  select * into v_reward from rg.issue_reward(v_customer, 'welcome', coalesce(v_wel ->> 'title','Complimentary appetizer'),
                          'free_item', 0, v_valid_from, v_expires, 'welcome', v_visit, 'registration');

  -- 6. Referral ----------------------------------------------------------
  if v_ref_code is not null then
    select * into v_referrer from rg.customers where rg.canonical_code(referral_code) = v_ref_code and status = 'active';
    if not found then
      v_ref_status := 'rejected'; v_ref_reason := 'unknown_code';
    elsif not coalesce((v_refcfg ->> 'enabled')::boolean, false) then
      v_ref_status := 'rejected'; v_ref_reason := 'program_disabled';
    elsif v_device_customer = v_referrer.id then
      v_ref_status := 'rejected'; v_ref_reason := 'self_referral_same_device';
    else
      v_ref_status := 'pending';
    end if;
    if v_referrer.id is not null then
      insert into rg.referrals (referrer_customer_id, referred_customer_id, referral_code, status, rejection_reason,
                                expires_at, resolved_at)
      values (v_referrer.id, v_customer, v_ref_code, v_ref_status, v_ref_reason,
              rg.app_now() + make_interval(days => coalesce((v_refcfg ->> 'pending_expiry_days')::int, 30)),
              case when v_ref_status = 'rejected' then rg.app_now() end);
    end if;
  end if;

  -- 7. Confirmation email (service message, contains the code) -------------
  perform rg.queue_notification(v_customer, 'welcome_confirmation', 'welcome_confirmation:' || v_customer,
            jsonb_build_object('reward_code', v_reward.code,
                               'reward_title', coalesce(v_wel ->> 'title','Complimentary appetizer'),
                               'valid_days', coalesce((v_wel ->> 'validity_days')::int, 24),
                               'valid_until', to_char(rg.local_date(v_expires - interval '1 second'), 'YYYY-MM-DD')));

  return rg.resp(201, jsonb_build_object(
    'already_registered', false,
    'customer', jsonb_build_object('id', v_customer, 'first_name', rg.first_name(v_name)),
    'device_token', v_token,
    'reward', jsonb_build_object('code', v_reward.code, 'title', coalesce(v_wel ->> 'title','Complimentary appetizer'),
                                 'valid_days', coalesce((v_wel ->> 'validity_days')::int, 24),
                                 'valid_from', v_valid_from, 'expires_at', v_expires,
                                 'valid_until_local', to_char(rg.local_date(v_expires - interval '1 second'), 'YYYY-MM-DD')),
    'referral', case when v_ref_code is null then null
                     else jsonb_build_object('status', coalesce(v_ref_status,'rejected'), 'reason', v_ref_reason) end,
    'message', 'Congratulations! Your complimentary appetizer is waiting for you on your next visit. Your reward is valid for '
               || coalesce((v_wel ->> 'validity_days')::int, 24) || ' days.'));
end $$;

-- ---------------------------------------------------------------------
-- API: "My rewards" for the browser that registered
-- ---------------------------------------------------------------------
create or replace function api_me(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_customer uuid := rg.customer_by_device(p ->> 'device_token');
  c rg.customers;
  l rg.v_customer_loyalty;
begin
  if v_customer is null then return rg.err(401, 'unknown_device', 'Not registered on this device'); end if;
  update rg.customer_devices set last_seen_at = rg.app_now() where token_hash = rg.sha256_hex(p ->> 'device_token');
  select * into c from rg.customers where id = v_customer;
  select * into l from rg.v_customer_loyalty where customer_id = v_customer;
  return rg.resp(200, jsonb_build_object(
    'first_name', rg.first_name(c.full_name),
    'points', l.points, 'tier', l.tier, 'next_tier', l.next_tier,
    'completed_visits', (select count(*) from rg.visits where customer_id = c.id and status = 'completed'),
    'referral_code', c.referral_code,
    'referral_discount_percent', (rg.cfg('referral_program') ->> 'discount_percent')::numeric,
    'rewards', coalesce((select jsonb_agg(rg.reward_json(r) order by r.expires_at) from rg.rewards r
                         where r.customer_id = c.id and r.status = 'active'), '[]')));
end $$;

-- ---------------------------------------------------------------------
-- API: AI assistant context + logging
-- ---------------------------------------------------------------------
create or replace function api_chat_context(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_session uuid;
  v_customer uuid := rg.customer_by_device(p ->> 'device_token');
  v_msg text := btrim(coalesce(p ->> 'message', ''));
  v_recent int;
begin
  begin v_session := (p ->> 'session_id')::uuid; exception when others then v_session := null; end;
  if v_session is null then return rg.err(400, 'invalid_session', 'session_id must be a UUID'); end if;
  if length(v_msg) = 0 or length(v_msg) > 500 then
    return rg.err(400, 'invalid_message', 'Please type a question (max 500 characters).');
  end if;
  select count(*) into v_recent from rg.ai_chat_messages
  where session_id = v_session and role = 'user' and created_at > rg.app_now() - interval '1 hour';
  if v_recent >= coalesce((rg.cfg('ai_assistant') ->> 'max_messages_per_session_per_hour')::int, 30) then
    return rg.err(429, 'rate_limited', 'You have sent a lot of questions. Please ask a member of our team.');
  end if;
  return rg.resp(200, jsonb_build_object(
    'restaurant', rg.cfg('restaurant') - 'staff_email',
    'allergen_names', (select jsonb_object_agg(code, name) from rg.allergens),
    'menu', rg.menu_items_json(false),
    'history', coalesce((select jsonb_agg(jsonb_build_object('role', role, 'content', content) order by id)
                         from (select * from rg.ai_chat_messages where session_id = v_session
                               order by id desc limit 10) h), '[]'),
    'customer', case when v_customer is null then null else (
       select jsonb_build_object(
         'first_name', rg.first_name(c.full_name),
         'favourite_dishes', coalesce((select jsonb_agg(name) from (
             select oi.name_snapshot as name from rg.order_items oi join rg.orders o on o.id = oi.order_id
             where o.customer_id = c.id and o.status <> 'cancelled'
             group by 1 order by sum(oi.quantity) desc limit 3) f), '[]'),
         'active_rewards', coalesce((select jsonb_agg(r.title) from rg.rewards r
                                     where r.customer_id = c.id and r.status = 'active'), '[]'))
       from rg.customers c where c.id = v_customer) end));
end $$;

create or replace function api_chat_log(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_session uuid := (p ->> 'session_id')::uuid;
  v_customer uuid := rg.customer_by_device(p ->> 'device_token');
  v_table int := (select id from rg.dining_tables where code = upper(p ->> 'table_code'));
  v_ids int[];
  v_topics text[];
  v_escalate boolean := coalesce((p ->> 'escalate_to_staff')::boolean, false);
  v_alerts int;
  v_alert_id bigint;
begin
  -- Never trust dish ids from the model: keep only ids that exist on the menu.
  select coalesce(array_agg(distinct m.id), '{}') into v_ids
  from jsonb_array_elements_text(coalesce(p -> 'dish_ids', '[]')) x
  join rg.menu_items m on m.id::text = x.value;
  select coalesce(array_agg(distinct t.value), '{}') into v_topics
  from jsonb_array_elements_text(coalesce(p -> 'topics', '[]')) t
  where t.value in ('menu','dietary','allergens','ingredients','recommendation','price','popular','ordering','rewards','other');

  insert into rg.ai_chat_messages (session_id, customer_id, role, content, created_at)
  values (v_session, v_customer, 'user', left(p ->> 'question', 500), rg.app_now());
  insert into rg.ai_chat_messages (session_id, customer_id, role, content, dish_ids, topics, escalated, created_at)
  values (v_session, v_customer, 'assistant', left(p ->> 'answer', 4000), v_ids, v_topics, v_escalate, rg.app_now());

  if v_escalate then
    select count(*) into v_alerts from rg.staff_alerts
    where session_id = v_session and created_at > rg.app_now() - interval '1 hour';
    if v_alerts < 3 then
      insert into rg.staff_alerts (table_id, session_id, kind, message, created_at)
      values (v_table, v_session, 'allergy_question',
              left(coalesce(p ->> 'escalation_reason', 'Guest needs help') || ' | Guest asked: ' || (p ->> 'question'), 600),
              rg.app_now())
      returning id into v_alert_id;
      perform rg.queue_notification(null, 'staff_alert', 'staff_alert:' || v_alert_id,
                jsonb_build_object('table', (select label from rg.dining_tables where id = v_table),
                                   'message', p ->> 'escalation_reason', 'question', p ->> 'question'),
                null, 'staff');
    end if;
  end if;
  return rg.resp(200, jsonb_build_object('dish_ids', to_jsonb(v_ids), 'staff_alert_id', v_alert_id));
end $$;

-- ---------------------------------------------------------------------
-- API: ordering
-- ---------------------------------------------------------------------
create or replace function api_place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_session uuid;
  v_table rg.dining_tables;
  v_customer uuid := rg.customer_by_device(p ->> 'device_token');
  v_key text := left(p ->> 'idempotency_key', 80);
  v_existing rg.orders;
  v_visit uuid;
  v_order uuid;
  v_line jsonb;
  m rg.menu_items;
  v_mods jsonb;
  v_mod_total int;
  v_unit int;
  v_qty int;
  v_subtotal int := 0;
  v_lines int := 0;
  v_items jsonb := '[]';
  v_num bigint;
begin
  begin v_session := (p ->> 'session_id')::uuid; exception when others then v_session := null; end;
  select * into v_table from rg.dining_tables where code = upper(p ->> 'table_code') and active;
  if v_session is null or v_table.id is null then return rg.err(400, 'invalid_table', 'Unknown table or session'); end if;
  if v_key is null or length(v_key) < 8 then return rg.err(400, 'missing_idempotency_key', 'idempotency_key is required'); end if;

  -- Idempotency: a retried submit returns the original order.
  select * into v_existing from rg.orders where idempotency_key = v_key;
  if found then
    return rg.resp(200, jsonb_build_object('duplicate', true, 'order_id', v_existing.id,
                   'order_number', v_existing.order_number, 'status', v_existing.status,
                   'subtotal_cents', v_existing.subtotal_cents));
  end if;

  if jsonb_typeof(p -> 'items') <> 'array' or jsonb_array_length(p -> 'items') = 0 then
    return rg.err(400, 'empty_order', 'Your order is empty.');
  end if;
  if jsonb_array_length(p -> 'items') > 30 then return rg.err(400, 'too_many_lines', 'Too many lines in one order.'); end if;

  -- Price everything server-side; the browser's prices are ignored.
  for v_line in select * from jsonb_array_elements(p -> 'items') loop
    select * into m from rg.menu_items where id = (v_line ->> 'menu_item_id')::int;
    if not found then return rg.err(400, 'unknown_item', 'A dish in your order no longer exists.'); end if;
    if not m.is_available then
      return rg.err(409, 'item_unavailable', m.name || ' is not available right now.', jsonb_build_object('menu_item_id', m.id));
    end if;
    v_qty := coalesce((v_line ->> 'quantity')::int, 1);
    if v_qty < 1 or v_qty > 20 then return rg.err(400, 'invalid_quantity', 'Quantity must be between 1 and 20.'); end if;
    select coalesce(jsonb_agg(jsonb_build_object('name', md.name, 'price_delta_cents', md.price_delta_cents)), '[]'),
           coalesce(sum(md.price_delta_cents), 0), count(*)
      into v_mods, v_mod_total, v_lines
    from rg.menu_item_modifiers md
    where md.menu_item_id = m.id
      and md.name in (select jsonb_array_elements_text(coalesce(v_line -> 'modifiers', '[]')));
    if v_lines <> jsonb_array_length(coalesce(v_line -> 'modifiers', '[]')) then
      return rg.err(400, 'invalid_modifier', 'An option you chose is not available for ' || m.name || '.');
    end if;
    v_unit := m.price_cents + v_mod_total;
    v_subtotal := v_subtotal + v_unit * v_qty;
    v_items := v_items || jsonb_build_object('menu_item_id', m.id, 'name', m.name, 'quantity', v_qty,
                 'unit_price_cents', v_unit, 'modifiers', v_mods, 'note', left(nullif(btrim(v_line ->> 'note'), ''), 140),
                 'line_total_cents', v_unit * v_qty);
  end loop;

  v_visit := rg.open_visit(v_table.id, v_session, v_customer);
  if v_customer is null then select customer_id into v_customer from rg.visits where id = v_visit; end if;

  begin
    insert into rg.orders (visit_id, customer_id, table_id, session_id, subtotal_cents, note, idempotency_key, created_at, updated_at)
    values (v_visit, v_customer, v_table.id, v_session, v_subtotal, left(nullif(btrim(p ->> 'note'), ''), 280), v_key,
            rg.app_now(), rg.app_now())
    returning id, order_number into v_order, v_num;
  exception when unique_violation then
    -- two identical submits raced: return the winner
    select * into v_existing from rg.orders where idempotency_key = v_key;
    return rg.resp(200, jsonb_build_object('duplicate', true, 'order_id', v_existing.id,
                   'order_number', v_existing.order_number, 'status', v_existing.status,
                   'subtotal_cents', v_existing.subtotal_cents));
  end;

  insert into rg.order_items (order_id, menu_item_id, name_snapshot, unit_price_cents, quantity, modifiers, note, line_total_cents)
  select v_order, (i ->> 'menu_item_id')::int, i ->> 'name', (i ->> 'unit_price_cents')::int, (i ->> 'quantity')::int,
         i -> 'modifiers', i ->> 'note', (i ->> 'line_total_cents')::int
  from jsonb_array_elements(v_items) i;
  insert into rg.order_status_history (order_id, from_status, to_status, changed_by, changed_at)
  values (v_order, null, 'submitted', 'guest', rg.app_now());
  insert into rg.staff_alerts (table_id, session_id, kind, message, created_at)
  values (v_table.id, v_session, 'new_order', 'New order #' || v_num || ' at ' || v_table.label, rg.app_now());
  perform rg.queue_notification(null, 'staff_new_order', 'staff_new_order:' || v_order,
            jsonb_build_object('order_number', v_num, 'table', v_table.label,
                               'total', to_char(v_subtotal / 100.0, 'FM999990.00'), 'items', v_items,
                               'note', p ->> 'note'),
            null, 'staff');

  return rg.resp(201, jsonb_build_object('duplicate', false, 'order_id', v_order, 'order_number', v_num,
                 'status', 'submitted', 'table', v_table.label, 'subtotal_cents', v_subtotal, 'items', v_items));
end $$;

-- ---------------------------------------------------------------------
-- API: staff (order board, status, close table)
-- ---------------------------------------------------------------------
create or replace function api_staff_board(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare s rg.staff_users := rg.staff_auth(p ->> 'staff_token');
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Invalid staff token'); end if;
  return rg.resp(200, jsonb_build_object(
    'staff', jsonb_build_object('name', s.name, 'role', s.role),
    'orders', coalesce((select jsonb_agg(jsonb_build_object(
         'order_id', o.id, 'order_number', o.order_number, 'table', t.code, 'status', o.status,
         'subtotal_cents', o.subtotal_cents, 'note', o.note, 'created_at', o.created_at,
         'customer_first_name', rg.first_name(c.full_name),
         'items', (select jsonb_agg(jsonb_build_object('name', oi.name_snapshot, 'quantity', oi.quantity,
                                   'modifiers', oi.modifiers, 'note', oi.note)) from rg.order_items oi where oi.order_id = o.id))
         order by o.created_at)
       from rg.orders o join rg.dining_tables t on t.id = o.table_id left join rg.customers c on c.id = o.customer_id
       where o.status not in ('completed','cancelled')), '[]'),
    'open_tables', coalesce((select jsonb_agg(jsonb_build_object('table', t.code, 'open_visits', n) order by t.code)
       from (select table_id, count(*) n from rg.visits where status = 'open' group by 1) v
       join rg.dining_tables t on t.id = v.table_id), '[]'),
    'alerts', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'kind', a.kind, 'table', t.code,
                         'message', a.message, 'created_at', a.created_at) order by a.id desc)
       from rg.staff_alerts a left join rg.dining_tables t on t.id = a.table_id
       where a.status = 'open' and a.kind <> 'new_order'), '[]')));
end $$;

create or replace function api_staff_order_status(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  s rg.staff_users := rg.staff_auth(p ->> 'staff_token');
  o rg.orders;
  v_to text := p ->> 'status';
  v_allowed jsonb := '{"submitted":["accepted","cancelled"],"accepted":["preparing","cancelled"],
                       "preparing":["served","cancelled"],"served":["completed"]}';
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Invalid staff token'); end if;
  select * into o from rg.orders where id = (p ->> 'order_id')::uuid for update;
  if not found then return rg.err(404, 'not_found', 'Order not found'); end if;
  if o.status = v_to then return rg.resp(200, jsonb_build_object('order_id', o.id, 'status', o.status, 'unchanged', true)); end if;
  if not coalesce(v_allowed -> o.status ? v_to, false) then
    return rg.err(409, 'invalid_transition', format('Cannot move an order from %s to %s', o.status, v_to));
  end if;
  update rg.orders set status = v_to, updated_at = rg.app_now() where id = o.id;
  insert into rg.order_status_history (order_id, from_status, to_status, changed_by, changed_at)
  values (o.id, o.status, v_to, 'staff:' || s.name, rg.app_now());
  return rg.resp(200, jsonb_build_object('order_id', o.id, 'from', o.status, 'status', v_to));
end $$;

-- "Table paid and left": completes every open visit at the table.
create or replace function api_staff_close_table(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  s rg.staff_users := rg.staff_auth(p ->> 'staff_token');
  v_table rg.dining_tables;
  v record;
  v_results jsonb := '[]';
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Invalid staff token'); end if;
  select * into v_table from rg.dining_tables where code = upper(p ->> 'table_code');
  if not found then return rg.err(404, 'not_found', 'Unknown table'); end if;
  -- Referrer visits first, so a referred friend at the same table qualifies in the same call.
  for v in select id from rg.visits where table_id = v_table.id and status = 'open'
           order by (customer_id in (select referred_customer_id from rg.referrals where status = 'pending' and referred_customer_id is not null)) nulls first,
                    started_at loop
    v_results := v_results || rg.complete_visit(v.id, 'staff:' || s.name);
  end loop;
  update rg.staff_alerts set status = 'acknowledged' where table_id = v_table.id and status = 'open';
  return rg.resp(200, jsonb_build_object('table', v_table.code, 'visits', v_results));
end $$;

-- ---------------------------------------------------------------------
-- API: staff customer lookup + reward redemption
-- ---------------------------------------------------------------------
create or replace function api_staff_lookup(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  s rg.staff_users := rg.staff_auth(p ->> 'staff_token');
  c rg.customers;
  l rg.v_customer_loyalty;
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Invalid staff token'); end if;
  select * into c from rg.customers where phone_e164 = rg.normalize_phone(p ->> 'phone') and status = 'active';
  if not found then return rg.err(404, 'not_found', 'No member with this phone number'); end if;
  select * into l from rg.v_customer_loyalty where customer_id = c.id;
  return rg.resp(200, jsonb_build_object(
    'customer_id', c.id, 'name', c.full_name, 'phone_masked', '••••' || right(c.phone_e164, 4),
    'points', l.points, 'tier', l.tier, 'referral_code', c.referral_code,
    'completed_visits', (select count(*) from rg.visits where customer_id = c.id and status = 'completed'),
    'rewards', coalesce((select jsonb_agg(rg.reward_json(r) order by r.expires_at) from rg.rewards r
                         where r.customer_id = c.id and r.status = 'active'), '[]')));
end $$;

create or replace function api_staff_redeem(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  s rg.staff_users := rg.staff_auth(p ->> 'staff_token');
  v_code text := rg.canonical_code(p ->> 'code');
  v_last4 text := regexp_replace(coalesce(p ->> 'phone_last4',''), '\D', '', 'g');
  v_table rg.dining_tables;
  r rg.rewards;
  c rg.customers;
  v_fails int;
  v_visit uuid;
  v_points int := 0;
  v_now timestamptz := rg.app_now();
  v_reason text;
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Invalid staff token'); end if;
  select count(*) into v_fails from rg.redemption_attempts
  where staff_id = s.id and not success and created_at > v_now - interval '10 minutes';
  if v_fails >= coalesce((rg.cfg('security') ->> 'max_failed_redemptions_per_10_min')::int, 10) then
    return rg.err(429, 'too_many_attempts', 'Too many failed attempts. Wait 10 minutes or ask a manager.');
  end if;
  select * into v_table from rg.dining_tables where code = upper(p ->> 'table_code') and active;
  if not found then return rg.err(400, 'invalid_table', 'Choose the table the guest is sitting at.'); end if;
  if length(v_last4) <> 4 then return rg.err(400, 'phone_required', 'Ask the guest for the last 4 digits of their phone number.'); end if;

  select * into r from rg.rewards where code_hash = rg.sha256_hex(v_code) for update;
  if found then select * into c from rg.customers where id = r.customer_id; end if;

  -- Ownership check: a code alone is not proof of identity.
  v_reason := case
    when r.id is null then 'not_found'
    when c.status <> 'active' or right(c.phone_e164, 4) <> v_last4 then 'ownership_mismatch'
    when r.status = 'redeemed' then 'already_redeemed'
    when r.status in ('expired','cancelled') or v_now >= r.expires_at then 'expired'
    when v_now < r.valid_from then 'not_yet_valid'
  end;
  if v_reason is not null then
    insert into rg.redemption_attempts (staff_id, code_hint, success, reason, created_at)
    values (s.id, right(v_code, 4), false, v_reason, v_now);
    return case v_reason
      when 'not_found' then rg.err(404, v_reason, 'Code not recognised. Check the code and the phone digits.')
      when 'ownership_mismatch' then rg.err(404, v_reason, 'Code not recognised. Check the code and the phone digits.')
      when 'already_redeemed' then rg.err(409, v_reason, 'This reward was already used on ' ||
                                     to_char(r.redeemed_at at time zone rg.tz(), 'YYYY-MM-DD HH24:MI') || '.')
      when 'expired' then rg.err(410, v_reason, 'This reward has expired.')
      else rg.err(409, v_reason, 'This reward can be used from ' ||
                  to_char(r.valid_from at time zone rg.tz(), 'YYYY-MM-DD') || ' (on a later visit).') end;
  end if;

  v_visit := rg.open_visit(v_table.id, null, c.id, 'staff');
  update rg.rewards set status = 'redeemed', redeemed_at = v_now where id = r.id;
  insert into rg.reward_redemptions (reward_id, customer_id, visit_id, staff_id, redeemed_at)
  values (r.id, c.id, v_visit, s.id, v_now);
  insert into rg.reward_events (reward_id, event, actor, details, created_at)
  values (r.id, 'redeemed', 'staff:' || s.name, jsonb_build_object('visit_id', v_visit, 'table', v_table.code), v_now);
  insert into rg.redemption_attempts (staff_id, code_hint, success, reason, created_at)
  values (s.id, right(v_code, 4), true, null, v_now);
  v_points := case r.type
                when 'welcome' then rg.award_points(c.id, 'welcome_redeemed', 'reward', r.id::text)
                when 'birthday' then rg.award_points(c.id, 'birthday_redeemed', 'reward', r.id::text)
                else 0 end;

  return rg.resp(200, jsonb_build_object(
    'redeemed', rg.reward_json((select x from rg.rewards x where x.id = r.id)),
    'customer', jsonb_build_object('first_name', rg.first_name(c.full_name)),
    'visit_id', v_visit, 'points_awarded', v_points,
    'points_balance', (select points from rg.v_customer_loyalty where customer_id = c.id)));
end $$;

-- ---------------------------------------------------------------------
-- API: reviews + unsubscribe
-- ---------------------------------------------------------------------
create or replace function api_review_context(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare rr rg.review_requests; v rg.visits;
begin
  select * into rr from rg.review_requests where token = p ->> 'token';
  if not found then return rg.err(404, 'not_found', 'This review link is not valid.'); end if;
  select * into v from rg.visits where id = rr.visit_id;
  return rg.resp(200, jsonb_build_object(
    'first_name', (select rg.first_name(full_name) from rg.customers where id = rr.customer_id),
    'visit_date', rg.local_date(v.started_at), 'already_submitted', rr.submitted_at is not null,
    'restaurant_name', rg.cfg('restaurant') ->> 'name'));
end $$;

create or replace function api_submit_review(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  rr rg.review_requests;
  v_rating int;
begin
  select * into rr from rg.review_requests where token = p ->> 'token' for update;
  if not found then return rg.err(404, 'not_found', 'This review link is not valid.'); end if;
  if rr.submitted_at is not null then return rg.err(409, 'already_submitted', 'Thanks, we already have your feedback for this visit.'); end if;
  begin v_rating := (p ->> 'rating')::int; exception when others then v_rating := null; end;
  if v_rating is null or v_rating not between 1 and 5 then return rg.err(400, 'invalid_rating', 'Please choose 1 to 5 stars.'); end if;
  insert into rg.reviews (visit_id, customer_id, rating, comment, created_at)
  values (rr.visit_id, rr.customer_id, v_rating, left(nullif(btrim(p ->> 'comment'), ''), 2000), rg.app_now());
  update rg.review_requests set submitted_at = rg.app_now() where id = rr.id;
  if v_rating <= 2 then
    insert into rg.staff_alerts (kind, message, created_at)
    values ('system', 'Low rating (' || v_rating || '/5): ' || coalesce(left(p ->> 'comment', 300), 'no comment'), rg.app_now());
  end if;
  -- The public review link is offered to every guest, whatever the rating (no "review gating").
  return rg.resp(201, jsonb_build_object('thank_you', true,
                 'public_review_url', rg.cfg('restaurant') ->> 'public_review_url'));
end $$;

create or replace function api_unsubscribe(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare c rg.customers;
begin
  select * into c from rg.customers where unsubscribe_token = p ->> 'token' and status = 'active';
  if not found then return rg.err(404, 'not_found', 'Link not valid.'); end if;
  insert into rg.marketing_consents (customer_id, channel, purpose, granted, consent_text_version, source, recorded_at)
  values (c.id, 'email', 'marketing', false, 'unsubscribe', 'unsubscribe_link', rg.app_now());
  update rg.notifications n set status = 'skipped', skip_reason = 'unsubscribed'
  from rg.message_templates t
  where n.customer_id = c.id and n.status = 'queued' and t.key = n.type and t.purpose = 'marketing';
  return rg.resp(200, jsonb_build_object('unsubscribed', true));
end $$;

-- ---------------------------------------------------------------------
-- JOB: daily lifecycle (rewards, birthdays, referrals, stale visits, retention)
-- Safe to run any number of times per day.
-- ---------------------------------------------------------------------
create or replace function job_daily_lifecycle(p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_now timestamptz := rg.app_now();
  v_today date := rg.local_today();
  v_wel jsonb := rg.cfg('welcome_reward');
  v_bd jsonb := rg.cfg('birthday_campaign');
  v_ret jsonb := rg.cfg('retention');
  v_ext_days int := coalesce((v_wel ->> 'extension_days')::int, 7);
  v_max_ext int := coalesce((v_wel ->> 'max_extensions')::int, 1);
  v_grace int := coalesce((v_wel ->> 'extension_grace_days')::int, 3);
  v_lead int := coalesce((v_bd ->> 'lead_days')::int, 7);
  r record;
  v_new_exp timestamptz;
  v_bday date;
  v_rw record;
  v_nid uuid;
  v_extended int := 0; v_expired int := 0; v_birthdays int := 0; v_ref_expired int := 0;
  v_stale int := 0; v_chat_deleted int := 0;
begin
  -- Only one run at a time (a second concurrent run exits immediately).
  if not pg_try_advisory_xact_lock(hashtext('rg.job_daily_lifecycle')) then
    return rg.resp(200, jsonb_build_object('skipped', 'already_running'));
  end if;

  -- 1. Close visits left open (forgotten "close table"). With orders => completed, else cancelled.
  for r in select id from rg.visits
           where status = 'open' and started_at < v_now - make_interval(hours => coalesce((rg.cfg('visits') ->> 'auto_close_after_hours')::int, 12)) loop
    if exists (select 1 from rg.orders where visit_id = r.id and status <> 'cancelled')
       or exists (select 1 from rg.reward_redemptions where visit_id = r.id) then
      perform rg.complete_visit(r.id, 'system:auto_close');
    else
      update rg.visits set status = 'cancelled', completed_at = v_now where id = r.id;
    end if;
    v_stale := v_stale + 1;
  end loop;

  -- 2a. Unredeemed welcome rewards that just expired: extend once + reminder.
  for r in select * from rg.rewards
           where status = 'active' and type = 'welcome' and expires_at <= v_now
             and extensions_used < v_max_ext
             and expires_at > v_now - make_interval(days => v_grace)   -- don't revive old rewards after an outage
           for update skip locked loop
    v_new_exp := rg.local_day_start(v_today + v_ext_days + 1);         -- valid through the end of today + 7
    update rg.rewards set expires_at = v_new_exp, extensions_used = extensions_used + 1 where id = r.id;
    insert into rg.reward_events (reward_id, event, old_expires_at, new_expires_at, actor, details, created_at)
    values (r.id, 'extended', r.expires_at, v_new_exp, 'job:daily_lifecycle',
            jsonb_build_object('extension_no', r.extensions_used + 1, 'days', v_ext_days), v_now);
    perform rg.queue_notification(r.customer_id, 'reward_reminder',
              'reward_reminder:' || r.id || ':' || (r.extensions_used + 1),
              jsonb_build_object('reward_title', r.title, 'extension_days', v_ext_days,
                                 'valid_until', to_char(v_today + v_ext_days, 'YYYY-MM-DD'),
                                 'code_hint', r.code_hint),
              rg.marketing_send_time());
    v_extended := v_extended + 1;
  end loop;

  -- 2b. Everything else past its expiry becomes expired.
  for r in select * from rg.rewards where status = 'active' and expires_at <= v_now for update skip locked loop
    update rg.rewards set status = 'expired' where id = r.id;
    insert into rg.reward_events (reward_id, event, old_expires_at, actor, created_at)
    values (r.id, 'expired', r.expires_at, 'job:daily_lifecycle', v_now);
    v_expired := v_expired + 1;
  end loop;

  -- 3. Birthdays: everyone whose next birthday is within lead_days (normally exactly 7 days ahead;
  --    the window also catches up after a missed run). 29 Feb => 28 Feb in non-leap years.
  if coalesce((v_bd ->> 'enabled')::boolean, true) then
    for r in select c.id, c.full_name, c.date_of_birth from rg.customers c
             where c.status = 'active' and c.date_of_birth is not null loop
      v_bday := null;
      for y in 0..1 loop
        v_bday := make_date(extract(year from v_today)::int + y, extract(month from r.date_of_birth)::int,
                            least(extract(day from r.date_of_birth)::int,
                                  extract(day from (make_date(extract(year from v_today)::int + y,
                                         extract(month from r.date_of_birth)::int, 1) + interval '1 month - 1 day'))::int));
        exit when v_bday >= v_today;
      end loop;
      continue when v_bday - v_today > v_lead;
      insert into rg.birthday_campaigns (customer_id, birthday_date, created_at) values (r.id, v_bday, v_now)
      on conflict (customer_id, birthday_date) do nothing;
      continue when not found;                                   -- already handled this birthday
      select * into v_rw from rg.issue_reward(r.id, 'birthday', coalesce(v_bd ->> 'reward_title','Birthday surprise'),
                          coalesce(v_bd ->> 'value_type','free_item'), coalesce((v_bd ->> 'value')::numeric, 0),
                          rg.local_day_start(v_today),
                          rg.local_day_start(v_bday + coalesce((v_bd ->> 'valid_days_after_birthday')::int, 7) + 1),
                          'birthday:' || v_bday, null, 'job:daily_lifecycle');
      v_nid := rg.queue_notification(r.id, 'birthday', 'birthday:' || r.id || ':' || v_bday,
                 jsonb_build_object('reward_title', coalesce(v_bd ->> 'reward_title','Birthday surprise'),
                                    'birthday_date', to_char(v_bday, 'YYYY-MM-DD'), 'reward_code', v_rw.code,
                                    'valid_until', to_char(v_bday + coalesce((v_bd ->> 'valid_days_after_birthday')::int, 7), 'YYYY-MM-DD')),
                 rg.marketing_send_time());
      update rg.birthday_campaigns set reward_id = v_rw.reward_id, notification_id = v_nid
      where customer_id = r.id and birthday_date = v_bday;
      v_birthdays := v_birthdays + 1;
    end loop;
  end if;

  -- 4. Referrals that never qualified.
  update rg.referrals set status = 'expired', resolved_at = v_now where status = 'pending' and expires_at <= v_now;
  get diagnostics v_ref_expired = row_count;

  -- 5. Data retention.
  delete from rg.ai_chat_messages where created_at < v_now - make_interval(days => coalesce((v_ret ->> 'chat_days')::int, 180));
  get diagnostics v_chat_deleted = row_count;

  return rg.resp(200, jsonb_build_object('run_at', v_now, 'local_date', v_today,
    'stale_visits_closed', v_stale, 'rewards_extended', v_extended, 'rewards_expired', v_expired,
    'birthday_campaigns', v_birthdays, 'referrals_expired', v_ref_expired, 'chat_messages_deleted', v_chat_deleted));
end $$;

-- ---------------------------------------------------------------------
-- JOB: notification outbox (claim -> send in n8n -> mark)
-- ---------------------------------------------------------------------
create or replace function job_claim_notifications(p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  v_now timestamptz := rg.app_now();
  v_limit int := least(coalesce((p ->> 'limit')::int, 25), 100);
  n record;
  v_out jsonb := '[]';
  v_rest jsonb := rg.cfg('restaurant');
  v_skip text;
begin
  for n in select x.*, t.purpose, t.subject, t.body_text, c.full_name, c.status as customer_status,
                  c.unsubscribe_token, c.email_normalized
           from rg.notifications x
           join rg.message_templates t on t.key = x.type
           left join rg.customers c on c.id = x.customer_id
           where x.send_after <= v_now
             and (x.status = 'queued' or (x.status = 'sending' and x.locked_until < v_now))  -- recover crashed sends
           order by x.send_after
           limit v_limit
           for update of x skip locked loop
    -- Consent and status are re-checked at send time (they may have changed since queueing).
    v_skip := case
      when n.channel = 'email' and (n.customer_status is distinct from 'active' or n.email_normalized is null) then 'customer_inactive'
      when n.purpose = 'marketing' and not rg.has_marketing_consent(n.customer_id) then 'no_marketing_consent'
      when n.channel = 'staff' and n.recipient is null then 'no_staff_recipient'
    end;
    if v_skip is not null then
      update rg.notifications set status = 'skipped', skip_reason = v_skip, payload = payload - 'reward_code' where id = n.id;
      continue;
    end if;
    update rg.notifications set status = 'sending', attempts = attempts + 1,
           locked_until = v_now + interval '10 minutes'
    where id = n.id;
    v_out := v_out || jsonb_build_object(
      'notification_id', n.id, 'type', n.type, 'channel', n.channel, 'purpose', n.purpose,
      'recipient', case when n.channel = 'email' then n.email_normalized else n.recipient end,
      'subject_template', n.subject, 'body_template', n.body_text,
      'vars', n.payload || jsonb_build_object(
          'first_name', coalesce(rg.first_name(n.full_name), 'there'),
          'restaurant_name', v_rest ->> 'name',
          'review_url', (v_rest ->> 'frontend_base_url') || '/review.html?token=' || coalesce(n.payload ->> 'review_token',''),
          'referral_url', (v_rest ->> 'frontend_base_url') || '/?ref=' || coalesce(n.payload ->> 'referral_code',''),
          'unsubscribe_url', (v_rest ->> 'frontend_base_url') || '/unsubscribe.html?token=' || coalesce(n.unsubscribe_token,'')));
  end loop;
  return rg.resp(200, jsonb_build_object('claimed', jsonb_array_length(v_out), 'notifications', v_out));
end $$;

create or replace function job_mark_notification(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  n rg.notifications;
  v_status text := p ->> 'status';
begin
  select * into n from rg.notifications where id = (p ->> 'notification_id')::uuid for update;
  if not found then return rg.err(404, 'not_found', 'Unknown notification'); end if;
  if n.status <> 'sending' then return rg.resp(200, jsonb_build_object('unchanged', true, 'status', n.status)); end if;
  if v_status in ('sent','dry_run') then
    -- Reward codes are scrubbed once delivered: the outbox is not a second copy of the codes.
    update rg.notifications set status = v_status, sent_at = rg.app_now(), locked_until = null,
           provider_message_id = p ->> 'provider_message_id', payload = payload - 'reward_code', last_error = null
    where id = n.id;
  elsif v_status = 'failed' then
    if n.attempts >= coalesce((rg.cfg('notifications') ->> 'max_attempts')::int, 5) then
      update rg.notifications set status = 'failed', locked_until = null, last_error = left(p ->> 'error', 1000) where id = n.id;
    else  -- retry with backoff: 5, 20, 45, 80 minutes...
      update rg.notifications set status = 'queued', locked_until = null, last_error = left(p ->> 'error', 1000),
             send_after = rg.app_now() + make_interval(mins => 5 * n.attempts * n.attempts) where id = n.id;
    end if;
  else
    return rg.err(400, 'invalid_status', 'status must be sent, dry_run or failed');
  end if;
  return rg.resp(200, jsonb_build_object('notification_id', n.id, 'status', v_status));
end $$;

-- ---------------------------------------------------------------------
-- JOB: store the POS order id after a successful push to the POS
-- ---------------------------------------------------------------------
create or replace function job_set_pos_ref(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
begin
  update rg.orders set pos_provider = p ->> 'provider', pos_order_id = p ->> 'pos_order_id', updated_at = rg.app_now()
  where id = (p ->> 'order_id')::uuid and pos_order_id is null;
  return rg.resp(200, jsonb_build_object('updated', found));
end $$;

-- ---------------------------------------------------------------------
-- JOB: error logging from the n8n Error workflow
-- ---------------------------------------------------------------------
create or replace function job_log_error(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare v_id bigint;
begin
  insert into rg.automation_errors (workflow_name, node_name, message, execution_id, execution_url)
  values (p ->> 'workflow_name', p ->> 'node_name', left(p ->> 'message', 2000), p ->> 'execution_id', p ->> 'execution_url')
  returning id into v_id;
  perform rg.queue_notification(null, 'staff_alert', 'automation_error:' || v_id,
            jsonb_build_object('table', 'n/a', 'message', 'Automation error in ' || coalesce(p ->> 'workflow_name','?') ||
                               ' / ' || coalesce(p ->> 'node_name','?') || ': ' || left(p ->> 'message', 300),
                               'question', ''), null, 'staff');
  return rg.resp(200, jsonb_build_object('error_id', v_id));
end $$;

-- ---------------------------------------------------------------------
-- GDPR: right to erasure. Keeps anonymous aggregates (orders, points) for reporting.
-- ---------------------------------------------------------------------
create or replace function admin_anonymize_customer(p_customer uuid) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
begin
  update rg.customers set full_name = 'Deleted customer', phone_e164 = null, email_normalized = null,
         date_of_birth = null, referral_code = null, status = 'anonymized', anonymized_at = rg.app_now()
  where id = p_customer;
  delete from rg.customer_devices where customer_id = p_customer;
  update rg.rewards set status = 'cancelled' where customer_id = p_customer and status = 'active';
  update rg.notifications set status = 'skipped', skip_reason = 'anonymized', payload = '{}'
  where customer_id = p_customer and status in ('queued','sending');
  update rg.ai_chat_messages set content = '[deleted]' where customer_id = p_customer;
  update rg.reviews set comment = null where customer_id = p_customer;
  return rg.resp(200, jsonb_build_object('anonymized', p_customer));
end $$;
