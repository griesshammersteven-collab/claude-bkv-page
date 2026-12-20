-- =====================================================================
-- Vermögensberater-CRM: Kernschema (Supabase / Postgres 15+)
--
-- Pipeline-Logik nach dem Muster "Anfrage -> Vorqualifiziert -> Termin
-- -> Beratung -> Entscheidung -> Abschluss", mit:
--   * Lead-Quelle + Kampagnen-Kosten (ROI statt Bauchgefühl)
--   * Speed-to-Lead (Zeit bis zur ersten ausgehenden Reaktion)
--   * automatisch erzeugten Nachfass-/Reaktivierungs-Aufgaben
--   * getrennter Recruiting-Pipeline
--   * Einwand-Bibliothek, Empfehlungsgeber-Tracking
--   * DSGVO: Einwilligung + Anonymisierung
--
-- Jede Zeile gehört genau einem Berater (owner_id = auth.uid()),
-- RLS ist auf allen Tabellen aktiv.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------
create type public.pipeline_type as enum ('kunde', 'recruiting');

create type public.deal_stage as enum (
  'anfrage',           -- Lead ist rein
  'vorqualifiziert',   -- passt zur Zielgruppe, Fragen beantwortet
  'termin_gebucht',
  'beratung_erfolgt',
  'in_entscheidung',
  'gewonnen',
  'verloren',
  'nicht_erreicht',    -- landet automatisch in der Reaktivierung
  'no_show'            -- Termin geplatzt
);

create type public.lead_source as enum (
  'empfehlung', 'kaltakquise', 'gekaufter_lead', 'meta_ads', 'google_ads',
  'social_organisch', 'website', 'bestandskunde', 'event', 'sonstiges'
);

create type public.product_line as enum (
  'bkv', 'pkv', 'altersvorsorge', 'kindersparplan', 'baufinanzierung',
  'geldanlage', 'sachversicherung', 'recruiting', 'sonstiges'
);

create type public.activity_type as enum (
  'anruf', 'email', 'whatsapp', 'sms', 'termin', 'notiz', 'automation'
);

create type public.activity_direction as enum ('eingehend', 'ausgehend', 'intern');

create type public.followup_kind as enum (
  'erstkontakt', 'nachfassen', 'reaktivierung', 'termin_erinnerung', 'no_show_rettung'
);

create type public.followup_status as enum ('offen', 'erledigt', 'abgebrochen');

create type public.followup_anchor as enum ('stufe_erreicht', 'termin');

-- ---------------------------------------------------------------------
-- Hilfsfunktionen
-- ---------------------------------------------------------------------

-- Reihenfolge der "Vorwärts"-Stufen. Wird für das Nachziehen von
-- Meilenstein-Zeitstempeln genutzt, wenn Stufen übersprungen werden.
create function public.stage_rank(s public.deal_stage)
returns int
language sql
immutable
set search_path = ''
as $$
  select case s
    when 'anfrage'          then 1
    when 'vorqualifiziert'  then 2
    when 'termin_gebucht'   then 3
    when 'beratung_erfolgt' then 4
    when 'in_entscheidung'  then 5
    when 'gewonnen'         then 6
    else 0
  end;
$$;

create function public.touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- Berater
-- ---------------------------------------------------------------------
create table public.advisors (
  id          uuid primary key references auth.users (id) on delete cascade,
  full_name   text not null,
  parent_id   uuid references public.advisors (id) on delete set null, -- Struktur / Direktion
  timezone    text not null default 'Europe/Berlin',
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Zielgruppen-Segmente ("Wunschkunde festlegen")
-- ---------------------------------------------------------------------
create table public.segments (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  name                     text not null,
  description              text,
  pain_points              text[] not null default '{}',
  -- [{ "key": "mitarbeiter", "frage": "Wie viele Mitarbeiter?", "ko": ">= 5" }, ...]
  qualification_questions  jsonb not null default '[]'::jsonb,
  created_at               timestamptz not null default now(),
  unique (owner_id, name)
);

-- ---------------------------------------------------------------------
-- Kampagnen (Kosten -> CPL, Kosten pro Termin, CAC, ROAS)
-- ---------------------------------------------------------------------
create table public.campaigns (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  name         text not null,
  source       public.lead_source not null,
  segment_id   uuid references public.segments (id) on delete set null,
  product      public.product_line,
  lead_magnet  text,                                  -- "Einstieg, der für sich nützt"
  starts_on    date,
  ends_on      date,
  spend_eur    numeric(12, 2) not null default 0 check (spend_eur >= 0), -- tatsächlich ausgegeben
  created_at   timestamptz not null default now(),
  check (ends_on is null or starts_on is null or ends_on >= starts_on)
);

-- ---------------------------------------------------------------------
-- Kontakte (Personen und Firmen)
-- ---------------------------------------------------------------------
create table public.contacts (
  id                      uuid primary key default gen_random_uuid(),
  owner_id                uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  kind                    text not null default 'person' check (kind in ('person', 'firma')),
  first_name              text,
  last_name               text,
  company_name            text,
  job_title               text,
  email                   text,
  phone                   text,
  birth_year              smallint check (birth_year between 1900 and 2100),
  profession              text,
  employee_count          integer check (employee_count >= 0),   -- bKV-relevant
  segment_id              uuid references public.segments (id) on delete set null,
  referred_by_contact_id  uuid references public.contacts (id) on delete set null,
  -- DSGVO
  consent_at              timestamptz,
  consent_text            text,
  consent_channel         text,
  erasure_requested_at    timestamptz,
  anonymized_at           timestamptz,
  notes                   text,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),
  check (
    anonymized_at is not null
    or (kind = 'firma'  and company_name is not null)
    or (kind = 'person' and coalesce(first_name, last_name) is not null)
  ),
  check (referred_by_contact_id is distinct from id)
);

