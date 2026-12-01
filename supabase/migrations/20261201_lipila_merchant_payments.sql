-- Lipila "Pay balance" for shops, K50 joining payment, 7-day hide rule.
-- Builds on deli_merchant_bill / deli_merchant_payments / deli_staff_merchant_payment.

-- 1. Shops: joining-fee exemption (founding Mumbwa pilot shops)
alter table public.deli_merchants add column if not exists joining_exempt boolean not null default false;
-- Every shop that existed before this change is a founding pilot shop.
update public.deli_merchants set joining_exempt = true where created_at < '2026-12-02'::timestamptz;

-- 2. Payments: what was paid (fees or joining) and how (by hand or Lipila)
alter table public.deli_merchant_payments add column if not exists kind text not null default 'fees';
alter table public.deli_merchant_payments add column if not exists method text not null default 'manual';
alter table public.deli_merchant_payments add column if not exists lipila_ref text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'deli_merchant_payments_kind_chk') then
    alter table public.deli_merchant_payments add constraint deli_merchant_payments_kind_chk check (kind in ('fees','joining'));
    alter table public.deli_merchant_payments add constraint deli_merchant_payments_method_chk check (method in ('manual','lipila'));
  end if;
end $$;
create unique index if not exists deli_merchant_payments_lipila_uq on public.deli_merchant_payments (lipila_ref, kind) where lipila_ref is not null;

