-- =====================================================================
-- DEMO-Daten: baut die Zahlen aus der Fallstudie (70 Anfragen, 29 Termine,
-- 26.000 EUR Umsatz in 12 Wochen) nach, damit Dashboards sofort etwas
-- zeigen. Alle Personen sind fiktiv, das Werbebudget ist angenommen.
--
-- Nur lokal / in einer Test-Instanz ausführen (als postgres bzw. service_role),
-- niemals in der Produktivdatenbank.
-- =====================================================================
begin;

insert into auth.users (id, email, raw_user_meta_data)
values ('00000000-0000-0000-0000-00000000d3a0', 'demo@example.com', '{"full_name": "Demo Berater"}')
on conflict (id) do nothing;

do $$
declare
  v_owner    constant uuid := '00000000-0000-0000-0000-00000000d3a0';
  v_campaign uuid;
  v_seg      uuid;
  v_deal     uuid;
  v_start    timestamptz := date_trunc('day', now()) - interval '12 weeks';
  v_ref      uuid;
  i          int;
begin
  insert into public.segments (owner_id, name, description, pain_points)
  values (v_owner, 'Zahnärzte unter 45', 'Benchmark aus der Fallstudie',
          array['Keine Zeit', 'Viel Vertrauen nötig', 'Kontaktdaten bleiben privat'])
  returning id into v_seg;

  insert into public.campaigns (owner_id, name, source, segment_id, product, lead_magnet, starts_on, ends_on, spend_eur)
  values (v_owner, 'DEMO Meta: Zahnärzte < 45', 'meta_ads', v_seg, 'altersvorsorge',
          'Checkliste Praxisgründung & Absicherung', v_start::date, now()::date, 6000)
  returning id into v_campaign;

  -- 70 Anfragen, gleichmäßig über 12 Wochen verteilt
  for i in 1..70 loop
    insert into public.contacts (owner_id, first_name, last_name, email, profession, birth_year, segment_id,
                                 consent_at, consent_text, consent_channel)
    values (v_owner, 'Demo', 'Zahnarzt ' || i, 'demo.zahnarzt' || i || '@example.com', 'Zahnarzt',
            1982 + (i % 12), v_seg,
            v_start + (i - 1) * interval '1 day' * (84.0 / 70), 'Einwilligung Lead-Formular (Demo)', 'meta_ads')
    returning id into v_ref;

    insert into public.deals (owner_id, contact_id, product, campaign_id, inquiry_at)
    values (v_owner, v_ref, 'altersvorsorge', v_campaign,
            v_start + (i - 1) * interval '1 day' * (84.0 / 70))
    returning id into v_deal;

    -- automatische Erstreaktion nach 2 bis 21 Minuten
    insert into public.activities (owner_id, deal_id, contact_id, type, direction, subject, automated, occurred_at)
    select v_owner, d.id, d.contact_id, 'automation', 'ausgehend', 'KI-Erstantwort + Vorqualifizierung', true,
           d.inquiry_at + ((i % 20) + 2) * interval '1 minute'
      from public.deals d where d.id = v_deal;
  end loop;

  -- 29 Termine, gleichmäßig über die 70 Anfragen verteilt
  with ranked as (
    select d.id, d.inquiry_at, row_number() over (order by d.inquiry_at) as i
      from public.deals d where d.campaign_id = v_campaign
  ), booked as (
    select r.*, row_number() over (order by r.i) as j
      from ranked r
     where floor(r.i * 29 / 70.0) > floor((r.i - 1) * 29 / 70.0)
  ), held as (
    select b.*, row_number() over (order by b.j) as h
      from booked b where b.j not in (5, 15, 25)
  )
  update public.deals d
     set stage = case
                   when b.j in (5, 15, 25) then 'no_show'
                   when h.h <= 10          then 'gewonnen'
                   when h.h <= 18          then 'in_entscheidung'
                   else 'verloren'
                 end::public.deal_stage,
         qualified_at          = least(now(), b.inquiry_at + interval '1 hour'),
         appointment_booked_at = least(now(), b.inquiry_at + interval '2 hours'),
         appointment_at        = least(now(), b.inquiry_at + interval '3 days'),
         consultation_held_at  = case when b.j in (5, 15, 25) then null else least(now(), b.inquiry_at + interval '3 days') end,
         won_at                = case when h.h <= 10 then least(now(), b.inquiry_at + interval '18 days') end,
         lost_at               = case when h.h > 18 then least(now(), b.inquiry_at + interval '10 days') end,
         lost_reason           = case when h.h > 18 then 'Bleibt bei bisherigem Berater (Demo)' end,
         revenue_eur           = case when h.h <= 10 then 2600 end,
         expected_revenue_eur  = case when h.h between 11 and 18 then 2600 end
    from booked b
    left join held h on h.id = b.id
   where d.id = b.id;

  -- 41 ohne Termin: Hälfte nicht erreicht, Rest verloren
  update public.deals d
     set stage   = case when (extract(epoch from d.inquiry_at)::bigint / 3600) % 2 = 0
                        then 'nicht_erreicht' else 'verloren' end::public.deal_stage,
         lost_at = case when (extract(epoch from d.inquiry_at)::bigint / 3600) % 2 = 1
                        then least(now(), d.inquiry_at + interval '5 days') end
   where d.campaign_id = v_campaign and d.stage = 'anfrage';

  -- Eine Empfehlungskette: ein Bestandskunde empfiehlt zwei Kollegen
  select d.contact_id into v_ref from public.deals d
   where d.campaign_id = v_campaign and d.stage = 'gewonnen' order by d.inquiry_at limit 1;

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform public.create_inquiry('Demo', 'Empfehlung A', 'demo.empf.a@example.com', null, 'altersvorsorge',
                                'empfehlung', null, null, null, '{}'::jsonb, 'Einwilligung telefonisch (Demo)', v_ref, v_owner);
  perform public.create_inquiry('Demo', 'Empfehlung B', 'demo.empf.b@example.com', null, 'altersvorsorge',
                                'empfehlung', null, null, null, '{}'::jsonb, 'Einwilligung telefonisch (Demo)', v_ref, v_owner);

  -- Einwände an verlorenen und gewonnenen Deals
  insert into public.deal_objections (deal_id, objection_id, owner_id, resolved)
  select d.id, o.id, v_owner, d.stage = 'gewonnen'
    from public.deals d
    join public.objections o on o.owner_id = v_owner and o.objection = 'Keine Zeit'
   where d.campaign_id = v_campaign and d.stage in ('gewonnen', 'verloren') and d.consultation_held_at is not null;
end;
$$;

commit;