create unique index contacts_owner_email_uq
  on public.contacts (owner_id, lower(email))
  where email is not null;
create index contacts_owner_idx on public.contacts (owner_id);
create index contacts_referrer_idx on public.contacts (referred_by_contact_id);

create trigger contacts_touch before update on public.contacts
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------
-- Deals (Kunden- und Recruiting-Pipeline)
-- ---------------------------------------------------------------------
create table public.deals (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  contact_id               uuid not null references public.contacts (id) on delete cascade,
  pipeline                 public.pipeline_type not null default 'kunde',
  product                  public.product_line not null,
  title                    text,
  stage                    public.deal_stage not null default 'anfrage',
  source                   public.lead_source not null,   -- wird aus der Kampagne übernommen, falls leer
  campaign_id              uuid references public.campaigns (id) on delete set null,
  qualification_score      smallint check (qualification_score between 0 and 100),
  qualification_answers    jsonb not null default '{}'::jsonb,

  -- Meilensteine (werden per Trigger beim Stufenwechsel gesetzt)
  inquiry_at               timestamptz not null default now(),
  first_response_at        timestamptz,
  qualified_at             timestamptz,
  appointment_booked_at    timestamptz,
  appointment_at           timestamptz,                   -- geplanter Termin
  consultation_held_at     timestamptz,
  won_at                   timestamptz,
  lost_at                  timestamptz,
  lost_reason              text,

  -- "Umsatz" sauber getrennt
  expected_revenue_eur     numeric(12, 2) check (expected_revenue_eur >= 0),  -- Forecast
  revenue_eur              numeric(12, 2) check (revenue_eur >= 0),           -- eigene Provision/Courtage
  contribution_monthly_eur numeric(12, 2) check (contribution_monthly_eur >= 0), -- Beitrag des Kunden

  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now(),

  check ((pipeline = 'recruiting') = (product = 'recruiting')),
  check (first_response_at is null or first_response_at >= inquiry_at)
);

create index deals_owner_stage_idx on public.deals (owner_id, pipeline, stage);
create index deals_contact_idx     on public.deals (contact_id);
create index deals_campaign_idx    on public.deals (campaign_id);
create index deals_inquiry_idx     on public.deals (owner_id, inquiry_at);

create table public.stage_history (
  id          bigint generated always as identity primary key,
  owner_id    uuid not null references public.advisors (id) on delete cascade,
  deal_id     uuid not null references public.deals (id) on delete cascade,
  from_stage  public.deal_stage,
  to_stage    public.deal_stage not null,
  changed_at  timestamptz not null default now(),
  changed_by  uuid default auth.uid()
);
create index stage_history_deal_idx on public.stage_history (deal_id, changed_at);

-- ---------------------------------------------------------------------
-- Aktivitäten (Anrufe, Mails, WhatsApp, Notizen, Automationen)
-- ---------------------------------------------------------------------
create table public.activities (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  contact_id   uuid not null references public.contacts (id) on delete cascade,
  deal_id      uuid references public.deals (id) on delete cascade,
  type         public.activity_type not null,
  direction    public.activity_direction not null default 'intern',
  subject      text,
  body         text,
  outcome      text,              -- z.B. "erreicht", "Mailbox", "Termin vereinbart"
  automated    boolean not null default false,
  occurred_at  timestamptz not null default now(),
  created_at   timestamptz not null default now()
);
create index activities_deal_idx    on public.activities (deal_id, occurred_at);
create index activities_contact_idx on public.activities (contact_id, occurred_at);

-- ---------------------------------------------------------------------
-- Nachfass-Regeln + Aufgaben
-- ---------------------------------------------------------------------
create table public.followup_rules (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  pipeline    public.pipeline_type not null,
  stage       public.deal_stage not null,
  kind        public.followup_kind not null,
  attempt_no  smallint not null default 1 check (attempt_no >= 1),
  anchor      public.followup_anchor not null default 'stufe_erreicht',
  delay       interval not null,  -- bei anchor = 'termin' negativ = vor dem Termin
  template    text,
  active      boolean not null default true,
  unique (owner_id, pipeline, stage, kind, attempt_no)
);

create table public.followups (
  id                 uuid primary key default gen_random_uuid(),
  owner_id           uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  deal_id            uuid not null references public.deals (id) on delete cascade,
  rule_id            uuid references public.followup_rules (id) on delete set null,
  kind               public.followup_kind not null,
  attempt_no         smallint not null default 1,
  stage_at_creation  public.deal_stage not null,
  anchor             public.followup_anchor not null default 'stufe_erreicht',
  due_at             timestamptz not null,
  status             public.followup_status not null default 'offen',
  template           text,
  completed_at       timestamptz,
  created_at         timestamptz not null default now(),
  check ((status = 'erledigt') = (completed_at is not null))
);
create index followups_open_idx on public.followups (owner_id, due_at) where status = 'offen';
create index followups_deal_idx on public.followups (deal_id);

