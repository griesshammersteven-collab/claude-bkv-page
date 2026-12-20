-- Verhaltenstests für das CRM-Schema. Läuft nach Migration + demo_seed.
-- Jeder Block bricht mit Fehler ab, wenn eine Erwartung nicht stimmt.
\set ON_ERROR_STOP 1

-- Zwei echte Berater anlegen (Signup-Trigger)
insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-00000000000a', 'a@example.com', '{"full_name": "Berater A"}'),
  ('00000000-0000-0000-0000-00000000000b', 'b@example.com', '{}');

-- 1) Signup legt Berater + Defaults an
do $$
begin
  assert (select count(*) from public.advisors where id in ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b')) = 2, 'advisors fehlen';
  assert (select full_name from public.advisors where id = '00000000-0000-0000-0000-00000000000b') = 'b@example.com', 'Fallback-Name falsch';
  assert (select count(*) from public.followup_rules where owner_id = '00000000-0000-0000-0000-00000000000a') = 22, 'Regeln fehlen';
  assert (select count(*) from public.segments   where owner_id = '00000000-0000-0000-0000-00000000000a') = 1, 'Segment fehlt';
  assert (select count(*) from public.objections where owner_id = '00000000-0000-0000-0000-00000000000a') = 7, 'Einwände fehlen';
  raise notice 'OK 1 Signup + Defaults';
end $$;

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';

-- 2) Anfrage per RPC: Quelle aus Kampagne, Erstkontakt-Aufgaben, Dublettenschutz
do $$
declare
  v_camp uuid; v_deal uuid; v_deal2 uuid; v_n int;
begin
  insert into public.campaigns (name, source, product, spend_eur) values ('bKV LinkedIn', 'meta_ads', 'bkv', 500)
  returning id into v_camp;

  v_deal := public.create_inquiry('Max', 'Muster', 'Max@Firma.de', '0170 1', 'bkv', null, v_camp,
                                  'Muster GmbH', 12, '{"mitarbeiter": 12}'::jsonb, 'Ich willige ein ...');
  assert (select source from public.deals where id = v_deal) = 'meta_ads', 'Quelle nicht aus Kampagne übernommen';
  assert (select count(*) from public.followups where deal_id = v_deal and kind = 'erstkontakt' and status = 'offen') = 2, 'Erstkontakt-Aufgaben fehlen';
  assert (select due_at - d.inquiry_at from public.followups f join public.deals d on d.id = f.deal_id
           where f.deal_id = v_deal and f.attempt_no = 1) = interval '5 minutes', 'Erstkontakt nicht nach 5 Minuten fällig';
  assert (select consent_at is not null from public.contacts c join public.deals d on d.contact_id = c.id where d.id = v_deal), 'Einwilligung nicht gespeichert';

  -- gleiche Mail, andere Schreibweise: kein zweiter Kontakt
  v_deal2 := public.create_inquiry('Max', 'Muster', 'max@firma.de', null, 'pkv', 'empfehlung');
  select count(*) into v_n from public.contacts where lower(email) = 'max@firma.de';
  assert v_n = 1, 'Dublette angelegt';
  assert (select contact_id from public.deals where id = v_deal2) = (select contact_id from public.deals where id = v_deal), 'Deal nicht am selben Kontakt';
  raise notice 'OK 2 create_inquiry';
end $$;

-- 3) Speed-to-Lead + Aufgaben abhaken
do $$
declare v_deal uuid;
begin
  select id into v_deal from public.deals where product = 'bkv' and owner_id = auth.uid();
  insert into public.activities (deal_id, type, direction, outcome, occurred_at)
  values (v_deal, 'anruf', 'ausgehend', 'erreicht', (select inquiry_at + interval '3 minutes' from public.deals where id = v_deal));
  assert (select first_response_at - inquiry_at from public.deals where id = v_deal) = interval '3 minutes', 'Speed-to-Lead falsch';
  assert (select count(*) from public.followups where deal_id = v_deal and kind = 'erstkontakt' and status = 'erledigt') = 2, 'Erstkontakt nicht abgehakt';
  -- zweite ausgehende Aktivität ändert first_response_at nicht
  insert into public.activities (deal_id, type, direction, occurred_at) values (v_deal, 'email', 'ausgehend', now() + interval '1 hour');
  assert (select first_response_at - inquiry_at from public.deals where id = v_deal) = interval '3 minutes', 'first_response_at überschrieben';
  raise notice 'OK 3 Speed-to-Lead';
