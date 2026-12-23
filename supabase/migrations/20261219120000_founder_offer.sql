-- "Founding Member" launch offer: free Lifetime through store codes.
--
-- The website's claim page (service role only) hands out one code per email:
--   * android: one unused Google Play promo code from founder_codes
--   * ios:     the shared Apple offer-code link stored in founder_offer.redeem_url
-- The app only asks "is the signed-in user on the claim list?" (is_founding_member) for the badge.
--
-- Run once in the Supabase SQL editor. Safe to re-run.

-- ---------------------------------------------------------------------------------------------
-- Settings: one row per platform. Change these in the table editor; no redeploy needed.
-- ---------------------------------------------------------------------------------------------
create table if not exists public.founder_offer (
  platform text primary key check (platform in ('android', 'ios')),
  -- Most claims allowed on this platform.
  cap integer not null default 500 check (cap >= 0),
  -- false: the claim page shows "Opens soon" for this platform.
  is_open boolean not null default false,
  -- ios: Apple's redemption URL for the custom offer code (from App Store Connect).
  redeem_url text,
  updated_at timestamptz not null default now()
);

insert into public.founder_offer (platform)
values ('android'), ('ios')
on conflict (platform) do nothing;

-- ---------------------------------------------------------------------------------------------
-- Google Play promo codes (imported from the Play Console CSV). One code = one person.
-- ---------------------------------------------------------------------------------------------
create table if not exists public.founder_codes (
  code text primary key,
  claimed_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists founder_codes_unclaimed_idx
  on public.founder_codes (created_at, code)
  where claimed_at is null;

-- ---------------------------------------------------------------------------------------------
-- Claims: one per email per platform.
-- ---------------------------------------------------------------------------------------------
create table if not exists public.founder_claims (
  id uuid primary key default gen_random_uuid(),
  platform text not null check (platform in ('android', 'ios')),
  email text not null check (email = lower(email)),
  -- android: the Play code given to this email. ios: null (shared Apple code).
  code text references public.founder_codes (code),
  -- Salted hash of the requester's IP, for the per-IP hourly limit. Never the raw IP.
  ip_hash text,
  -- How many times the code/link was emailed (caps re-sends, so nobody's inbox can be flooded).
  emails_sent integer not null default 1,
  created_at timestamptz not null default now(),
  unique (platform, email)
);

create index if not exists founder_claims_email_idx on public.founder_claims (email);
create index if not exists founder_claims_ip_idx on public.founder_claims (ip_hash, created_at desc);

alter table public.founder_offer enable row level security;
alter table public.founder_codes enable row level security;
alter table public.founder_claims enable row level security;

-- No policies: anon/authenticated cannot read or write. Service role bypasses RLS.
revoke all on public.founder_offer from public, anon, authenticated;
revoke all on public.founder_codes from public, anon, authenticated;
revoke all on public.founder_claims from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- claim_founder_code: the only way a claim is made. Returns
--   { status, code, redeem_url, send_email }
-- status: claimed | existing | closed | sold_out | rate_limited | invalid
-- ---------------------------------------------------------------------------------------------
create or replace function public.claim_founder_code(
  p_platform text,
  p_email text,
  p_ip_hash text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_offer public.founder_offer%rowtype;
  v_claim public.founder_claims%rowtype;
  v_code text;
  v_max_emails constant integer := 4;
  v_max_claims_per_ip_per_hour constant integer := 5;
begin
  if p_platform is null or p_platform not in ('android', 'ios') or v_email = '' then
    return jsonb_build_object('status', 'invalid');
  end if;

  -- One claim at a time per platform, so the cap and the code hand-out stay exact under load.
  perform pg_advisory_xact_lock(hashtext('founder_claim_' || p_platform));

  select o.* into v_offer from public.founder_offer o where o.platform = p_platform;

  -- Same email again: give back the same code (never a second one).
  select c.* into v_claim
  from public.founder_claims c
  where c.platform = p_platform and c.email = v_email;

  if found then
    if v_claim.emails_sent < v_max_emails then
      update public.founder_claims c set emails_sent = c.emails_sent + 1 where c.id = v_claim.id;
      return jsonb_build_object(
        'status', 'existing', 'code', v_claim.code, 'redeem_url', v_offer.redeem_url, 'send_email', true);
    end if;
    return jsonb_build_object(
      'status', 'existing', 'code', null, 'redeem_url', v_offer.redeem_url, 'send_email', false);
  end if;

  if v_offer.platform is null or not v_offer.is_open then
    return jsonb_build_object('status', 'closed');
  end if;
  if p_platform = 'ios' and coalesce(trim(v_offer.redeem_url), '') = '' then
    return jsonb_build_object('status', 'closed');
  end if;

  if (select count(*) from public.founder_claims c where c.platform = p_platform) >= v_offer.cap then
    return jsonb_build_object('status', 'sold_out');
  end if;

  if p_ip_hash is not null and (
    select count(*) from public.founder_claims c
    where c.ip_hash = p_ip_hash and c.created_at > now() - interval '1 hour'
  ) >= v_max_claims_per_ip_per_hour then
    return jsonb_build_object('status', 'rate_limited');
  end if;

  if p_platform = 'android' then
    select fc.code into v_code
    from public.founder_codes fc
    where fc.claimed_at is null
    order by fc.created_at, fc.code
    limit 1
    for update skip locked;

    if v_code is null then
      return jsonb_build_object('status', 'sold_out');
    end if;

    update public.founder_codes fc set claimed_at = now() where fc.code = v_code;
  end if;

  insert into public.founder_claims (platform, email, code, ip_hash)
  values (p_platform, v_email, v_code, p_ip_hash);

  return jsonb_build_object(
    'status', 'claimed', 'code', v_code, 'redeem_url', v_offer.redeem_url, 'send_email', true);
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- founder_offer_status: numbers for the "X of 500 left" counter.
--   { "android": { is_open, cap, remaining }, "ios": { is_open, cap, remaining } }
-- android remaining is also limited by the unused codes actually imported.
-- ---------------------------------------------------------------------------------------------
create or replace function public.founder_offer_status()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    jsonb_object_agg(
      o.platform,
      jsonb_build_object(
        'is_open',
          o.is_open and (o.platform <> 'ios' or coalesce(trim(o.redeem_url), '') <> ''),
        'cap', o.cap,
        'remaining', greatest(
          0,
          case
            when o.platform = 'android' then least(
              o.cap - (select count(*) from public.founder_claims c where c.platform = 'android'),
              (select count(*) from public.founder_codes fc where fc.claimed_at is null)
            )
            else o.cap - (select count(*) from public.founder_claims c where c.platform = o.platform)
          end
        )
      )
    ),
    '{}'::jsonb
  )
  from public.founder_offer o;
$$;

-- ---------------------------------------------------------------------------------------------
-- is_founding_member: for the app's badge. Answers only for the signed-in user's own email.
-- ---------------------------------------------------------------------------------------------
create or replace function public.is_founding_member()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.founder_claims c
    where c.email = lower(nullif(trim(coalesce(auth.jwt() ->> 'email', '')), ''))
  );
$$;

revoke all on function public.claim_founder_code(text, text, text) from public, anon, authenticated;
revoke all on function public.founder_offer_status() from public, anon, authenticated;
revoke all on function public.is_founding_member() from public, anon;

grant execute on function public.claim_founder_code(text, text, text) to service_role;
grant execute on function public.founder_offer_status() to service_role;
grant execute on function public.is_founding_member() to authenticated, service_role;