-- 3. Lipila payment requests (service role only; no policies)
create table if not exists public.deli_lipila_requests (
  id uuid primary key default gen_random_uuid(),
  reference_id text not null unique,
  operator_id uuid not null,
  merchant_id uuid not null references public.deli_merchants(id),
  amount numeric not null,
  phone text not null,
  status text not null default 'pending' check (status in ('pending','successful','failed')),
  lipila_identifier text,
  message text,
  raw jsonb,
  applied boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.deli_lipila_requests enable row level security;
create index if not exists deli_lipila_requests_merchant_idx on public.deli_lipila_requests (merchant_id, created_at desc);

-- 4. Settings: K3 per delivered order, hide after 7 days unpaid (5 days to pay + 2 days warning), K50 joining
insert into public.deli_settings (operator_id, key, value)
select o.id, s.key, s.value from public.deli_operators o
cross join (values ('merchant_fee','3'), ('merchant_due_days','5'), ('merchant_grace_days','2'), ('merchant_joining_fee','50')) s(key, value)
on conflict (operator_id, key) do update set value = excluded.value;

-- 5. Bill: adds joining fee, keeps the existing fields
create or replace function public.deli_merchant_bill(p_id uuid)
 returns json language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  m public.deli_merchants; v_due int; v_grace int; v_fees numeric; v_paid numeric; v_dueamt numeric; v_hideamt numeric; v_n int;
  v_jfee numeric; v_jpaid numeric; v_jdue numeric; v_owed numeric; v_oldest timestamptz;
begin
  select * into m from public.deli_merchants where id = p_id;
  if not found then return null; end if;
  v_due := coalesce(nullif(public.deli_setting(m.operator_id, 'merchant_due_days'), '')::int, 5);
  v_grace := coalesce(nullif(public.deli_setting(m.operator_id, 'merchant_grace_days'), '')::int, 2);
  v_jfee := coalesce(nullif(public.deli_setting(m.operator_id, 'merchant_joining_fee'), '')::numeric, 50);
  select coalesce(sum(merchant_fee), 0), count(*) into v_fees, v_n from public.deli_orders where merchant_id = p_id and status = 'delivered' and merchant_fee is not null;
  select coalesce(sum(amount), 0) into v_paid from public.deli_merchant_payments where merchant_id = p_id and not voided and kind = 'fees';
  select coalesce(sum(amount), 0) into v_jpaid from public.deli_merchant_payments where merchant_id = p_id and not voided and kind = 'joining';
  v_jdue := case when m.joining_exempt then 0 else greatest(0, v_jfee - v_jpaid) end;
  select coalesce(sum(merchant_fee), 0) into v_dueamt from public.deli_orders
    where merchant_id = p_id and status = 'delivered' and merchant_fee is not null and delivered_at < now() - make_interval(days => v_due);
  select coalesce(sum(merchant_fee), 0) into v_hideamt from public.deli_orders
    where merchant_id = p_id and status = 'delivered' and merchant_fee is not null and delivered_at < now() - make_interval(days => v_due + v_grace);
  v_owed := greatest(0, v_fees - v_paid);
  -- Oldest delivered order whose fee is still unpaid (payments cover the oldest fees first)
  if v_owed > 0 then
    select x.delivered_at into v_oldest from (
      select delivered_at, sum(merchant_fee) over (order by delivered_at, id) as running
        from public.deli_orders where merchant_id = p_id and status = 'delivered' and merchant_fee is not null) x
     where x.running > v_paid order by x.delivered_at limit 1;
  end if;
  return json_build_object(
    'orders', v_n, 'fees', v_fees, 'paid', v_paid, 'owed', v_owed,
    'overdue', greatest(0, v_dueamt - v_paid),
    'hidden', (v_hideamt - v_paid) > 0 or v_jdue > 0,
    'hidden_fees', (v_hideamt - v_paid) > 0,
    'hide_at', case when v_oldest is null then null else v_oldest + make_interval(days => v_due + v_grace) end,
    'joining_fee', v_jfee, 'joining_due', v_jdue, 'joining_exempt', m.joining_exempt,
    'balance', v_owed + v_jdue,
    'due_days', v_due, 'grace_days', v_grace,
    'rate', coalesce(nullif(public.deli_setting(m.operator_id, 'merchant_fee'), '')::numeric, 3));
end $function$;

-- 6. One place that records a payment: joining fee first, then fees
create or replace function public.deli_apply_merchant_payment(p_merchant uuid, p_amount numeric, p_method text, p_ref text, p_note text)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare v_op uuid; b json; v_j numeric; v_rest numeric;
begin
  select operator_id into v_op from public.deli_merchants where id = p_merchant for update;
  if v_op is null then raise exception 'Shop not found'; end if;
  b := public.deli_merchant_bill(p_merchant);
  v_j := least(p_amount, (b->>'joining_due')::numeric);
  v_rest := p_amount - v_j;
  if v_j > 0 then
    insert into public.deli_merchant_payments (operator_id, merchant_id, amount, note, kind, method, lipila_ref)
    values (v_op, p_merchant, v_j, coalesce(nullif(trim(coalesce(p_note,'')),''), 'Joining payment'), 'joining', p_method, p_ref);
  end if;
  if v_rest > 0 then
    insert into public.deli_merchant_payments (operator_id, merchant_id, amount, note, kind, method, lipila_ref)
    values (v_op, p_merchant, v_rest, nullif(trim(coalesce(p_note,'')),''), 'fees', p_method, p_ref);
  end if;
  return json_build_object('joining', v_j, 'fees', v_rest);
end $function$;
revoke all on function public.deli_apply_merchant_payment(uuid, numeric, text, text, text) from public, anon, authenticated;
grant execute on function public.deli_apply_merchant_payment(uuid, numeric, text, text, text) to service_role;

-- 7. Staff record by hand (now also covers the joining payment)
create or replace function public.deli_staff_merchant_payment(p_merchant uuid, p_amount numeric, p_note text)
 returns boolean language plpgsql security definer set search_path to 'public'
as $function$
declare v_op uuid; v_bal numeric;
begin
  select operator_id into v_op from public.deli_merchants where id = p_merchant;
  if v_op is null or not coalesce(public.deli_staff_op(v_op), false) then raise exception 'Not allowed'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Enter an amount'; end if;
  v_bal := (public.deli_merchant_bill(p_merchant) ->> 'balance')::numeric;
  if p_amount > v_bal then raise exception 'That is more than the shop owes (K%)', v_bal; end if;
  perform public.deli_apply_merchant_payment(p_merchant, p_amount, 'manual', null, p_note);
  return true;
end $function$;

-- 8. Staff: switch the joining-fee exemption on or off
create or replace function public.deli_staff_set_merchant_exempt(p_merchant uuid, p_exempt boolean)
 returns boolean language plpgsql security definer set search_path to 'public'
as $function$
declare v_op uuid;
begin
  select operator_id into v_op from public.deli_merchants where id = p_merchant;
  if v_op is null or not coalesce(public.deli_staff_op(v_op), false) then raise exception 'Not allowed'; end if;
  update public.deli_merchants set joining_exempt = coalesce(p_exempt, false), updated_at = now() where id = p_merchant;
  return true;
end $function$;
revoke all on function public.deli_staff_set_merchant_exempt(uuid, boolean) from public, anon;
grant execute on function public.deli_staff_set_merchant_exempt(uuid, boolean) to authenticated, service_role;

-- 9. Staff bills list: show kind and method of each payment
create or replace function public.deli_staff_merchant_bills(p_op uuid)
 returns json language plpgsql stable security definer set search_path to 'public'
as $function$
begin
  if not coalesce(public.deli_staff_op(p_op), false) then raise exception 'Not allowed'; end if;
  return coalesce((select json_agg(json_build_object('id', m.id, 'bill', public.deli_merchant_bill(m.id),
      'payments', coalesce((select json_agg(json_build_object('id', p.id, 'amount', p.amount, 'note', p.note, 'voided', p.voided, 'created_at', p.created_at,
                                                              'kind', p.kind, 'method', p.method, 'ref', p.lipila_ref) order by p.created_at desc)
                              from (select * from public.deli_merchant_payments x where x.merchant_id = m.id order by x.created_at desc limit 8) p), '[]'::json)))
    from public.deli_merchants m where m.operator_id = p_op), '[]'::json);
end $function$;

-- 10. Lipila: start a request (called by the edge function with the service key)
create or replace function public.deli_lipila_start(p_token text, p_phone text)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare v_id uuid := public.deli_merchant_from_token(p_token); m public.deli_merchants; b json; v_amt numeric; v_d text; r public.deli_lipila_requests;
begin
  if v_id is null then raise exception 'Please sign in again'; end if;
  select * into m from public.deli_merchants where id = v_id for update;
  v_d := right(regexp_replace(coalesce(nullif(trim(p_phone),''), m.pay_number, m.phone, ''), '\D', '', 'g'), 9);
  if v_d !~ '^[79][0-9]{8}$' then raise exception 'Please enter a valid mobile money number, e.g. 0977123456'; end if;
  select * into r from public.deli_lipila_requests where merchant_id = v_id and status = 'pending' and created_at > now() - interval '3 minutes' order by created_at desc limit 1;
  if found then raise exception 'A payment request was just sent. Check your phone, or wait a few minutes and try again.'; end if;
  b := public.deli_merchant_bill(v_id);
  v_amt := ceil((b->>'balance')::numeric);
  if v_amt < 1 then raise exception 'You have nothing to pay right now'; end if;
  insert into public.deli_lipila_requests (reference_id, operator_id, merchant_id, amount, phone)
  values ('UD-' || replace(gen_random_uuid()::text, '-', ''), m.operator_id, v_id, v_amt, '260' || v_d)
  returning * into r;
  return json_build_object('reference', r.reference_id, 'amount', r.amount, 'phone', r.phone, 'shop', m.name,
                           'joining', (b->>'joining_due')::numeric > 0);
end $function$;
revoke all on function public.deli_lipila_start(text, text) from public, anon, authenticated;
grant execute on function public.deli_lipila_start(text, text) to service_role;

-- 11. Lipila: store a confirmed status (from Lipila's own status check, never the callback body alone)
create or replace function public.deli_lipila_update(p_ref text, p_status text, p_identifier text, p_amount numeric, p_message text, p_raw jsonb)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare r public.deli_lipila_requests; v_st text := lower(coalesce(p_status, '')); v_amt numeric;
begin
  select * into r from public.deli_lipila_requests where reference_id = p_ref for update;
  if not found then return json_build_object('status', 'unknown'); end if;
  if r.status <> 'pending' then return json_build_object('status', r.status, 'amount', r.amount); end if;
  v_st := case when v_st in ('successful','success') then 'successful' when v_st = 'failed' then 'failed' else 'pending' end;
  update public.deli_lipila_requests set status = v_st, lipila_identifier = coalesce(p_identifier, lipila_identifier),
         message = coalesce(p_message, message), raw = coalesce(p_raw, raw), updated_at = now()
   where id = r.id;
  if v_st = 'successful' and not r.applied then
    v_amt := coalesce(p_amount, r.amount);
    perform public.deli_apply_merchant_payment(r.merchant_id, v_amt, 'lipila', r.reference_id, 'Lipila ' || coalesce(p_identifier, r.reference_id));
    update public.deli_lipila_requests set applied = true, amount = v_amt where id = r.id;
  end if;
  return json_build_object('status', v_st, 'amount', r.amount);
end $function$;
revoke all on function public.deli_lipila_update(text, text, text, numeric, text, jsonb) from public, anon, authenticated;
grant execute on function public.deli_lipila_update(text, text, text, numeric, text, jsonb) to service_role;

-- 12. Lipila: requests still waiting (for the edge function's status re-checks)
create or replace function public.deli_lipila_pending(p_token text)
 returns json language sql security definer set search_path to 'public'
as $function$
  select coalesce(json_agg(json_build_object('reference', r.reference_id, 'created_at', r.created_at)), '[]'::json)
    from public.deli_lipila_requests r
   where r.status = 'pending' and r.created_at > now() - interval '1 day'
     and (p_token is null or r.merchant_id = public.deli_merchant_from_token(p_token))
$function$;
revoke all on function public.deli_lipila_pending(text) from public, anon, authenticated;
grant execute on function public.deli_lipila_pending(text) to service_role;

-- 13. Merchant page data: add the latest Lipila request
create or replace function public.deli_merchant_data(p_token text)
 returns json language plpgsql security definer set search_path to 'public'
as $function$
declare v_id uuid := public.deli_merchant_from_token(p_token); m public.deli_merchants;
begin
  if v_id is null then return json_build_object('error', 'session'); end if;
  select * into m from public.deli_merchants where id = v_id;
  return json_build_object(
    'me', json_build_object('name', m.name, 'category', m.category, 'is_open', m.is_open, 'address', m.address, 'description', m.description, 'phone', m.phone,
        'pay_number', m.pay_number, 'pay_network', m.pay_network),
    'bill', public.deli_merchant_bill(v_id),
    'lipila', (select json_build_object('reference', r.reference_id, 'status', r.status, 'amount', r.amount, 'phone', r.phone, 'created_at', r.created_at)
                 from public.deli_lipila_requests r where r.merchant_id = v_id and r.created_at > now() - interval '1 day' order by r.created_at desc limit 1),
    'pay_to', json_build_object('mtn', public.deli_setting(m.operator_id, 'pay_to_mtn'), 'airtel', public.deli_setting(m.operator_id, 'pay_to_airtel'), 'zamtel', public.deli_setting(m.operator_id, 'pay_to_zamtel')),
    'items', coalesce((select json_agg(json_build_object('id', i.id, 'name', i.name, 'description', i.description, 'price', i.price, 'available', i.available) order by i.name)
                       from public.deli_items i where i.merchant_id = v_id), '[]'::json),
    'orders', coalesce((select json_agg(x order by x.created_at desc) from (
        select o.id, o.code, o.items, o.items_total, o.merchant_fee, o.merchant_status, o.status, o.details, o.created_at,
               (o.shop_paid_at is not null) as shop_paid, o.customer_name, o.customer_phone,
               (select json_build_object('name', r.name, 'plate', r.plate) from public.deli_riders r where r.id = o.rider_id) as rider
          from public.deli_orders o where o.merchant_id = v_id
           and ((o.merchant_status in ('pending','accepted','ready') and o.status not in ('cancelled','delivered','picked_up','on_the_way'))
                or o.created_at > now() - interval '2 days')
         order by o.created_at desc limit 40) x), '[]'::json));
end $function$;