-- ---------------------------------------------------------------------
-- Einwand-Bibliothek
-- ---------------------------------------------------------------------
create table public.objections (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  segment_id  uuid references public.segments (id) on delete set null,
  objection   text not null,
  response    text,
  created_at  timestamptz not null default now(),
  unique (owner_id, objection)
);

create table public.deal_objections (
  deal_id       uuid not null references public.deals (id) on delete cascade,
  objection_id  uuid not null references public.objections (id) on delete cascade,
  owner_id      uuid not null default auth.uid() references public.advisors (id) on delete cascade,
  raised_at     timestamptz not null default now(),
  resolved      boolean not null default false,
  primary key (deal_id, objection_id)
);

-- =====================================================================
-- Trigger-Logik
-- =====================================================================

-- Verhindert, dass Zeilen auf Daten eines anderen Beraters zeigen.
-- Läuft als Aufrufer: unter RLS sind fremde Zeilen unsichtbar -> Fehler.
create function public.guard_same_owner()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_table_name = 'deals' then
    if not exists (select 1 from public.contacts c where c.id = new.contact_id and c.owner_id = new.owner_id) then
      raise exception 'Kontakt % gehört nicht zum Berater %', new.contact_id, new.owner_id;
    end if;
    if new.campaign_id is not null then
      if not exists (select 1 from public.campaigns k where k.id = new.campaign_id and k.owner_id = new.owner_id) then
        raise exception 'Kampagne % gehört nicht zum Berater %', new.campaign_id, new.owner_id;
      end if;
    end if;

  elsif tg_table_name = 'activities' then
    if new.deal_id is not null then
      -- contact_id aus dem Deal übernehmen, falls nicht angegeben
      if new.contact_id is null then
        select d.contact_id into new.contact_id from public.deals d where d.id = new.deal_id;
      end if;
      if not exists (select 1 from public.deals d
                     where d.id = new.deal_id and d.owner_id = new.owner_id and d.contact_id = new.contact_id) then
        raise exception 'Deal % passt nicht zu Kontakt/Berater', new.deal_id;
      end if;
    elsif not exists (select 1 from public.contacts c where c.id = new.contact_id and c.owner_id = new.owner_id) then
      raise exception 'Kontakt % gehört nicht zum Berater %', new.contact_id, new.owner_id;
    end if;

  elsif tg_table_name in ('followups', 'deal_objections') then
    if not exists (select 1 from public.deals d where d.id = new.deal_id and d.owner_id = new.owner_id) then
      raise exception 'Deal % gehört nicht zum Berater %', new.deal_id, new.owner_id;
    end if;
    if tg_table_name = 'deal_objections' then
      if not exists (select 1 from public.objections o
                     where o.id = (to_jsonb(new) ->> 'objection_id')::uuid and o.owner_id = new.owner_id) then
        raise exception 'Einwand gehört nicht zum Berater %', new.owner_id;
      end if;
    end if;

  elsif tg_table_name = 'contacts' then
    if new.referred_by_contact_id is not null
       and not exists (select 1 from public.contacts c
                       where c.id = new.referred_by_contact_id and c.owner_id = new.owner_id) then
      raise exception 'Empfehlungsgeber gehört nicht zum Berater %', new.owner_id;
    end if;
    if new.segment_id is not null
       and not exists (select 1 from public.segments s where s.id = new.segment_id and s.owner_id = new.owner_id) then
      raise exception 'Segment gehört nicht zum Berater %', new.owner_id;
    end if;
  end if;

  return new;
end;
$$;

create trigger contacts_guard        before insert or update on public.contacts        for each row execute function public.guard_same_owner();
create trigger activities_guard      before insert or update on public.activities      for each row execute function public.guard_same_owner();
create trigger followups_guard       before insert or update on public.followups       for each row execute function public.guard_same_owner();
create trigger deal_objections_guard before insert or update on public.deal_objections for each row execute function public.guard_same_owner();

-- Deals: Quelle aus Kampagne, Meilensteine, updated_at
create function public.deals_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_now  timestamptz := now();
  v_rank int := public.stage_rank(new.stage);
begin
  if new.campaign_id is not null and new.source is null then
    select k.source into new.source from public.campaigns k where k.id = new.campaign_id;
  end if;

  if tg_op = 'INSERT' then
    -- Meilensteine nie vor die Anfrage legen
    v_now := greatest(now(), new.inquiry_at);
  end if;

  if tg_op = 'INSERT' or new.stage is distinct from old.stage then
    -- Meilensteine nachziehen (auch wenn Stufen übersprungen werden)
    if v_rank >= 2 then new.qualified_at          := coalesce(new.qualified_at, v_now); end if;
    if v_rank >= 3 then new.appointment_booked_at := coalesce(new.appointment_booked_at, v_now); end if;
    if v_rank >= 4 then new.consultation_held_at  := coalesce(new.consultation_held_at, v_now); end if;

    if new.stage = 'no_show' then
      new.appointment_booked_at := coalesce(new.appointment_booked_at, v_now);
    end if;

    if new.stage = 'gewonnen' then new.won_at := coalesce(new.won_at, v_now); else new.won_at := null; end if;
    if new.stage = 'verloren' then new.lost_at := coalesce(new.lost_at, v_now); else new.lost_at := null; end if;
  end if;

  if tg_op = 'UPDATE' then
    new.updated_at := now();
  end if;

  return new;