end $$;

-- 4) Stufen überspringen, Termin-Erinnerungen, Verschieben, No-Show, Abschluss
do $$
declare v_deal uuid; v_t timestamptz := date_trunc('minute', now()) + interval '5 days';
begin
  select id into v_deal from public.deals where product = 'bkv' and owner_id = auth.uid();

  update public.deals set stage = 'termin_gebucht', appointment_at = v_t where id = v_deal;
  assert (select qualified_at is not null and appointment_booked_at is not null from public.deals where id = v_deal), 'Meilensteine nicht nachgezogen';
  assert (select count(*) from public.followups where deal_id = v_deal and status = 'offen' and stage_at_creation = 'anfrage') = 0, 'alte Aufgaben nicht abgeräumt';
  assert (select array_agg(due_at order by due_at) from public.followups where deal_id = v_deal and status = 'offen' and kind = 'termin_erinnerung')
         = array[v_t - interval '1 day', v_t - interval '2 hours'], 'Termin-Erinnerungen falsch';

  update public.deals set appointment_at = v_t + interval '2 days' where id = v_deal;
  assert (select min(due_at) from public.followups where deal_id = v_deal and status = 'offen' and kind = 'termin_erinnerung')
         = v_t + interval '1 day', 'Erinnerung nach Verschieben nicht neu berechnet';
  assert (select count(*) from public.followups where deal_id = v_deal and status = 'offen') = 2, 'Doppelte Erinnerungen';

  update public.deals set stage = 'no_show' where id = v_deal;
  assert (select count(*) from public.followups where deal_id = v_deal and status = 'offen' and kind = 'no_show_rettung') = 2, 'No-Show-Rettung fehlt';
  update public.deals set stage = 'termin_gebucht', appointment_at = v_t + interval '7 days' where id = v_deal;
  update public.deals set stage = 'gewonnen', revenue_eur = 1800, contribution_monthly_eur = 420 where id = v_deal;
  assert (select won_at is not null and consultation_held_at is not null from public.deals where id = v_deal), 'won_at/consultation fehlt';
  assert (select count(*) from public.stage_history where deal_id = v_deal) = 5, 'Verlauf unvollständig';

  -- zurück in die Pipeline -> won_at wird geleert
  update public.deals set stage = 'in_entscheidung' where id = v_deal;
  assert (select won_at is null from public.deals where id = v_deal), 'won_at nicht geleert';
  update public.deals set stage = 'gewonnen' where id = v_deal;

  assert (select no_shows from public.funnel_report() where source = 'meta_ads') = 1, 'No-Show im Report fehlt';
  assert (select abschluesse from public.funnel_report() where source = 'meta_ads') = 1, 'Abschluss im Report fehlt';
  raise notice 'OK 4 Pipeline-Lifecycle';
end $$;

-- 5) Recruiting-Pipeline sauber getrennt
do $$
declare v_deal uuid;
begin
  v_deal := public.create_inquiry('Lisa', 'Neu', 'lisa@example.com', null, 'recruiting', 'social_organisch');
  assert (select pipeline from public.deals where id = v_deal) = 'recruiting', 'Recruiting-Pipeline nicht gesetzt';
  assert (select count(*) from public.funnel_report(p_pipeline => 'recruiting') where source is null and anfragen = 1) = 1, 'Recruiting-Report falsch';
  begin
    insert into public.deals (contact_id, pipeline, product, source)
    select contact_id, 'recruiting', 'bkv', 'website' from public.deals where id = v_deal;
    raise exception 'Mischung Recruiting/Produkt wurde akzeptiert';
  exception when check_violation then null;
  end;
  raise notice 'OK 5 Recruiting';
