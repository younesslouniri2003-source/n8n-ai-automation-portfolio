-- =====================================================================
-- AI Restaurant Growth System: owner dashboard + database roles
-- =====================================================================
set search_path = rg, public, extensions;

-- Returns every KPI of the growth loop for a date range (local dates, inclusive).
create or replace function api_dashboard(p jsonb) returns jsonb
language plpgsql security definer set search_path = rg, public, extensions as $$
declare
  s rg.staff_users := rg.staff_auth(p ->> 'staff_token', 'manager');
  v_from date := coalesce((p ->> 'from')::date, rg.local_today() - 29);
  v_to date := coalesce((p ->> 'to')::date, rg.local_today());
  t0 timestamptz;
  t1 timestamptz;
  v jsonb;
begin
  if s.id is null then return rg.err(401, 'unauthorized', 'Manager token required'); end if;
  t0 := rg.local_day_start(v_from);
  t1 := rg.local_day_start(v_to + 1);

  with
  scans as (select * from rg.qr_scans where scanned_at >= t0 and scanned_at < t1),
  regs as (select * from rg.customers where registered_at >= t0 and registered_at < t1),
  rw as (select * from rg.rewards where issued_at >= t0 and issued_at < t1),
  red as (select rr.*, r.type, r.extensions_used from rg.reward_redemptions rr join rg.rewards r on r.id = rr.reward_id
          where rr.redeemed_at >= t0 and rr.redeemed_at < t1),
  cv as (select v.*, row_number() over (partition by v.customer_id order by v.completed_at) as nth
         from rg.visits v where v.status = 'completed' and v.customer_id is not null),
  cv_range as (select * from cv where completed_at >= t0 and completed_at < t1),
  all_visits as (select * from rg.visits where status = 'completed' and completed_at >= t0 and completed_at < t1),
  per_cust as (select customer_id, count(*) n from cv group by 1),
  refs as (select * from rg.referrals where created_at >= t0 and created_at < t1),
  bd as (select b.*, r.status as reward_status from rg.birthday_campaigns b left join rg.rewards r on r.id = b.reward_id
         where b.created_at >= t0 and b.created_at < t1),
  chats as (select * from rg.ai_chat_messages where created_at >= t0 and created_at < t1)
  select jsonb_build_object(
    'range', jsonb_build_object('from', v_from, 'to', v_to, 'timezone', rg.tz()),
    'acquisition', jsonb_build_object(
      'qr_scans', (select count(*) from scans),
      'opt_in_yes', (select count(*) from scans where opt_in_choice = 'yes'),
      'opt_in_no', (select count(*) from scans where opt_in_choice = 'no'),
      'new_registrations', (select count(*) from regs),
      'registration_conversion_pct', (select round(100.0 * count(*) filter (where registered_customer_id is not null) / nullif(count(*),0), 1) from scans),
      'registrations_via_referral', (select count(*) from regs where source = 'referral'),
      'total_registered_customers', (select count(*) from rg.customers where status = 'active')),
    'rewards', jsonb_build_object(
      'issued_by_type', coalesce((select jsonb_object_agg(type, n) from (select type, count(*) n from rw group by 1) x), '{}'),
      'redeemed_by_type', coalesce((select jsonb_object_agg(type, n) from (select type, count(*) n from red group by 1) x), '{}'),
      'welcome_redemption_rate_pct', (select round(100.0 * count(*) filter (where status = 'redeemed') / nullif(count(*),0), 1)
                                       from rw where type = 'welcome'),
      'welcome_extended', (select count(*) from rw where type = 'welcome' and extensions_used > 0),
      'welcome_recovered_after_extension', (select count(*) from red where type = 'welcome' and extensions_used > 0)),
    'retention', jsonb_build_object(
      'completed_visits', (select count(*) from all_visits),
      'member_visits', (select count(*) from cv_range),
      'returning_member_visits', (select count(*) from cv_range where nth > 1),
      'repeat_customer_rate_pct', (select round(100.0 * count(*) filter (where n >= 2) / nullif(count(*),0), 1) from per_cust),
      'avg_visits_per_member', (select round(avg(n), 2) from per_cust)),
    'revenue', jsonb_build_object(
      'total_cents', (select coalesce(sum(total_cents),0) from all_visits),
      'members_cents', (select coalesce(sum(total_cents),0) from cv_range),
      'returning_members_cents', (select coalesce(sum(total_cents),0) from cv_range where nth > 1),
      'referred_customers_cents', (select coalesce(sum(v.total_cents),0) from cv_range v
                                   join rg.customers c on c.id = v.customer_id where c.source = 'referral')),
    'birthday', jsonb_build_object(
      'campaigns', (select count(*) from bd),
      'messages_delivered', (select count(*) from bd join rg.notifications n on n.id = bd.notification_id
                              where n.status in ('sent','dry_run')),
      'rewards_redeemed', (select count(*) from bd where reward_status = 'redeemed')),
    'referrals', jsonb_build_object(
      'created', (select count(*) from refs where status <> 'rejected'),
      'rewarded', (select count(*) from refs where status = 'rewarded'),
      'rejected', coalesce((select jsonb_object_agg(rejection_reason, n) from
                   (select rejection_reason, count(*) n from refs where status = 'rejected' group by 1) x), '{}'),
      'conversion_pct', (select round(100.0 * count(*) filter (where status = 'rewarded') / nullif(count(*) filter (where status <> 'rejected'),0), 1) from refs),
      'discounts_granted', (select count(*) from rw where type = 'referral_discount'),
      'discounts_redeemed', (select count(*) from red where type = 'referral_discount')),
    'loyalty', jsonb_build_object(
      'points_awarded', (select coalesce(sum(points),0) from rg.loyalty_transactions where created_at >= t0 and created_at < t1),
      'members_by_tier', coalesce((select jsonb_object_agg(tier, n) from (select tier, count(*) n from rg.v_customer_loyalty
                                   l join rg.customers c on c.id = l.customer_id where c.status = 'active' group by 1) x), '{}')),
    'menu', jsonb_build_object(
      'top_items', coalesce((select jsonb_agg(x) from (
         select oi.name_snapshot as name, sum(oi.quantity) as quantity, sum(oi.line_total_cents) as revenue_cents
         from rg.order_items oi join rg.orders o on o.id = oi.order_id
         where o.status <> 'cancelled' and o.created_at >= t0 and o.created_at < t1
         group by 1 order by 2 desc limit 10) x), '[]')),
    'ai_assistant', jsonb_build_object(
      'questions', (select count(*) from chats where role = 'user'),
      'sessions', (select count(distinct session_id) from chats),
      'escalated_to_staff', (select count(*) from chats where role = 'assistant' and escalated),
      'top_topics', coalesce((select jsonb_object_agg(topic, n) from (
         select unnest(topics) topic, count(*) n from chats where role = 'assistant' group by 1 order by 2 desc limit 8) x), '{}'),
      'recent_questions', coalesce((select jsonb_agg(content) from (
         select content from chats where role = 'user' order by id desc limit 10) x), '[]')),
    'reviews', jsonb_build_object(
      'count', (select count(*) from rg.reviews where created_at >= t0 and created_at < t1),
      'avg_rating', (select round(avg(rating), 2) from rg.reviews where created_at >= t0 and created_at < t1),
      'requests_sent', (select count(*) from rg.notifications where type = 'review_request' and status in ('sent','dry_run')
                        and sent_at >= t0 and sent_at < t1)),
    'notifications', coalesce((select jsonb_object_agg(type || ':' || status, n) from (
         select type, status, count(*) n from rg.notifications where created_at >= t0 and created_at < t1 group by 1,2) x), '{}'),
    'automation_errors', (select count(*) from rg.automation_errors where created_at >= t0 and created_at < t1)
  ) into v;
  return rg.resp(200, v);
end $$;

-- ---------------------------------------------------------------------
-- Least privilege: n8n connects as rg_n8n and can ONLY call functions.
-- It cannot SELECT customer tables directly.
--   alter role rg_n8n with login password '<strong password>';
-- ---------------------------------------------------------------------
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'rg_n8n') then
    create role rg_n8n nologin;
  end if;
end $$;

revoke all on all tables in schema rg from public;
revoke all on all functions in schema rg from public;
grant usage on schema rg to rg_n8n;
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'rg' and (p.proname like 'api\_%' or p.proname like 'job\_%') loop
    execute format('grant execute on function %s to rg_n8n', f.sig);
  end loop;
end $$;