end;
$$;

create trigger deals_before_write before insert or update on public.deals
  for each row execute function public.deals_before_write();
create trigger deals_guard before insert or update on public.deals
  for each row execute function public.guard_same_owner();

-- Legt Aufgaben aus den Regeln an. p_only_termin = true: nur Termin-Erinnerungen neu.
create function public.generate_followups(
  p_deal          public.deals,
  p_stage_entered timestamptz,
  p_only_termin   boolean default false
)
returns void
language plpgsql
set search_path = ''
as $$
begin
  insert into public.followups
    (owner_id, deal_id, rule_id, kind, attempt_no, stage_at_creation, anchor, due_at, template)
  select p_deal.owner_id, p_deal.id, r.id, r.kind, r.attempt_no, p_deal.stage, r.anchor,
         case r.anchor
           when 'stufe_erreicht' then p_stage_entered + r.delay
           else p_deal.appointment_at + r.delay
         end,
         r.template
  from public.followup_rules r
  where r.owner_id = p_deal.owner_id
    and r.pipeline = p_deal.pipeline
    and r.stage    = p_deal.stage
    and r.active
    and (not p_only_termin or r.anchor = 'termin')
    and (r.anchor = 'stufe_erreicht' or p_deal.appointment_at is not null);
end;
$$;

create function public.deals_after_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into public.stage_history (owner_id, deal_id, from_stage, to_stage, changed_at)
    values (new.owner_id, new.id, null, new.stage, new.inquiry_at);
    -- neue Anfrage: Uhr läuft ab Eingang; sonst ab jetzt
    perform public.generate_followups(
      new, case when new.stage = 'anfrage' then new.inquiry_at else greatest(now(), new.inquiry_at) end);

  elsif new.stage is distinct from old.stage then
    insert into public.stage_history (owner_id, deal_id, from_stage, to_stage)
    values (new.owner_id, new.id, old.stage, new.stage);

    -- alte, nicht mehr passende Aufgaben abräumen
    update public.followups f
       set status = 'abgebrochen'
     where f.deal_id = new.id and f.status = 'offen' and f.stage_at_creation <> new.stage;

    perform public.generate_followups(new, now());

  elsif new.appointment_at is distinct from old.appointment_at then
    -- Termin verschoben: Erinnerungen neu berechnen
    update public.followups f
       set status = 'abgebrochen'
     where f.deal_id = new.id and f.status = 'offen' and f.anchor = 'termin';
    perform public.generate_followups(new, now(), true);
  end if;

  return null;
end;
$$;

create trigger deals_after_write after insert or update on public.deals
  for each row execute function public.deals_after_write();

-- Speed-to-Lead: erste ausgehende Aktivität setzt first_response_at.
-- Erledigte Erstkontakt-Aufgaben werden automatisch abgehakt.
create function public.activities_after_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.deal_id is not null and new.direction = 'ausgehend' then
    update public.deals d
       set first_response_at = greatest(new.occurred_at, d.inquiry_at)
     where d.id = new.deal_id and d.first_response_at is null;

    update public.followups f
       set status = 'erledigt', completed_at = new.occurred_at
     where f.deal_id = new.deal_id and f.status = 'offen' and f.kind = 'erstkontakt';
  end if;
  return null;
end;
$$;

create trigger activities_after_insert after insert on public.activities
  for each row execute function public.activities_after_insert();

