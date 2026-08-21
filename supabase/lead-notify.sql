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

-- ---------- answer-code → human label ----------
-- Every AdaptLend-engine site shares this vocabulary. Unknown values fall
-- through as-is so a site with custom answers still reads fine.
create or replace function public.lead_label(p_cat text, p_val text)
returns text language sql immutable as $$
  select coalesce(case p_cat
    when 'goal' then case p_val
      when 'cashout' then 'Pull cash out of home'
      when 'heloc' then 'HELOC / HELOAN'
      when 'buy' then 'Buy a home'
      when 'refi' then 'Refinance rate or term'
      when 'exploring' then 'Just exploring options' end
    when 'income' then case p_val
      when 'business' then 'Self-employed / business owner'
      when 'retired' then 'Retired, living off savings'
      when 'rentals' then 'Rental property income'
      when 'w2' then 'W-2 paycheck'
      when 'complicated' then 'Complicated income' end
    when 'docs' then case p_val
      when 'statements' then 'Bank statements (12-24 mo)'
      when 'assets' then 'Savings & investments'
      when 'rent' then 'Property rent covers it'
      when 'taxes' then 'Full tax returns'
      when 'talk' then 'Wants to discuss' end
    when 'credit' then case p_val
      when 'great' then 'Great'
      when 'good' then 'Pretty good'
      when 'bumps' then 'A few bumps'
      when 'event' then 'Major event (BK / foreclosure)'
      when 'unsure' then 'Not sure' end
    when 'property' then case p_val
      when 'house' then 'Single-family house'
      when 'condo' then 'Condo'
      when 'investment' then 'Investment property'
      when 'unusual' then 'Unusual property (condotel, mixed-use, land…)'
      when 'none' then 'Not found yet' end
    when 'amount' then case p_val
      when 'small' then 'Under $300K'
      when 'medium' then '$300K – $700K'
      when 'large' then '$700K – $1.5M'
      when 'jumbo' then 'Over $1.5M' end
  end, p_val, '—')
$$;

-- ---------- site → profession + domain ----------
-- Site name comes from the matched_product suffix ("… — TravelNurseMortgage");
-- AdaptLend's own form has no suffix. Domain is lower(site) + '.com' for all.
create or replace function public.lead_site_info(p_site text, out profession text, out domain text)
language sql immutable as $$
  select case p_site
    when 'TravelNurseMortgage' then 'Travel Nurse'
    when 'LoansForAttorneys' then 'Attorney'
    when 'LoansForDevelopers' then 'Developer'
    when 'LoansForElectricians' then 'Electrician'
    when 'LoansForFreelancers' then 'Freelancer'
    when 'LoansForPlumbers' then 'Plumber'
    when 'LoansForRealtors' then 'Realtor'
    when 'LoansForSurgeons' then 'Surgeon'
    when 'RetiredHomeLoans' then 'Retiree'
    when 'RetiredRefi' then 'Retiree'
    end,
    lower(p_site) || '.com'
$$;

-- one <tr> of the lead card, value html-escaped
create or replace function public.lead_row(k text, v text)
returns text language sql immutable as $$
  select '<tr><td style="padding:7px 14px;color:#64748b;font-size:13px;white-space:nowrap">' || k ||
         '</td><td style="padding:7px 14px;color:#0f172a;font-size:14px;font-weight:600">' ||
         coalesce(nullif(replace(replace(v, '&', '&amp;'), '<', '&lt;'), ''), '—') ||
         '</td></tr>'
$$;

-- ---------- trigger: every new lead → LO email + Bonzo ----------
create or replace function public.on_new_lead()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_site text := coalesce(nullif(split_part(coalesce(new.matched_product, ''), ' — ', 2), ''), 'AdaptLend');
  v_product text := coalesce(nullif(split_part(coalesce(new.matched_product, ''), ' — ', 1), ''), '—');
  v_prof text;
  v_domain text;
  v_source text;
