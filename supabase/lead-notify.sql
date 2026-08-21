-- ============================================================
-- AdaptLend shared sites project (jaqtpjsnnsyxispgyzya)
-- Lead notification + Bonzo bridge — run once in the SQL editor.
--
-- Adds what the funnel sites (TravelNurseMortgage, LoansFor*,
-- AdaptLend, …) are missing: on every `leads` insert,
--   1. email the lead details to the loan officer, and
--   2. POST the lead to the Bonzo event hook.
-- Mirrors the proven LumoLend pattern (pg_net → Resend, Vault
-- secrets, insert trigger). Idempotent — safe to re-run.
--
-- ACTIVATE (run once each, after this script):
--   select vault.create_secret('YOUR_RESEND_API_KEY', 'resend_api_key');
--   select vault.create_secret('YOUR_BONZO_EVENT_HOOK_URL', 'bonzo_webhook_url');
-- The from-address domain below must be verified in Resend.
-- ============================================================

create extension if not exists pg_net;

-- ---------- audit of every email attempt ----------
create table if not exists public.email_outbox (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  to_email text,
  subject text,
  html text,
  kind text,
  sent boolean not null default false,
  error text
);
alter table public.email_outbox enable row level security;
-- no policies: server-side only, invisible to anon.

-- ---------- email sender ----------
-- Reads the Resend key from Vault. If absent, the email is queued
-- in email_outbox with sent=false and no error is raised.
create or replace function public.send_email(p_to text, p_subject text, p_html text, p_kind text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_key text;
  v_outbox uuid;
begin
  insert into public.email_outbox (to_email, subject, html, kind)
  values (p_to, p_subject, p_html, p_kind)
  returning id into v_outbox;

  select decrypted_secret into v_key
  from vault.decrypted_secrets
  where name = 'resend_api_key'
  limit 1;

  if v_key is null then
    update public.email_outbox set error = 'resend_api_key not set in Vault' where id = v_outbox;
    return;
  end if;

  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || v_key,
      'Content-Type', 'application/json'
    ),
    body := jsonb_build_object(
      'from', 'AdaptLend Leads <desk@adaptlend.com>',  -- domain must be Resend-verified
      'to', jsonb_build_array(p_to),
      'subject', p_subject,
      'html', p_html
    )
  );

  update public.email_outbox set sent = true where id = v_outbox;
end $$;

-- ---------- bonzo bridge ----------
-- POSTs the payload to the Bonzo event hook stored in Vault under
-- 'bonzo_webhook_url'. If the secret is unset, does nothing.
create or replace function public.post_to_bonzo(p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_url text;
begin
  select decrypted_secret into v_url
  from vault.decrypted_secrets
  where name = 'bonzo_webhook_url'
  limit 1;

  if v_url is null then return; end if;

  perform net.http_post(
    url := v_url,
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body := p_payload
  );
end $$;

-- ---------- trigger: every new lead → LO email + Bonzo ----------
create or replace function public.on_new_lead()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  -- site name comes from the matched_product suffix, e.g. "… — TravelNurseMortgage"
  v_site text := coalesce(nullif(split_part(coalesce(new.matched_product, ''), ' — ', 2), ''), 'AdaptLend');
begin
  perform public.send_email(
    'malloo@westcapitallending.com',
    'LEAD (' || v_site || '): ' || new.first_name || ' ' || new.last_name ||
      ' — ' || coalesce(split_part(new.matched_product, ' — ', 1), '?'),
    '<div style="font-family:sans-serif;max-width:560px">' ||
    '<h3>New lead — ' || v_site || '</h3>' ||
    '<p><b>' || new.first_name || ' ' || new.last_name || '</b><br>' ||
    new.email || ' · ' || new.phone || '<br>DOB: ' || coalesce(new.dob::text, '?') || '</p>' ||
    '<p>' || new.street || coalesce(' ' || nullif(new.unit, ''), '') || '<br>' ||
    new.city || ', ' || new.state || ' ' || new.zip || '</p>' ||
    '<p>Matched: <b>' || coalesce(new.matched_product, '?') || '</b><br>' ||
    'Goal: ' || coalesce(new.goal, '?') || ' · Income: ' || coalesce(new.income, '?') ||
    ' · Docs: ' || coalesce(new.docs, '?') || '<br>' ||
    'Credit: ' || coalesce(new.credit, '?') || ' · Property: ' || coalesce(new.property, '?') ||
    ' · Amount: ' || coalesce(new.amount, '?') || '</p>' ||
    '<p style="color:#777;font-size:12px">Source: ' || coalesce(nullif(new.utm_source, ''), 'direct') ||
    coalesce(' / ' || nullif(new.utm_campaign, ''), '') ||
    coalesce(' · ref: ' || nullif(new.referrer, ''), '') ||
    coalesce(' · landed: ' || nullif(new.landing_page, ''), '') || '</p>' ||
    '</div>',
    'lead_internal'
  );

  perform public.post_to_bonzo(jsonb_build_object(
    'kind', 'site_lead',
    'site', v_site,
    'first_name', new.first_name,
    'last_name', new.last_name,
    'email', new.email,
    'phone', new.phone,
    'dob', new.dob,
    'address', new.street || coalesce(' ' || nullif(new.unit, ''), ''),
    'city', new.city,
    'state', new.state,
    'zip', new.zip,
    'matched_product', new.matched_product,
    'goal', new.goal,
    'income', new.income,
    'docs', new.docs,
    'credit', new.credit,
    'property', new.property,
    'amount', new.amount,
    'utm_source', new.utm_source,
    'utm_campaign', new.utm_campaign,
    'referrer', new.referrer,
    'landing_page', new.landing_page
  ));

  return new;
end $$;

drop trigger if exists trg_new_lead on public.leads;
create trigger trg_new_lead after insert on public.leads
for each row execute function public.on_new_lead();