-- =====================================================================
-- Standard-Setup pro neuem Berater
-- =====================================================================
create function public.seed_advisor_defaults(p_owner uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_bkv uuid;
begin
  -- Nachfass-Ketten
  insert into public.followup_rules (owner_id, pipeline, stage, kind, attempt_no, anchor, delay, template) values
    (p_owner, 'kunde', 'anfrage',          'erstkontakt',       1, 'stufe_erreicht', interval '5 minutes', 'Sofort anrufen. Nicht erreicht? Direkt WhatsApp/SMS mit Buchungslink.'),
    (p_owner, 'kunde', 'anfrage',          'erstkontakt',       2, 'stufe_erreicht', interval '4 hours',   'Zweiter Anrufversuch, andere Tageszeit.'),
    (p_owner, 'kunde', 'anfrage',          'nachfassen',        3, 'stufe_erreicht', interval '1 day',     'Mail mit Mehrwert (Checkliste/Rechenbeispiel) + Buchungslink.'),
    (p_owner, 'kunde', 'vorqualifiziert',  'nachfassen',        1, 'stufe_erreicht', interval '1 hour',    'Termin vorschlagen, zwei konkrete Slots anbieten.'),
    (p_owner, 'kunde', 'termin_gebucht',   'termin_erinnerung', 1, 'termin',         interval '-1 day',    'Erinnerung mit Agenda + Meet-Link.'),
    (p_owner, 'kunde', 'termin_gebucht',   'termin_erinnerung', 2, 'termin',         interval '-2 hours',  'Kurze Erinnerung per WhatsApp.'),
    (p_owner, 'kunde', 'no_show',          'no_show_rettung',   1, 'stufe_erreicht', interval '15 minutes','Anrufen, freundlich neuen Termin anbieten.'),
    (p_owner, 'kunde', 'no_show',          'no_show_rettung',   2, 'stufe_erreicht', interval '1 day',     'Neuen Termin per Buchungslink anbieten.'),
    (p_owner, 'kunde', 'beratung_erfolgt', 'nachfassen',        1, 'stufe_erreicht', interval '2 days',    'Offene Fragen klären, Unterlagen nachreichen.'),
    (p_owner, 'kunde', 'in_entscheidung',  'nachfassen',        1, 'stufe_erreicht', interval '3 days',    'Entscheidungsstand abfragen, Einwände klären.'),
    (p_owner, 'kunde', 'in_entscheidung',  'nachfassen',        2, 'stufe_erreicht', interval '7 days',    'Letzter Impuls, Deadline/Startdatum nennen.'),
    (p_owner, 'kunde', 'nicht_erreicht',   'reaktivierung',     1, 'stufe_erreicht', interval '3 days',    'Reaktivierung: kurzer Impuls per WhatsApp/Mail.'),
    (p_owner, 'kunde', 'nicht_erreicht',   'reaktivierung',     2, 'stufe_erreicht', interval '14 days',   'Reaktivierung: neues Thema/Aufhänger.'),
    (p_owner, 'kunde', 'nicht_erreicht',   'reaktivierung',     3, 'stufe_erreicht', interval '30 days',   'Reaktivierung: "Ist das Thema noch aktuell?"'),
    (p_owner, 'kunde', 'nicht_erreicht',   'reaktivierung',     4, 'stufe_erreicht', interval '90 days',   'Reaktivierung: Quartals-Impuls.'),
    (p_owner, 'kunde', 'verloren',         'reaktivierung',     1, 'stufe_erreicht', interval '180 days',  'Halbjahres-Check: hat sich die Lage geändert?'),
    (p_owner, 'kunde', 'gewonnen',         'nachfassen',        1, 'stufe_erreicht', interval '30 days',   'Zufriedenheit abfragen + um Empfehlung bitten.'),
    (p_owner, 'recruiting', 'anfrage',          'erstkontakt',       1, 'stufe_erreicht', interval '5 minutes', 'Sofort melden, Kennenlernen anbieten.'),
    (p_owner, 'recruiting', 'termin_gebucht',   'termin_erinnerung', 1, 'termin',         interval '-1 day',    'Erinnerung Kennenlerngespräch.'),
    (p_owner, 'recruiting', 'beratung_erfolgt', 'nachfassen',        1, 'stufe_erreicht', interval '1 day',     'Eindruck abfragen, nächsten Schritt (Infoabend/Probetag) fixieren.'),
    (p_owner, 'recruiting', 'nicht_erreicht',   'reaktivierung',     1, 'stufe_erreicht', interval '7 days',    'Reaktivierung Recruiting.'),
    (p_owner, 'recruiting', 'nicht_erreicht',   'reaktivierung',     2, 'stufe_erreicht', interval '30 days',   'Reaktivierung Recruiting.')
  on conflict do nothing;

  -- Startsegment bKV
  insert into public.segments (owner_id, name, description, pain_points, qualification_questions)
  values (
    p_owner,
    'Unternehmer ab 5 Mitarbeitern (bKV)',
    'Inhaber/Geschäftsführer, die Mitarbeiter gewinnen und binden wollen.',
    array[
      'Offene Stellen bleiben lange unbesetzt',
      'Gute Leute wandern zur Konkurrenz ab',
      'Gehaltserhöhungen verpuffen durch Steuern und Abgaben',
      'Keine Zeit, sich um Benefits zu kümmern'
    ],
    '[
      {"key": "mitarbeiter", "frage": "Wie viele Mitarbeiter beschäftigen Sie?", "ko": "mindestens 5"},
      {"key": "ziel", "frage": "Geht es eher um Gewinnen oder Binden von Mitarbeitern?"},
      {"key": "benefits", "frage": "Welche Benefits bieten Sie heute schon an?"},
      {"key": "budget", "frage": "Gibt es freies Budget für steuerfreie Sachbezüge?"},
      {"key": "entscheider", "frage": "Entscheiden Sie allein oder mit Partner/Steuerberater?"}
    ]'::jsonb
  )
  on conflict (owner_id, name) do nothing
  returning id into v_bkv;

  if v_bkv is null then
    select s.id into v_bkv from public.segments s
     where s.owner_id = p_owner and s.name = 'Unternehmer ab 5 Mitarbeitern (bKV)';
  end if;

  insert into public.objections (owner_id, segment_id, objection, response) values
    (p_owner, v_bkv, 'Zu teuer',
     'Kosten pro Mitarbeiter und Monat gegen Kosten einer Neubesetzung stellen. Steuerfreier Sachbezug heißt: mehr Netto-Effekt als eine gleich teure Gehaltserhöhung.'),
    (p_owner, v_bkv, 'Meine Mitarbeiter wollen lieber Geld',
     'Rechenbeispiel Brutto vs. Sachbezug zeigen. Gesundheitsleistungen sind spürbar und bleiben im Kopf, 50 Euro mehr Brutto nicht.'),
    (p_owner, v_bkv, 'Haben schon Benefits',
     'Bestehende Benefits aufnehmen und prüfen, ob das freie Sachbezugsbudget schon ausgeschöpft ist.'),
    (p_owner, v_bkv, 'Muss ich mit dem Steuerberater klären',
     'Gerne: kurze Zusammenfassung für den Steuerberater mitgeben und Folgetermin direkt fixieren.'),
    (p_owner, v_bkv, 'Keine Zeit',
     '15 Minuten im Google Meet, Umsetzung läuft danach über uns.'),
    (p_owner, null,  'Ich hatte schon einen Berater',
     'Nach der Erfahrung fragen, Erwartungen klären, auf dauerhafte Betreuung eingehen.'),
    (p_owner, null,  'Ich melde mich',
     'Konkreten Folgetermin vorschlagen statt offen enden lassen.')
  on conflict (owner_id, objection) do nothing;
