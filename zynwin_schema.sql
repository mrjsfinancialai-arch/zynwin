-- ============================================================================
--  Joker's Abstract Wins (Zynwin) — DATABASE REBUILD SCRIPT
-- ============================================================================
--  WHAT THIS IS
--  ------------
--  The app's original Supabase project is gone. This script rebuilds, inside
--  a brand-new EMPTY Supabase project, every database table, rule and helper
--  function the app expects to find. It was reconstructed by reading the
--  app's own code (live.js), so the names below match the app exactly.
--
--  HOW TO RUN IT
--  -------------
--  1. Open your new Supabase project -> SQL Editor -> New query.
--  2. Paste this ENTIRE file in and press Run.
--  3. It is safe to run more than once (it skips or replaces things that
--     already exist instead of erroring).
--
--  WHAT THIS SCRIPT DOES *NOT* DO (these live outside the database)
--  ----------------------------------------------------------------
--  a) Two "Edge Functions" the app calls are NOT created by this script,
--     because they are small server programs, not database objects:
--       - "pow-challenge" : the anti-bot security check used when someone
--         creates an account or requests a magic sign-in link. WITHOUT it,
--         "Create account" and "Email me a magic link" will fail with
--         "Security check unavailable". Password sign-in, password reset
--         and everything else in this script still work.
--       - "cpx-wall-url"   : hands the app the CPX Research survey-wall
--         address. WITHOUT it, the Surveys tab shows "Surveys could not
--         load right now."
--     Both need to be deployed separately (Supabase Dashboard -> Edge
--     Functions) with the secrets from the old setup. This script makes the
--     database fully ready for them.
--  b) Email link settings: in the Supabase Dashboard go to
--     Authentication -> URL Configuration and make sure the Redirect URLs
--     list includes your site address:
--         https://mrjsfinancialai-arch.github.io/zynwin/
--     Confirmation, magic-link and password-reset emails send people back
--     to that address; if it is not on the list, the links will not work.
--  c) The old project also had an "Auth Hook" that double-checked the
--     anti-bot proof before an account was created. That is a Dashboard
--     setting (Authentication -> Hooks), not something SQL can switch on.
--     An optional, commented-out starter hook is at the very bottom of
--     this file. You do NOT need it for the app to work.
--
--  MONEY RULES BAKED IN (from the app's own text and behaviour)
--  ------------------------------------------------------------
--  - 100 $WON = $1.00. Cash out from 500 $WON ($5) for gift cards,
--    from 1,000 $WON ($10) for PayPal.
--  - New survey earnings sit "Pending" for 14 days, then become Available.
--    (The app works that out from each ledger row's available_at date.)
--  - Cash-outs are only allowed up to the partner cash actually received
--    and recorded by the owner (the app's admin screen says exactly this).
-- ============================================================================


-- ============================================================================
--  SECTION 1 — THE FOUR TABLES THE APP READS AND WRITES
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1A. profiles — one row per member.
-- The app itself creates this row right after sign-up, when the member
-- confirms their date of birth (the "One last step" screen). It stores the
-- birth date, when they confirmed they are 18+, when they agreed to the
-- Terms/data-sharing (needed before surveys unlock), and whether this
-- member is YOU (the owner/admin). Email addresses are NOT stored here —
-- they live in Supabase's built-in auth user list.
-- ----------------------------------------------------------------------------
create table if not exists public.profiles (
  id               uuid primary key references auth.users (id) on delete cascade,
  date_of_birth    date not null,
  age_confirmed_at timestamptz,
  consent_at       timestamptz,
  is_admin         boolean not null default false,
  created_at       timestamptz not null default now()
);
-- If you re-run this script, make sure any missing column gets added:
alter table public.profiles add column if not exists date_of_birth    date;
alter table public.profiles add column if not exists age_confirmed_at timestamptz;
alter table public.profiles add column if not exists consent_at       timestamptz;
alter table public.profiles add column if not exists is_admin         boolean not null default false;
alter table public.profiles add column if not exists created_at       timestamptz not null default now();

-- ----------------------------------------------------------------------------
-- 1B. balances — each member's $WON totals: how much is Available to cash
-- out and how much is still Pending (inside the 14-day hold).
-- Members can look at their own balance but can NEVER change it directly —
-- only the helper functions in Section 3 move money, so nobody can edit
-- their own balance from the browser.
-- ----------------------------------------------------------------------------
create table if not exists public.balances (
  user_id       uuid primary key references auth.users (id) on delete cascade,
  available_won integer not null default 0,
  pending_won   integer not null default 0,
  updated_at    timestamptz not null default now()
);
alter table public.balances add column if not exists available_won integer not null default 0;
alter table public.balances add column if not exists pending_won   integer not null default 0;
alter table public.balances add column if not exists updated_at    timestamptz not null default now();

-- ----------------------------------------------------------------------------
-- 1C. ledger — the member's activity history: every credit and debit.
--   delta_won      : +points earned, -points cashed out (in $WON).
--   type           : 'offer' (survey), 'referral', 'bonus', 'payout',
--                    'payout_refund', 'reversal' (partner took a survey back).
--   source         : who it came from, e.g. 'cpx' for CPX Research surveys.
--   status         : 'available', 'pending' or 'reversed'. (The app mainly
--                    checks for 'reversed'; "pending" on screen is worked
--                    out from available_at being in the future.)
--   available_at   : when a pending credit unlocks (credit time + 14 days).
--   partner_txn_id : the partner's own transaction id, so the same survey
--                    can never be credited twice.
-- There are deliberately NO check constraints on type/status: the survey
-- postback writer (server-side, not part of this script) may use values
-- we cannot see from the app code, and a constraint could make it fail.
-- ----------------------------------------------------------------------------
create table if not exists public.ledger (
  id             bigint generated always as identity primary key,
  user_id        uuid not null references auth.users (id) on delete cascade,
  delta_won      integer not null,
  type           text not null,
  source         text,
  status         text not null default 'available',
  available_at   timestamptz not null default now(),
  partner_txn_id text,
  created_at     timestamptz not null default now()
);
alter table public.ledger add column if not exists user_id        uuid;
alter table public.ledger add column if not exists delta_won      integer;
alter table public.ledger add column if not exists type           text;
alter table public.ledger add column if not exists source         text;
alter table public.ledger add column if not exists status         text not null default 'available';
alter table public.ledger add column if not exists available_at   timestamptz not null default now();
alter table public.ledger add column if not exists partner_txn_id text;
alter table public.ledger add column if not exists created_at     timestamptz not null default now();

-- Fast lookups of one member's history, newest first (what the app asks for):
create index if not exists ledger_user_created_idx
  on public.ledger (user_id, created_at desc);
-- The same partner transaction can only ever be credited once:
create unique index if not exists ledger_partner_txn_uidx
  on public.ledger (source, partner_txn_id)
  where partner_txn_id is not null;

-- ----------------------------------------------------------------------------
-- 1D. payout_requests — cash-out requests.
--   amount_won   : how many $WON the member wants to cash out.
--   method       : 'gift_card' or 'paypal' (the only two the app offers).
--   status       : 'requested' -> 'approved' -> 'paid', or 'rejected'
--                  (rejected means the $WON were refunded to the member).
--   provider_ref : the reference of the real-world payment (e.g. a gift
--                  card order id), typed in by the owner when marking paid.
-- The id MUST be a plain number: the app prints it straight into its
-- button code, so a text/uuid id would break the admin screen.
-- ----------------------------------------------------------------------------
create table if not exists public.payout_requests (
  id           bigint generated always as identity primary key,
  user_id      uuid not null references auth.users (id) on delete cascade,
  amount_won   integer not null check (amount_won > 0),
  method       text not null check (method in ('gift_card', 'paypal')),
  status       text not null default 'requested'
               check (status in ('requested', 'approved', 'paid', 'rejected')),
  provider_ref text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
alter table public.payout_requests add column if not exists user_id      uuid;
alter table public.payout_requests add column if not exists amount_won   integer;
alter table public.payout_requests add column if not exists method       text;
alter table public.payout_requests add column if not exists status       text not null default 'requested';
alter table public.payout_requests add column if not exists provider_ref text;
alter table public.payout_requests add column if not exists created_at   timestamptz not null default now();
alter table public.payout_requests add column if not exists updated_at   timestamptz not null default now();

create index if not exists payout_requests_user_created_idx
  on public.payout_requests (user_id, created_at desc);
create index if not exists payout_requests_status_idx
  on public.payout_requests (status);

-- ----------------------------------------------------------------------------
-- 1E. partner_receipts — the owner's private money-in notebook.
-- Every time CPX actually pays the owner, the owner records it here (via
-- the admin screen). Cash-outs across the whole site can never exceed the
-- total recorded here — that is the app's core promise: "We only pay
-- cash-outs from money partners have actually sent us."
-- The app never reads this table directly, only through the admin helper
-- functions in Section 3, so the table's exact shape is our choice.
-- ----------------------------------------------------------------------------
create table if not exists public.partner_receipts (
  id         bigint generated always as identity primary key,
  partner    text not null,
  usd        numeric(12, 2) not null check (usd > 0),
  note       text,
  created_by uuid references auth.users (id),
  created_at timestamptz not null default now()
);
alter table public.partner_receipts add column if not exists partner    text;
alter table public.partner_receipts add column if not exists usd        numeric(12, 2);
alter table public.partner_receipts add column if not exists note       text;
alter table public.partner_receipts add column if not exists created_by uuid;
alter table public.partner_receipts add column if not exists created_at timestamptz not null default now();


-- ============================================================================
--  SECTION 2 — PRIVACY RULES (Row Level Security)
--  Every member can only ever see their OWN rows. Nothing is public.
--  Members cannot edit balances, ledger or payouts directly at all —
--  those change only inside the checked helper functions in Section 3.
-- ============================================================================
alter table public.profiles        enable row level security;
alter table public.balances        enable row level security;
alter table public.ledger          enable row level security;
alter table public.payout_requests enable row level security;
alter table public.partner_receipts enable row level security;

-- profiles: see your own row, create your own row (the sign-up step).
-- There is deliberately NO "update your own profile" rule: the consent
-- stamp is set by the give_consent() function below, and is_admin must
-- never be changeable from the browser (otherwise anyone could make
-- themselves the owner). Admin flags are set only from this SQL editor.
drop policy if exists "profiles_select_own" on public.profiles;
create policy "profiles_select_own" on public.profiles
  for select to authenticated
  using (id = auth.uid());

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles
  for insert to authenticated
  with check (id = auth.uid());

-- balances / ledger / payout_requests: read-only, your own rows only.
-- (This is also why the app can ask for "my balance" without saying whose:
--  the database only ever shows the signed-in member their own row.)
drop policy if exists "balances_select_own" on public.balances;
create policy "balances_select_own" on public.balances
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists "ledger_select_own" on public.ledger;
create policy "ledger_select_own" on public.ledger
  for select to authenticated
  using (user_id = auth.uid());

drop policy if exists "payout_requests_select_own" on public.payout_requests;
create policy "payout_requests_select_own" on public.payout_requests
  for select to authenticated
  using (user_id = auth.uid());

-- partner_receipts: NO member rules at all. Completely locked down;
-- only the owner-only functions in Section 3 can touch it.

-- Permissions the signed-in app needs (Supabase roles):
grant usage on schema public to authenticated;
grant select, insert on public.profiles to authenticated;
grant select on public.balances, public.ledger, public.payout_requests to authenticated;


-- ============================================================================
--  SECTION 3 — THE HELPER FUNCTIONS THE APP CALLS (RPC)
--  These run with "security definer" powers (they act as the database
--  owner, stepping around the read-only rules above) — but each one
--  checks carefully WHO is calling before doing anything.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 3A. Give a brand-new member an empty balance the moment their profile
-- is created, so their balance row always exists.
-- NOTE: there is deliberately NO trigger that creates the profile itself
-- when an account is made — the app creates the profile row itself after
-- the date-of-birth step, and an automatic one would collide with it.
-- ----------------------------------------------------------------------------
create or replace function public.handle_new_profile()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.balances (user_id) values (new.id)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_profile_created on public.profiles;
create trigger on_profile_created
  after insert on public.profiles
  for each row execute function public.handle_new_profile();

-- ----------------------------------------------------------------------------
-- 3B. is_admin_user() — "is the person calling right now the owner?"
-- Used as the gate inside every owner-only function below.
-- ----------------------------------------------------------------------------
create or replace function public.is_admin_user()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select is_admin from public.profiles where id = auth.uid()),
    false
  );
$$;

-- ----------------------------------------------------------------------------
-- 3C. give_consent() — the app calls this when a member ticks the consent
-- box on the Surveys tab. It stamps profiles.consent_at (first time only;
-- the original agreement time is kept). No arguments.
-- ----------------------------------------------------------------------------
create or replace function public.give_consent()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Not signed in';
  end if;
  update public.profiles
     set consent_at = coalesce(consent_at, now())
   where id = auth.uid();
end;
$$;

-- ----------------------------------------------------------------------------
-- 3D. request_payout(p_amount_won, p_method) — a member cashes out.
-- Called by the app as: request_payout { p_amount_won, p_method }.
-- Checks, in order:
--   1. signed in, sensible amount, known method;
--   2. the minimum for the method ($5 gift card / $10 PayPal, in $WON);
--   3. the member's email is verified (the app's cash-out page says
--      "Requires a verified email");
--   4. the member actually has that much Available $WON;
--   5. the site has the cash: total recorded partner receipts minus all
--      money already requested/approved/paid must cover this request.
-- Then it takes the $WON off the member's Available balance, files the
-- request as 'requested', and writes the matching "Cash-out" line into
-- the member's history. Returns the new request's id number.
-- ----------------------------------------------------------------------------
create or replace function public.request_payout(p_amount_won integer, p_method text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid             uuid := auth.uid();
  v_min             integer;
  v_email_confirmed timestamptz;
  v_available       integer;
  v_receipts        numeric;
  v_committed       numeric;
  v_id              bigint;
begin
  if v_uid is null then
    raise exception 'Not signed in';
  end if;
  if p_amount_won is null or p_amount_won <= 0 then
    raise exception 'Enter an amount';
  end if;
  if p_method not in ('gift_card', 'paypal') then
    raise exception 'Unknown cash-out method';
  end if;

  v_min := case when p_method = 'paypal' then 1000 else 500 end;
  if p_amount_won < v_min then
    raise exception 'Minimum cash-out is % $WON for this method', v_min;
  end if;

  select email_confirmed_at into v_email_confirmed
    from auth.users where id = v_uid;
  if v_email_confirmed is null then
    raise exception 'Please verify your email before cashing out';
  end if;

  -- Make sure a balance row exists, then lock it while we check + deduct.
  insert into public.balances (user_id) values (v_uid)
  on conflict (user_id) do nothing;

  select available_won into v_available
    from public.balances where user_id = v_uid
    for update;
  if coalesce(v_available, 0) < p_amount_won then
    raise exception 'Not enough Available $WON';
  end if;

  -- Site-wide cash check: never promise money the partners haven't sent.
  select coalesce(sum(usd), 0) into v_receipts
    from public.partner_receipts;
  select coalesce(sum(amount_won), 0) / 100.0 into v_committed
    from public.payout_requests
   where status in ('requested', 'approved', 'paid');
  if v_receipts - v_committed < p_amount_won / 100.0 then
    raise exception 'Payout processing — funds are arriving from partners. Your balance is safe; please try again soon.';
  end if;

  update public.balances
     set available_won = available_won - p_amount_won,
         updated_at = now()
   where user_id = v_uid;

  insert into public.payout_requests (user_id, amount_won, method)
  values (v_uid, p_amount_won, p_method)
  returning id into v_id;

  insert into public.ledger (user_id, delta_won, type, source, status, available_at)
  values (v_uid, -p_amount_won, 'payout', null, 'available', now());

  return v_id;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3E. admin_summary() — the numbers on the owner's admin screen:
-- partner cash received, payout headroom, paid out, open requests,
-- member count, and everyone's Available / Pending totals.
-- IMPORTANT: this returns ONE JSON object (not a list), because the app
-- reads the values straight off the single result.
-- Owner only.
-- ----------------------------------------------------------------------------
create or replace function public.admin_summary()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin_user() then
    raise exception 'Owner only';
  end if;

  return jsonb_build_object(
    'receipts_usd',  (select coalesce(sum(usd), 0)
                        from public.partner_receipts),
    'paid_usd',      (select coalesce(sum(amount_won), 0) / 100.0
                        from public.payout_requests where status = 'paid'),
    'headroom_usd',  (select coalesce(sum(usd), 0)
                        from public.partner_receipts)
                   - (select coalesce(sum(amount_won), 0) / 100.0
                        from public.payout_requests
                       where status in ('requested', 'approved', 'paid')),
    'open_requests', (select count(*)
                        from public.payout_requests
                       where status in ('requested', 'approved')),
    'members',       (select count(*) from public.profiles),
    'available_won', (select coalesce(sum(available_won), 0)
                        from public.balances),
    'pending_won',   (select coalesce(sum(pending_won), 0)
                        from public.balances)
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- 3F. admin_payouts() — the list of cash-out requests on the admin screen,
-- newest first, with each member's email (emails live in the auth list,
-- which is why this has to be a security-definer function).
-- Owner only.
-- ----------------------------------------------------------------------------
create or replace function public.admin_payouts()
returns table (
  id           bigint,
  user_id      uuid,
  email        text,
  amount_won   integer,
  usd          numeric,
  method       text,
  status       text,
  provider_ref text,
  created_at   timestamptz
)
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin_user() then
    raise exception 'Owner only';
  end if;

  return query
    select pr.id,
           pr.user_id,
           u.email::text,
           pr.amount_won,
           (pr.amount_won / 100.0)::numeric as usd,
           pr.method,
           pr.status,
           pr.provider_ref,
           pr.created_at
      from public.payout_requests pr
      join auth.users u on u.id = pr.user_id
     order by pr.created_at desc;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3G. admin_set_payout(p_id, p_status, p_ref) — the owner approves a
-- request, marks it paid (optionally storing the payment reference), or
-- rejects it. Rejecting automatically refunds the $WON to the member's
-- Available balance and writes the "Cash-out refunded" history line.
-- A request that is already paid or rejected cannot be changed again.
-- Owner only.
-- ----------------------------------------------------------------------------
create or replace function public.admin_set_payout(p_id bigint, p_status text, p_ref text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_req public.payout_requests%rowtype;
begin
  if not public.is_admin_user() then
    raise exception 'Owner only';
  end if;
  if p_status not in ('approved', 'paid', 'rejected') then
    raise exception 'Invalid status';
  end if;

  select * into v_req
    from public.payout_requests where id = p_id
    for update;
  if not found then
    raise exception 'Request not found';
  end if;
  if v_req.status in ('paid', 'rejected') then
    raise exception 'Request is already %', v_req.status;
  end if;
  if p_status = 'approved' and v_req.status <> 'requested' then
    raise exception 'Only a requested payout can be approved';
  end if;

  update public.payout_requests
     set status = p_status,
         provider_ref = case when p_status = 'paid'
                             then coalesce(p_ref, provider_ref)
                             else provider_ref end,
         updated_at = now()
   where id = p_id;

  if p_status = 'rejected' then
    insert into public.balances (user_id) values (v_req.user_id)
    on conflict (user_id) do nothing;

    update public.balances
       set available_won = available_won + v_req.amount_won,
           updated_at = now()
     where user_id = v_req.user_id;

    insert into public.ledger (user_id, delta_won, type, status, available_at)
    values (v_req.user_id, v_req.amount_won, 'payout_refund', 'available', now());
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3H. admin_add_receipt(p_partner, p_usd, p_note) — the owner records
-- partner money that actually arrived (the admin screen's "Record partner
-- money received" form). Returns the new receipt's id number.
-- Owner only.
-- ----------------------------------------------------------------------------
create or replace function public.admin_add_receipt(p_partner text, p_usd numeric, p_note text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
begin
  if not public.is_admin_user() then
    raise exception 'Owner only';
  end if;
  if p_usd is null or p_usd <= 0 then
    raise exception 'Enter the USD amount received';
  end if;

  insert into public.partner_receipts (partner, usd, note, created_by)
  values (coalesce(p_partner, 'cpx'), p_usd, p_note, auth.uid())
  returning id into v_id;

  return v_id;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3I. Who is allowed to call these functions?
-- By default Postgres lets ANYONE call a new function, so first take that
-- away, then give access back to signed-in members only. (The owner-only
-- functions additionally check is_admin inside, so a normal member calling
-- one just gets "Owner only".)
-- ----------------------------------------------------------------------------
revoke execute on function public.handle_new_profile() from public;
revoke execute on function public.is_admin_user() from public;
revoke execute on function public.give_consent() from public;
revoke execute on function public.request_payout(integer, text) from public;
revoke execute on function public.admin_summary() from public;
revoke execute on function public.admin_payouts() from public;
revoke execute on function public.admin_set_payout(bigint, text, text) from public;
revoke execute on function public.admin_add_receipt(text, numeric, text) from public;

grant execute on function public.is_admin_user() to authenticated;
grant execute on function public.give_consent() to authenticated;
grant execute on function public.request_payout(integer, text) to authenticated;
grant execute on function public.admin_summary() to authenticated;
grant execute on function public.admin_payouts() to authenticated;
grant execute on function public.admin_set_payout(bigint, text, text) to authenticated;
grant execute on function public.admin_add_receipt(text, numeric, text) to authenticated;


-- ============================================================================
--  SECTION 4 — MAKE YOURSELF THE OWNER (do this LAST, by hand)
-- ============================================================================
--  The admin screen only appears for members whose profile has
--  is_admin = true. To make yourself the owner:
--    1. Create your account in the app and finish the welcome step
--       (so your profile row exists).
--    2. Come back here, DELETE the "--" at the start of the line below,
--       put your own sign-in email between the quotes, and run just
--       that line.
--
-- update public.profiles
--    set is_admin = true
--  where id = (select id from auth.users where email = 'YOUR-EMAIL-HERE');
-- ============================================================================


-- ============================================================================
--  OPTIONAL — anti-bot sign-up hook (you do NOT need this)
-- ============================================================================
--  The app sends a small proof-of-work puzzle answer (called "pow") when
--  an account is created. In the old project, an Auth Hook checked that
--  answer before the account was made. The real check needs the secret
--  held by the "pow-challenge" Edge Function, so it cannot be rebuilt in
--  SQL. If you ever switch on a "Before user created" Postgres hook in
--  Authentication -> Hooks and point it at a function with the shape
--  below, this starter version simply accepts every sign-up (the browser
--  puzzle still runs; it just isn't verified server-side). Leave it
--  commented out unless you set that hook up.
--
-- create or replace function public.hook_before_user_created(event jsonb)
-- returns jsonb
-- language plpgsql
-- as $$
-- begin
--   return event;
-- end;
-- $$;
-- ============================================================================