begin
  select profession, domain into v_prof, v_domain from public.lead_site_info(v_site);
  v_source := coalesce(nullif(concat_ws(' / ', nullif(new.utm_source, ''), nullif(new.utm_medium, ''), nullif(new.utm_campaign, '')), ''), 'direct');

  perform public.send_email(
    'malloo@westcapitallending.com',
    'New ' || coalesce(v_prof || ' ', '') || 'Lead: ' || new.first_name || ' ' || new.last_name ||
      ' — ' || v_product || ' (' || new.state || ')',
    '<div style="font-family:-apple-system,Segoe UI,Roboto,sans-serif;max-width:560px;margin:0 auto">' ||
    '<div style="background:#10182d;border-radius:12px 12px 0 0;padding:18px 24px">' ||
      '<span style="color:#fff;font-size:18px;font-weight:800">' || v_site || '</span>' ||
      '<span style="float:right;color:#34d399;font-size:13px;font-weight:700">NEW LEAD</span>' ||
    '</div>' ||
    '<div style="border:1px solid #e2e8f0;border-top:none;border-radius:0 0 12px 12px;padding:8px 0 16px">' ||
    '<table style="width:100%;border-collapse:collapse">' ||
      public.lead_row('Name', new.first_name || ' ' || new.last_name) ||
      case when v_prof is not null then public.lead_row('Profession', v_prof) else '' end ||
      public.lead_row('Site', v_site || ' (' || v_domain || ')') ||
      public.lead_row('Email', new.email) ||
      public.lead_row('Phone', new.phone) ||
      public.lead_row('Date of birth', new.dob::text) ||
      public.lead_row('Address', concat_ws(', ',
        new.street || coalesce(' ' || nullif(new.unit, ''), ''), new.city, new.state || ' ' || new.zip)) ||
      public.lead_row('Matched product', v_product) ||
      public.lead_row('Goal', public.lead_label('goal', new.goal)) ||
      public.lead_row('Income', public.lead_label('income', new.income)) ||
      public.lead_row('Docs available', public.lead_label('docs', new.docs)) ||
      public.lead_row('Credit', public.lead_label('credit', new.credit)) ||
      public.lead_row('Property', public.lead_label('property', new.property)) ||
      public.lead_row('Amount', public.lead_label('amount', new.amount)) ||
      public.lead_row('Source', v_source) ||
    '</table>' ||
    '<p style="color:#94a3b8;font-size:11px;padding:8px 14px 0">Landed: ' || v_domain || coalesce(nullif(new.landing_page, ''), '') ||
    coalesce(' · ref: ' || nullif(new.referrer, ''), '') || '</p>' ||
    '</div></div>',
    'lead_internal'
  );

  -- Bonzo standard prospect + mortgage fields (docs.getbonzo.com/webhooks/request-body)
  perform public.post_to_bonzo(jsonb_build_object(
    'first_name', new.first_name,
    'last_name', new.last_name,
    'email', new.email,
    'phone', new.phone,
    'birthday', new.dob,
    'address', new.street || coalesce(' ' || nullif(new.unit, ''), ''),
    'city', new.city,
    'state', new.state,
    'zip', new.zip,
    'loan_type', v_product,
    'loan_purpose', public.lead_label('goal', new.goal),
    'credit_score', public.lead_label('credit', new.credit),
    'property_type', public.lead_label('property', new.property),
    'property_address', new.street,
    'property_unit_number', new.unit,
    'property_city', new.city,
    'property_state', new.state,
    'property_zip', new.zip,
    'lead_source', v_domain || coalesce(' (' || nullif(new.utm_source, '') || ')', ''),
    'field_1', 'Profession: ' || coalesce(v_prof, '—'),
    'field_2', 'Requested amount: ' || public.lead_label('amount', new.amount),
    'field_3', 'Income: ' || public.lead_label('income', new.income),
    'field_4', 'Docs: ' || public.lead_label('docs', new.docs),
    'field_5', 'Source: ' || v_source
  ));

  return new;
end $$;

drop trigger if exists trg_new_lead on public.leads;
create trigger trg_new_lead after insert on public.leads
for each row execute function public.on_new_lead();