end $$;

-- 6) RLS: B sieht nichts von A und kann nicht auf A-Daten zeigen
set request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000b';
do $$
declare v_foreign_contact uuid := (select id from public.contacts limit 1);
begin
  assert (select count(*) from public.deals) = 0, 'B sieht fremde Deals';
  assert (select count(*) from public.contacts) = 0, 'B sieht fremde Kontakte';
  assert (select count(*) from public.v_todo) = 0, 'B sieht fremde Aufgaben';
  assert (select count(*) from public.v_campaign_roi) = 0, 'B sieht fremde Kampagnen';
  assert coalesce((select anfragen from public.funnel_report() where source is null), 0) = 0, 'B sieht fremden Funnel';
  raise notice 'OK 6a RLS lesen';
end $$;

reset role;
do $$
declare v_a_contact uuid := (select id from public.contacts where owner_id = '00000000-0000-0000-0000-00000000000a' limit 1);
begin
  perform set_config('test.a_contact', v_a_contact::text, false);
end $$;
set role authenticated;

do $$
begin
  begin
    insert into public.deals (contact_id, product, source) values (current_setting('test.a_contact')::uuid, 'bkv', 'website');
    raise exception 'B konnte Deal auf A-Kontakt anlegen';
  exception when raise_exception then
    if sqlerrm like 'B konnte%' then raise; end if;
  end;
  begin
    insert into public.contacts (owner_id, first_name) values ('00000000-0000-0000-0000-00000000000a', 'Einschleuser');
    raise exception 'B konnte Kontakt für A anlegen';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.anonymize_contact(current_setting('test.a_contact')::uuid);
    raise exception 'B konnte A-Kontakt anonymisieren';
  exception when raise_exception then
    if sqlerrm like 'B konnte%' then raise; end if;
  end;
  raise notice 'OK 6b RLS schreiben';
end $$;

-- 7) DSGVO-Anonymisierung (als A)
set request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
do $$
declare v_c uuid; v_deals int;
begin
  select contact_id into v_c from public.deals where product = 'bkv';
  select count(*) into v_deals from public.deals where contact_id = v_c;
  perform public.anonymize_contact(v_c);
  assert (select email is null and phone is null and first_name is null and anonymized_at is not null
            from public.contacts where id = v_c), 'PII nicht gelöscht';
  assert (select count(*) from public.activities where contact_id = v_c and body is not null) = 0, 'Aktivitätstexte nicht gelöscht';
  assert (select count(*) from public.deals where contact_id = v_c) = v_deals, 'Deals für Statistik verloren';
  assert (select umsatz_eur from public.funnel_report() where source = 'meta_ads') = 1800, 'Umsatz nach Anonymisierung weg';
  raise notice 'OK 7 DSGVO';
end $$;

-- 8) anon kommt an nichts ran
reset role;
set role anon;
do $$
begin
  begin
    perform 1 from public.deals;
    raise exception 'anon darf deals lesen';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.create_inquiry('x', 'y', null, null, 'bkv', 'website');
    raise exception 'anon darf create_inquiry';
  exception when insufficient_privilege then null;
  end;
  raise notice 'OK 8 anon gesperrt';
end $$;
reset role;

-- 9) Demo-Benchmark entspricht der Fallstudie
set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-00000000d3a0';
do $$
declare r record;
begin
  select * into r from public.funnel_report() where source = 'meta_ads';
  assert r.anfragen = 70 and r.termine = 29 and r.umsatz_eur = 26000, 'Demo-Zahlen weichen ab';
  assert r.quote_anfrage_termin = 41.4, 'Quote Anfrage->Termin nicht 41,4 %';
  assert (select max(woche) from public.v_weekly_report) <= (now() at time zone 'Europe/Berlin')::date, 'Ereignisse in der Zukunft';
  raise notice 'OK 9 Fallstudien-Benchmark';
end $$;
reset role;

\echo ALLE TESTS GRUEN