end;
$$;

-- Supabase-Signup -> Berater anlegen + Defaults
create function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.advisors (id, full_name)
  values (new.id, coalesce(nullif(new.raw_user_meta_data ->> 'full_name', ''), new.email, 'Berater'))
  on conflict (id) do nothing;
  perform public.seed_advisor_defaults(new.id);
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

revoke execute on function public.handle_new_user() from public, anon, authenticated;
revoke execute on function public.seed_advisor_defaults(uuid) from public, anon, authenticated;
-- generate_followups bleibt für authenticated aufrufbar: wird aus den Deal-Triggern
-- mit Aufruferrechten ausgeführt, RLS begrenzt es auf eigene Deals.
revoke execute on function public.generate_followups(public.deals, timestamptz, boolean) from anon;

-- =====================================================================
-- RPCs für App / Formulare
-- =====================================================================

-- Neue Anfrage in einem Rutsch: Kontakt per E-Mail upserten + Deal anlegen.
-- Läuft als Aufrufer (RLS greift). Für öffentliche Formulare aus einer
-- Edge Function mit Service-Role und p_owner_id aufrufen.
create function public.create_inquiry(
  p_first_name     text,
  p_last_name      text,
  p_email          text default null,
  p_phone          text default null,
  p_product        public.product_line default 'bkv',
  p_source         public.lead_source default null,
  p_campaign_id    uuid default null,
  p_company_name   text default null,
  p_employee_count integer default null,
  p_answers        jsonb default '{}'::jsonb,
  p_consent_text   text default null,
  p_referred_by    uuid default null,
  p_owner_id       uuid default auth.uid()
)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_contact uuid;
  v_deal    uuid;
  v_kind    text := case when p_company_name is not null and coalesce(p_first_name, p_last_name) is null then 'firma' else 'person' end;
begin
  if p_owner_id is null then
    raise exception 'Kein Berater angegeben';
  end if;
  if p_source is null and p_campaign_id is null then
    raise exception 'Quelle oder Kampagne muss angegeben werden';
  end if;

  if p_email is not null then
    select c.id into v_contact from public.contacts c
     where c.owner_id = p_owner_id and lower(c.email) = lower(p_email);
  end if;

  if v_contact is null then
    insert into public.contacts (owner_id, kind, first_name, last_name, email, phone, company_name,
                                 employee_count, referred_by_contact_id,
                                 consent_at, consent_text, consent_channel)
    values (p_owner_id, v_kind, p_first_name, p_last_name, p_email, p_phone, p_company_name,
            p_employee_count, p_referred_by,
            case when p_consent_text is not null then now() end, p_consent_text,
            case when p_consent_text is not null then coalesce(p_source::text, 'kampagne') end)
    returning id into v_contact;
  else
    update public.contacts c
       set phone          = coalesce(c.phone, p_phone),
           company_name   = coalesce(c.company_name, p_company_name),
           employee_count = coalesce(p_employee_count, c.employee_count),
           consent_at     = case when p_consent_text is not null then now() else c.consent_at end,
           consent_text   = coalesce(p_consent_text, c.consent_text)
     where c.id = v_contact;
  end if;

  insert into public.deals (owner_id, contact_id, pipeline, product, source, campaign_id, qualification_answers)
  values (p_owner_id, v_contact,
          case when p_product = 'recruiting' then 'recruiting'::public.pipeline_type else 'kunde'::public.pipeline_type end,
          p_product, p_source, p_campaign_id, coalesce(p_answers, '{}'::jsonb))
  returning id into v_deal;

  return v_deal;
end;
$$;

