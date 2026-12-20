# Vermögensberater-CRM: Datenbank-Kern (Supabase)

Pipeline, KPIs und Nachfass-Automatik für Kunden- und Recruiting-Vertrieb.
Abgeleitet aus der Lead-Gen-Fallstudie "Vanessa Schanetzky" (70 Anfragen,
29 Termine, 26.000 € in 12 Wochen), aber mit den Zahlen, die dort fehlen:
Werbekosten, Abschlussquote, No-Shows, Kosten pro Kunde.

## Was drin ist

| Baustein | Wofür |
|---|---|
| `deals` + `stage_history` | Pipeline: `anfrage` → `vorqualifiziert` → `termin_gebucht` → `beratung_erfolgt` → `in_entscheidung` → `gewonnen` / `verloren`, plus `nicht_erreicht` und `no_show`. Meilenstein-Zeitstempel setzt ein Trigger, auch beim Überspringen von Stufen. |
| `pipeline = 'recruiting'` | Partner-Gewinnung getrennt vom Kundenvertrieb, gleiche Mechanik. |
| `campaigns.spend_eur` | Echte Kosten pro Kampagne → `v_campaign_roi`: Kosten pro Anfrage, pro Termin, pro Kunde, ROAS. |
| `lead_source` | Pflichtfeld: Empfehlung, Kaltakquise, gekaufter Lead, Meta, Google, Social, Website, Bestandskunde, Event. |
| Speed-to-Lead | Erste ausgehende Aktivität setzt `first_response_at`. Median pro Woche/Quelle im Report. |
| `followup_rules` → `followups` | Nachfass-Ketten pro Stufe, automatisch erzeugt und beim Stufenwechsel abgeräumt. Termin-Erinnerungen relativ zum Termin, Neuberechnung beim Verschieben. Reaktivierung nach 3/14/30/90 Tagen, verlorene Deals nach 180 Tagen. |
| `v_todo` | "Heute zu tun": fällige und überfällige Aufgaben mit Telefonnummer. |
| `v_weekly_report` | Freitags-Dashboard: Anfragen, Termine, Beratungen, No-Shows, Abschlüsse, Umsatz, Speed-to-Lead pro Kalenderwoche. |
| `funnel_report(von, bis, pipeline)` | Funnel pro Quelle inkl. Summenzeile und allen Quoten. |
| `v_sales_cycle` | Tage von Anfrage bis Abschluss. |
| `objections` + `v_objection_ranking` | Einwand-Bibliothek mit Antworten, Häufigkeit und Win-Rate trotz Einwand. Startset für bKV ist dabei. |
| `contacts.referred_by_contact_id` + `v_top_referrers` | Wer bringt dir Empfehlungen, und was ist daraus geworden? |
| `segments` | Wunschkunden-Segmente mit Pain Points und Vorqualifizierungsfragen. Startsegment "Unternehmer ab 5 Mitarbeitern (bKV)". |
| DSGVO | Einwilligung mit Text, Kanal und Zeitpunkt. `anonymize_contact()` löscht personenbezogene Daten, die Zahlen bleiben für die Statistik. |
| Umsatz getrennt | `revenue_eur` (deine Provision), `contribution_monthly_eur` (Kundenbeitrag), `expected_revenue_eur` (Forecast). |

## Sicherheit

- RLS auf allen Tabellen: jeder Berater sieht und schreibt nur `owner_id = auth.uid()`.
- Trigger verhindern, dass ein Deal/Aktivität/Einwand auf Daten eines anderen Beraters zeigt.
- Views laufen mit `security_invoker`, `anon` hat keinen Zugriff.
- Neuer Supabase-User → automatisch Berater-Profil + Standard-Regeln, Segment und Einwände.

## Einspielen

```bash
# Supabase CLI, im Ordner crm/
supabase link --project-ref <neues-crm-projekt>
supabase db push
```

`supabase/demo_seed.sql` nur in einer Test-Instanz ausführen: legt einen Demo-Berater
mit 70 fiktiven Anfragen an, die die Fallstudien-Zahlen nachbauen.

## Neue Anfrage anlegen (App oder Formular)

```sql
select public.create_inquiry(
  p_first_name     => 'Max',
  p_last_name      => 'Muster',
  p_email          => 'max@firma.de',
  p_phone          => '0170 1234567',
  p_product        => 'bkv',
  p_campaign_id    => '<kampagne>',      -- oder p_source => 'empfehlung'
  p_company_name   => 'Muster GmbH',
  p_employee_count => 12,
  p_answers        => '{"ziel": "binden"}',
  p_consent_text   => 'Wortlaut der Einwilligung'
);
```

Dubletten (gleiche E-Mail, egal welche Schreibweise) landen am bestehenden Kontakt.
Für öffentliche Formulare aus einer Edge Function mit Service-Role und `p_owner_id` aufrufen.

## Tests

```bash
PGHOST=... PGPORT=... PGUSER=postgres ./tests/run.sh
```

Spielt einen Supabase-Auth-Stub, die Migration, die Demo-Daten und 10 Testblöcke
in eine frische Datenbank (Signup, Dubletten, Speed-to-Lead, kompletter
Pipeline-Lifecycle, Recruiting, RLS lesen/schreiben, DSGVO, anon-Sperre,
Fallstudien-Benchmark 70/29/41,4 %/26.000 €).
