# Projekt: MitarbeiterPlus – bKV Sales Landing Page

Statische Sales-Landing-Page für das bKV-Angebot (betriebliche Krankenversicherung) **eines Kunden von Steven**. Ziel: Unternehmer mit >5 Mitarbeitern zur Terminbuchung für einen kostenlosen Google-Meet-Call bewegen.

## Rollen (Stand: Dezember 2026)

- **Steven** baut und betreut die Seite. Er ist **kein** gebundener Vermittler mehr (auch nicht mehr für die DVAG) und verkauft **selbst keine bKV mehr**.
- **Der Kunde** (Name/Firma noch offen, siehe TODOs) ist der eigentliche Anbieter der bKV-Beratung. Alle Angebots-, Vertriebs- und Pflichtangaben auf der Seite beziehen sich auf **ihn**, nicht auf Steven.
- Texte nie so formulieren, als wäre Steven der Berater oder Vermittler.

## Angebot (des Kunden)

- Kostenloser Google-Meet-Call + dauerhafte Betreuung
- Zielgruppe: Unternehmer, die Mitarbeiter gewinnen und/oder binden wollen
- Vertriebsform: **offen, muss mit dem Kunden geklärt werden** (gebundener Vertreter/Handelsvertreter oder Makler). Bis dahin gilt die vorsichtige Variante: Texte dürfen "unabhängig/Anbietervergleich" **nicht** suggerieren.
- USP: Von unzufriedenen zu begeisterten Mitarbeitern in 30 Tagen
- Pricing: Beratung kostenlos, danach variabel je nach Mitarbeiteranzahl & freiem Budget für steuerfreien Sachbezug
- Booking-Link (an allen CTAs verlinkt): https://calendar.app.google/aeGAt8DKvBZdj5HR9 (prüfen, ob das der Kalender des Kunden ist oder noch Stevens alter Link)

## Struktur

- `index.html`: alle 7 Sektionen: Hero, Pain-Block, 3 Vorteile, Social Proof, Pricing, FAQ, Final CTA
- `styles.css`: Design-Tokens (Farben/Radius) als CSS-Variablen in `:root`, mobile-first Media-Queries ab 640px/1024px
- `script.js`: FAQ-Accordion (einziges JS-Feature)
- `impressum.html`, `datenschutz.html`: rechtliche Pflichtseiten, im Footer von `index.html` verlinkt

Kein Build-Tooling, keine Dependencies. Einfach `index.html` öffnen oder per beliebigem Static-Host (Netlify, Vercel, GitHub Pages) deployen.

## Design

Dunkles Theme, einheitliche Akzentfarbe Gold `#C9AA22` (Variable `--gold` in `styles.css:9`) auf dunklem Anthrazit-Hintergrund; ersetzt die frühere Pastell-Gradient-Version (Mint/Lavendel/Koralle). Folgt der globalen Stil-Vorgabe aus `C:\Claude\CLAUDE.md` (Akzentfarbe #C9AA22, dunkles Theme, mobile-first), hier zusätzlich bewusst "laut/dynamisch" über große Headlines in der Akzentfarbe statt über visuelle Unordnung.

## Git-Workflow

Zwei Branches, bewusst schlank gehalten:

- **`main`**: Produktions-Branch. Nur fertige, getestete Merges. Verbunden mit Netlify "Production branch" → das ist die Live-Domain.
- **`develop`**: täglicher Arbeits-Branch. Hier passiert die eigentliche Arbeit, Standard ist direktes Committen. Verbunden mit Netlify "Branch deploy" → eigene Vorschau-URL zum Testen vor dem Go-Live.

Ablauf: Auf `develop` arbeiten und testen (lokal + Netlify-Branch-Preview) → wenn fertig & getestet: Merge `develop` → `main` → Netlify deployed automatisch live.

Für größere/riskantere Änderungen optional ein kurzlebiger Feature-Branch von `develop` (z.B. `feature/pricing-update`), der per Merge zurück in `develop` geht. Kein Zwang, nur bei Bedarf.

**Nie direkt auf `main` committen.**

## Offene TODOs vor Live-Gang

- **Kundendaten klären**: Name/Firma, Anschrift, Kontakt, Vermittlerstatus (gebundener Vertreter oder Makler), Vermittlerregisternummer, zuständige IHK. Ohne diese Angaben **nicht live gehen**.
- **Impressum & Datenschutz komplett auf den Kunden umstellen** (siehe Abschnitt "Rechtliches"). Die aktuellen DVAG-Daten sind veraltet.
- **`index.html:102`** (Social Proof, "Direkter Draht zum Versicherer ... Als Handelsvertreter"): nur stehen lassen, wenn der Kunde tatsächlich Handelsvertreter ist, sonst umformulieren.
- **Social Proof (`index.html`, Abschnitt "SOCIAL PROOF")**: enthält aktuell nur generische, neutrale Trust-Signale (IDD-konforme Beratung, §3 Nr. 34 EStG, direkter Draht zum Versicherer, kein Risiko). Bewusst **keine** erfundenen Kundenstimmen. Sobald echte Testimonials, Kundenlogos oder Kennzahlen des Kunden vorliegen, hier ergänzen.
- Footer um echten Firmennamen/Adresse des Kunden erweitern, falls "MitarbeiterPlus" nur Arbeitstitel ist.

## Rechtliches (Impressum/Datenschutz)

**Status: VERALTET.** `impressum.html` und `datenschutz.html` enthalten noch die Daten der DVAG-Hauptgeschäftsstelle Dieter Pfleghardt (Achtelstr. 8, 91245 Simmelsdorf, Quelle: dvag.de/dieter.pfleghardt/impressum.html). Diese wurden übernommen, als Steven noch gebundener Vertreter dieser Geschäftsstelle war. Das trifft nicht mehr zu, und die Seite gehört inzwischen zum Angebot seines Kunden.

Betroffene Stellen:

- `impressum.html`: Verantwortliche Stelle, Kontakt (`Dieter.Pfleghardt@dvag.de`), Vermittlerstatus-Absatz ("gebundener Vertreter ... für die DVAG"), Zweck-Absatz ("im Rahmen der Tätigkeit als gebundener Versicherungsvertreter")
- `datenschutz.html`: Verantwortlicher inkl. Telefon/E-Mail

Was bleiben kann: Die Datenschutzerklärung ist auf das technische Setup dieser Seite zugeschnitten (Netlify-Hosting, Google-Calendar-Booking-Link, kein Tracking/keine Cookies). Dieser Teil gilt weiter; nur der Verantwortliche muss getauscht werden. Falls der Booking-Link auf einen anderen Kalender umzieht, den entsprechenden Absatz anpassen.

**TODO vor echtem Go-Live**: Pflichtangaben des Kunden (Vermittlerstatus, Registernummer, Aufsichtsbehörde/IHK, ggf. Schlichtungsstellen) von einem Anwalt oder der Compliance seines Hauses gegenchecken lassen. Fehlerhafte Pflichtangaben bei Versicherungsvermittlern sind ein klassischer Abmahn-Grund.