-- DSGVO-Löschung: personenbezogene Daten weg, Zahlen für die Statistik bleiben.
create function public.anonymize_contact(p_contact_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
begin
  update public.contacts c
     set first_name = null, last_name = null, company_name = null, job_title = null,
         email = null, phone = null, birth_year = null, profession = null, notes = null,
         consent_text = null,
         erasure_requested_at = coalesce(c.erasure_requested_at, now()),
         anonymized_at = now()
   where c.id = p_contact_id;
  if not found then
    raise exception 'Kontakt % nicht gefunden', p_contact_id;
  end if;

  update public.activities a set subject = null, body = null where a.contact_id = p_contact_id;
  update public.deals d set qualification_answers = '{}'::jsonb, title = null where d.contact_id = p_contact_id;
end;
$$;

-- Funnel-Report für einen Zeitraum (nach Anfragedatum), gruppiert nach Quelle.
create function public.funnel_report(
  p_from     timestamptz default null,
  p_to       timestamptz default null,
  p_pipeline public.pipeline_type default 'kunde'
)
returns table (
  source                 public.lead_source,
  anfragen               bigint,
  vorqualifiziert        bigint,
  termine                bigint,
  beratungen             bigint,
  no_shows               bigint,
  abschluesse            bigint,
  umsatz_eur             numeric,
  quote_anfrage_termin   numeric,
  quote_termin_beratung  numeric,
  quote_beratung_abschluss numeric,
  umsatz_pro_anfrage     numeric,
  umsatz_pro_termin      numeric,
  speed_to_lead_median_min numeric
)
language sql
stable
set search_path = ''
as $$
  with base as (
    select d.*,
           exists (select 1 from public.stage_history h where h.deal_id = d.id and h.to_stage = 'no_show') as had_no_show
      from public.deals d
     where d.pipeline = p_pipeline
       and (p_from is null or d.inquiry_at >= p_from)
       and (p_to   is null or d.inquiry_at <  p_to)
  ), agg as (
    select b.source,
           count(*)                                                       as anfragen,
           count(*) filter (where b.qualified_at is not null)             as vorqualifiziert,
           count(*) filter (where b.appointment_booked_at is not null)    as termine,
           count(*) filter (where b.consultation_held_at is not null)     as beratungen,
           count(*) filter (where b.had_no_show)                          as no_shows,
           count(*) filter (where b.stage = 'gewonnen')                   as abschluesse,
           coalesce(sum(b.revenue_eur) filter (where b.stage = 'gewonnen'), 0) as umsatz_eur,
           percentile_cont(0.5) within group (
             order by extract(epoch from b.first_response_at - b.inquiry_at) / 60
           ) filter (where b.first_response_at is not null)              as stl
      from base b
     group by rollup (b.source)
  )
  select a.source, a.anfragen, a.vorqualifiziert, a.termine, a.beratungen, a.no_shows, a.abschluesse,
         a.umsatz_eur,
         round(100.0 * a.termine     / nullif(a.anfragen, 0), 1),
         round(100.0 * a.beratungen  / nullif(a.termine, 0), 1),
         round(100.0 * a.abschluesse / nullif(a.beratungen, 0), 1),
         round(a.umsatz_eur / nullif(a.anfragen, 0), 2),
         round(a.umsatz_eur / nullif(a.termine, 0), 2),
         round(a.stl::numeric, 1)
    from agg a
   order by a.source nulls last;
$$;

-- =====================================================================
-- Views (security_invoker: RLS des Aufrufers gilt)
-- =====================================================================

-- "Heute zu tun": fällige und überfällige Aufgaben
create view public.v_todo with (security_invoker = true) as
select f.id as followup_id, f.owner_id, f.due_at, f.kind, f.attempt_no, f.template,
       f.due_at < now() as ueberfaellig,
       d.id as deal_id, d.pipeline, d.product, d.stage, d.appointment_at,
       c.id as contact_id,
       coalesce(nullif(trim(concat_ws(' ', c.first_name, c.last_name)), ''), c.company_name) as name,
       c.company_name, c.phone, c.email
  from public.followups f
  join public.deals d    on d.id = f.deal_id
  join public.contacts c on c.id = d.contact_id
  join public.advisors a on a.id = f.owner_id
 where f.status = 'offen'
   and f.due_at < (date_trunc('day', now() at time zone a.timezone) + interval '1 day') at time zone a.timezone
 order by f.due_at;

-- "Freitags-Dashboard": Wochenzahlen nach Ereignisdatum (Berliner Kalenderwoche)
create view public.v_weekly_report with (security_invoker = true) as
with ev as (
  select d.owner_id, d.pipeline, d.inquiry_at as ts, 'anfrage'::text as k, null::numeric as betrag,
         extract(epoch from d.first_response_at - d.inquiry_at) / 60 as stl
    from public.deals d
  union all
  select d.owner_id, d.pipeline, d.appointment_booked_at, 'termin', null, null
    from public.deals d where d.appointment_booked_at is not null
  union all
  select d.owner_id, d.pipeline, d.consultation_held_at, 'beratung', null, null
    from public.deals d where d.consultation_held_at is not null
  union all
  select d.owner_id, d.pipeline, d.won_at, 'abschluss', d.revenue_eur, null
    from public.deals d where d.won_at is not null
  union all
  select h.owner_id, d.pipeline, h.changed_at, 'no_show', null, null
    from public.stage_history h join public.deals d on d.id = h.deal_id
   where h.to_stage = 'no_show'
)
select ev.owner_id, ev.pipeline,
       date_trunc('week', ev.ts at time zone 'Europe/Berlin')::date as woche,
       count(*) filter (where k = 'anfrage')   as neue_anfragen,
       count(*) filter (where k = 'termin')    as termine_gebucht,
       count(*) filter (where k = 'beratung')  as beratungen,
       count(*) filter (where k = 'no_show')   as no_shows,
       count(*) filter (where k = 'abschluss') as abschluesse,
       coalesce(sum(betrag) filter (where k = 'abschluss'), 0) as umsatz_eur,
       round((percentile_cont(0.5) within group (order by stl) filter (where k = 'anfrage' and stl is not null))::numeric, 1)
         as speed_to_lead_median_min
  from ev
 group by ev.owner_id, ev.pipeline, date_trunc('week', ev.ts at time zone 'Europe/Berlin')::date;

-- Kampagnen-ROI: was kostet ein Lead, ein Termin, ein Kunde?
create view public.v_campaign_roi with (security_invoker = true) as
select k.id as campaign_id, k.owner_id, k.name, k.source, k.product, k.lead_magnet, k.spend_eur,
       coalesce(x.anfragen, 0)    as anfragen,
       coalesce(x.termine, 0)     as termine,
       coalesce(x.abschluesse, 0) as abschluesse,
       coalesce(x.umsatz_eur, 0)  as umsatz_eur,
       round(k.spend_eur / nullif(x.anfragen, 0), 2)    as kosten_pro_anfrage,
       round(k.spend_eur / nullif(x.termine, 0), 2)     as kosten_pro_termin,
       round(k.spend_eur / nullif(x.abschluesse, 0), 2) as kosten_pro_kunde,
       round(coalesce(x.umsatz_eur, 0) / nullif(k.spend_eur, 0), 2) as roas,
       coalesce(x.umsatz_eur, 0) - k.spend_eur          as ergebnis_eur
  from public.campaigns k
  left join lateral (
    select count(*)                                                    as anfragen,
           count(*) filter (where d.appointment_booked_at is not null) as termine,
           count(*) filter (where d.stage = 'gewonnen')                as abschluesse,
           sum(d.revenue_eur) filter (where d.stage = 'gewonnen')      as umsatz_eur
      from public.deals d
     where d.campaign_id = k.id
  ) x on true;

-- Sales-Cycle: wie lange von Anfrage bis Abschluss?
create view public.v_sales_cycle with (security_invoker = true) as
select d.owner_id, d.pipeline, d.product, d.source,
       count(*) as abschluesse,
       round(avg(extract(epoch from d.won_at - d.inquiry_at) / 86400)::numeric, 1) as tage_avg,
       round((percentile_cont(0.5) within group (order by extract(epoch from d.won_at - d.inquiry_at) / 86400))::numeric, 1) as tage_median
  from public.deals d
 where d.stage = 'gewonnen'
 group by d.owner_id, d.pipeline, d.product, d.source;

-- Welche Einwände kommen am häufigsten, und wie oft gewinnst du trotzdem?
create view public.v_objection_ranking with (security_invoker = true) as
select o.id as objection_id, o.owner_id, o.objection, o.response,
       count(dob.deal_id)                                          as genannt,
       count(dob.deal_id) filter (where dob.resolved)              as aufgeloest,
       count(dob.deal_id) filter (where d.stage = 'gewonnen')      as trotzdem_gewonnen,
       round(100.0 * count(dob.deal_id) filter (where d.stage = 'gewonnen')
             / nullif(count(dob.deal_id) filter (where d.stage in ('gewonnen', 'verloren')), 0), 1) as winrate_prozent
  from public.objections o
  left join public.deal_objections dob on dob.objection_id = o.id
  left join public.deals d on d.id = dob.deal_id
 group by o.id, o.owner_id, o.objection, o.response;

-- Top-Empfehlungsgeber: wen solltest du hegen und pflegen?
create view public.v_top_referrers with (security_invoker = true) as
select r.id as contact_id, r.owner_id,
       coalesce(nullif(trim(concat_ws(' ', r.first_name, r.last_name)), ''), r.company_name) as name,
       count(distinct c.id) as empfohlene_kontakte,
       count(d.id) filter (where d.stage = 'gewonnen') as daraus_abschluesse,
       coalesce(sum(d.revenue_eur) filter (where d.stage = 'gewonnen'), 0) as daraus_umsatz_eur
  from public.contacts r
  join public.contacts c on c.referred_by_contact_id = r.id
  left join public.deals d on d.contact_id = c.id
 group by r.id, r.owner_id, r.first_name, r.last_name, r.company_name;

-- =====================================================================
-- Row Level Security
-- =====================================================================
alter table public.advisors        enable row level security;
alter table public.segments        enable row level security;
alter table public.campaigns       enable row level security;
alter table public.contacts        enable row level security;
alter table public.deals           enable row level security;
alter table public.stage_history   enable row level security;
alter table public.activities      enable row level security;
alter table public.followup_rules  enable row level security;
alter table public.followups       enable row level security;
alter table public.objections      enable row level security;
alter table public.deal_objections enable row level security;

create policy advisors_self_select on public.advisors
  for select to authenticated using (id = (select auth.uid()));
create policy advisors_self_update on public.advisors
  for update to authenticated using (id = (select auth.uid())) with check (id = (select auth.uid()));

do $$
declare
  t text;
begin
  foreach t in array array[
    'segments', 'campaigns', 'contacts', 'deals', 'activities',
    'followup_rules', 'followups', 'objections', 'deal_objections'
  ] loop
    execute format(
      'create policy %I on public.%I for all to authenticated
         using (owner_id = (select auth.uid()))
         with check (owner_id = (select auth.uid()))',
      t || '_owner_all', t);
  end loop;
end;
$$;

-- Verlauf: nur lesen; geschrieben wird ausschließlich per Trigger
create policy stage_history_owner_select on public.stage_history
  for select to authenticated using (owner_id = (select auth.uid()));
create policy stage_history_owner_insert on public.stage_history
  for insert to authenticated with check (owner_id = (select auth.uid()));

-- Anonyme Nutzer haben hier nichts verloren
revoke all on all tables in schema public from anon;
revoke execute on function public.create_inquiry(text, text, text, text, public.product_line, public.lead_source, uuid, text, integer, jsonb, text, uuid, uuid) from anon;
revoke execute on function public.anonymize_contact(uuid) from anon;
revoke execute on function public.funnel_report(timestamptz, timestamptz, public.pipeline_type) from anon;
