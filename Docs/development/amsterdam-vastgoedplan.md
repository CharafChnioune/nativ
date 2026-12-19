# Vastgoed en inkoop vanuit Amsi Nativ

Praktijkhandleiding en bouwplan voor de Amsterdamse projectleider • 19 december 2026

**Begin in de projectchat.** Stel een gerichte bronvraag, maak een bewerkbaar concept met een team en laat bevindingen controleren tegen het dossier. Voor een concrete aanbesteding blijven de bevoegde inkoper, jurist en budgethouder verantwoordelijk voor hun besluiten. Voor bouwveiligheid en vergunningen is ook de beoordeling van de betrokken vakdeskundigen en het bevoegd gezag nodig.

Het [inkooponderzoek](amsterdam-inkooponderzoek.md) behandelt onder meer de route, raming, het mandaat, de Gids Proportionaliteit en uitzonderingen. De [vastgoedbijlage](amsterdam-vastgoedonderzoek.md) volgt het gebouw van opname en ontwerp tot overdracht, inclusief veiligheidsvragen, maatvoering en licenties. Deze bijlagen zijn gedateerde onderzoeksnotities. De app zoekt rechtstreeks in de onderliggende publicaties.

## 1. Eén bron gebruiken in een gesprek en in een team

1. Kies in de gewone chat **+ → Tools → Openbare bronnen**. Het invoerveld krijgt een bewerkbaar voorbeeld of de bestaande vraag met het voorvoegsel `/bronnen`. Los `/bronnen` toont alle codes. Een model en actieve server blijven nodig voor de normale chatbediening. Het commando zelf zoekt zonder modelaanroep.
2. Stel bijvoorbeeld `/bronnen [aw] artikelen 2.13 2.14 2.15 2.16 2.18`. Open de links en vraag in hetzelfde gesprek hoe opties en percelen in jouw raming moeten terugkomen. Gebruik bij een juridische conclusie de juiste peildatum.
3. Maak in **Agent Studio → Vastgoed & inkoop** een team. Een bestaand team kan ook een blok **Openbare bronnen doorzoeken** gebruiken. Zet dezelfde opdracht in dat blok. Een kale `/bronnen` gebruikt in Studio de teamopdracht. Verbind de uitgang rechtstreeks met de beoordelaar die de oorspronkelijke tekst moet lezen.
4. Via de tool `search_sources` kan het model ook zelf zoektermen kiezen. Geef een broncode om verwisseling van bijvoorbeeld artikel 5.4 uit verschillende wetten te voorkomen. Alleen een expliciet commando of een vast zoekblok garandeert dat de zoekactie plaatsvindt.
5. Koppel voor de acht projectteams een chat met een specifiek vrijgegeven project. Stel de toegestane lees- en schrijfmap in. **Test** werkt met fictieve tooluitvoer. **Start** leest het dossier en kan met toestemming schrijven. In **Uitvoering** staan de resultaten per stap en de schrijfbewijzen.

| Praktijkvraag | Tekst voor chat of toolblok |
| --- | --- |
| Welk voorschrift behandelt referenties? | `/bronnen [gids] voorschriften 3.5F 3.5G` |
| Welke risico’s en aansprakelijkheid horen in de overeenkomst? | `/bronnen [gids] voorschriften 3.9A 3.9D` |
| Wie wijst ARW en Gids aan? | `/bronnen [besluit] artikelen 10 11` |
| Hoe zit de Amsterdamse inkooptabel in elkaar? | `/bronnen [amsterdam] pagina 33` |
| Wat geldt voor een decentrale overheid? | `/bronnen [eu] klassieke overheid` |
| Valt de wijziging onder een uitzondering? | `/bronnen [aw] artikelen 2.163a 2.163b 2.163c 2.163d 2.163e 2.163f 2.163g` |
| Welk niveau geldt voor verbouw? | `/bronnen [bbl] artikelen 5.4 5.5` |
| Welke participatie is bij een Amsterdamse BOPA nodig? | `/bronnen [participatie] artikel 2` |

Een antwoord bestaat uit zoekfragmenten. In een volgende chatbeurt kan een model de gevonden tekst verwerken. De normale instellingen voor modelkeuze, eventuele rekenhulp van een gekoppelde Mac, opslag van gesprekken en teamsynchronisatie blijven gelden. Een bronvraag in de chat is een nieuwe controle. Een oude teamuitvoering houdt haar eigen versies. Controleer bij een vervolg dus of de versies overeenkomen.

## 2. Wat de teams maken

| Team | Wat je aanlevert | Bewerkbaar resultaat en controlevraag |
| --- | --- | --- |
| Inkooproute en raming | Opdracht, maximale looptijd, percelen, prijspeil, opties, inhuur, raamcontracten en krediet | Raming en beslisnotitie. Zijn opdrachtwaarde, budget en mandaat apart verantwoord? |
| Bestek verbouwing | Opname, tekeningen, gebruikerswensen, demarcatie, onderzoeken, contractkeuze, fasering en oplevereisen | Conceptbestek en afzonderlijke meetstaat met identieke postnummers. Is per prestatie duidelijk hoe en door wie deze wordt getoetst? |
| Dossiertoets | Leidraad, bestek, PvE, selectie, prijsblad, planning, overeenkomst, bijlagen en wijzigingen | Documentenregister en toetsmatrix met vervangende tekst. Welke eisen zijn strijdig, onbewezen of onvoldoende gemotiveerd? |
| Nota van Inlichtingen | Vragen, eerdere antwoorden, stukken en termijnen | Geanonimiseerd concept met wijzigingsregister en gevolgen voor planning en gelijke informatievoorziening. |
| Onderhoud en MJOP | Objecten, contractgrenzen, conditie, storingen, resterende levensduur, kosten en energiegegevens | Meerjarenplanning met ingreep, risico, bundelkansen en kosten per jaar. Waar is een inspectie nodig? |
| Vergunningen | Locatie, functie, bezetting, bouwactiviteiten en beschikbare locatiecheck | Actielijst met verantwoordelijke, afhankelijkheden, aanvraag- of meldmoment en vrijgavebewijs. |
| Meer- en minderwerk | Contract, uitvraag, wijzigingenregister, instructies en offertes | Register met nettoverschil, cumulatief effect, contractuele aanspraak, wettelijke grondslag en open mandaatvraag. |
| Oplevering | Eisen, keuringsrapporten, revisies, garanties en onderhoudsinstructies | Conceptproces-verbaal, restpunten en overdracht. Is veilig gebruik afzonderlijk beoordeeld van betaling en aanvaarding? |

De teams gebruiken afgebakende zoekvragen, bronbeoordeling, dossierlezing, een schrijver en een tweede controle van het concept. Per controle gaan maximaal drie sets openbare bronfragmenten naar het model. De beoordelaar krijgt de originele passages. De controle kan door hetzelfde MLX-model gebeuren en is geen onafhankelijke menselijke toets. Opgeslagen persoonlijke herinneringen staan uit in deze sjablonen. De gebruiker kan de rollen, verbindingen, modellen en toolrechten aanpassen.

De vaste bewaarstap `/bewaar Bestek-verbouwing.md` gebruikt de hele tekst van precies één rechtstreeks verbonden schrijver. Amsi voegt de conceptstatus, de dekkingsmelding en een lijst met gevonden bronnen toe. De lijst is geen bewijs dat elke bewering wordt gedragen door de genoemde teksten. De bestandsnaam krijgt een uitvoeringsnummer. De gewone schrijfcontrole verifieert de inhoud. Bij te grote uitvoer vraagt de stap om opsplitsen. Deze versie levert Markdown. Een meetstaat blijft te controleren aan de hand van de tekeningen.

## 3. Welke kennis wordt bijgewerkt?

| Codes | Publicaties | Behandeling |
| --- | --- | --- |
| `aw`, `besluit`, `bbl`, `ow` | [Aanbestedingswet 2012](https://wetten.overheid.nl/BWBR0032203), [Aanbestedingsbesluit](https://wetten.overheid.nl/BWBR0032919), [Bbl](https://wetten.overheid.nl/BWBR0041297), [Omgevingswet](https://wetten.overheid.nl/BWBR0037885) | [KOOP Basiswettenbestand](https://www.koopoverheid.nl/officiele-overheidspublicaties/wet--en-regelgeving/basiswettenbestand). Selecteer de actuele XML-versie op inwerkingtreding én zichtbaarheid, controleer SHA-512 en indexeer de geldende artikelen. |
| `gids`, `arw`, `eu` | [Gids Proportionaliteit](https://www.pianoo.nl/nl/regelgeving/document/12664/gids-proportionaliteit), [ARW 2016](https://www.pianoo.nl/nl/regelgeving/aanbestedingsreglement-werken-2016-arw-2016), [drempelbedragen](https://www.pianoo.nl/nl/regelgeving/drempelbedragen-europees-aanbesteden) | Lees de gepubliceerde bijlage of de actuele tabel. Controleer de wettelijke aanwijzing en toepasselijkheid afzonderlijk. |
| `amsterdam`, `social` | [Amsterdamse inkoopnota](https://openresearch.amsterdam/nl/page/111758/opdrachtgeven-en-inkopen-met-invloed) en [leidraad sociaal opdrachtgeverschap](https://openresearch.amsterdam/image/2023/3/20/leidraad_sociaal_opdrachtgeverschap.pdf) | De nota volgt de download op de publicatiepagina. De leidraad is een vaste achtergrondpublicatie. Toets actualiteit en toepassing bij Bureau Social Return. |
| `mandaat`, `bibob`, `participatie` | [Mandaatbesluit](https://lokaleregelgeving.overheid.nl/CVDR699830), [Bibob-beleidsregel](https://lokaleregelgeving.overheid.nl/CVDR722605), [adviesrecht en participatie](https://lokaleregelgeving.overheid.nl/CVDR684242) | Neem de gepubliceerde versie met geldigheid tot heden en verwijs naar de versie en vindplaats. Feitelijke bevoegdheden en projectomstandigheden blijven te controleren. |
| `vergunning`, `asbest` | IPLO over [technische bouwactiviteit](https://iplo.nl/regelgeving/regels-voor-activiteiten/technische-bouwactiviteit/plichten/vergunning-bouwactiviteit/) en [asbestinventarisatie](https://iplo.nl/regelgeving/regels-voor-activiteiten/sloopactiviteit/asbestinventarisatieplicht/) | Officiële uitleg. Controleer de onderliggende regels en het [Omgevingsloket](https://omgevingswet.overheid.nl/) per adres en activiteit. |

**Actualiteit.** Het eerste bronblok van iedere echte teamuitvoering en de eerste zoekactie per chatopdracht controleren de vaste openbare lijst. Gelijktijdige aanvragen delen de lopende controle. De app gebruikt directe HTTPS-verzoeken, versiemanifesten en waar beschikbaar voorwaardelijke verzoeken. De zoektermen worden op de Mac verwerkt. Bij een mislukte controle verschijnt een waarschuwing en eventueel de laatste bruikbare kopie met de vorige controledatum. Een nieuwe opdracht controleert opnieuw. Een veranderde of verlopen versie van de Amsterdamse tabel verliest de vooraf gecontroleerde toelichting bij de bedragen.

**Waarom rechtstreeks ophalen?** De uitgever levert een wetstekst met versiegegevens of een pdf met paginanummers. Dat maakt het resultaat beter controleerbaar. [Firecrawl](https://docs.firecrawl.dev/features/scrape) gebruikt standaard een cachevenster van twee dagen. Een eventuele latere terugvaloptie kan alleen openbare publicatie-URL’s met `maxAge: 0` gebruiken en moet de inhoud en datum alsnog valideren. De huidige bronfunctie gebruikt geen Firecrawl, API-sleutel of externe zoekmachine. Bestaande webtools staan los hiervan.

**Bewaren.** Elke Mac bewaart eigen openbare bestanden per inhoudsversie in `~/Library/Application Support/io.github.charafchnioune.nativ/PublicSources/v1`. Een JSON-bestand per uitvoerings-ID registreert versies en mislukkingen. De broncache bevat geen zoekvragen of projectbestanden. Normale chats en uitvoeringslogs kunnen die wel bevatten. De bestandsverzameling en versiegegevens worden niet automatisch overgedragen tussen de Macs. Een hervatting op een andere Mac kan andere versies aantreffen. Vergelijk bij een overdracht de getoonde versies. Oude versies blijven voorlopig lokaal bewaard.

**Dossiergrenzen.** Gebruik uitsluitend een daartoe vrijgegeven projectmap op een daarvoor toegestane Mac. Bestanden worden alleen gelezen met de rechten van het project, `studio_dossier`, `search_files` én `read_file`. De stap `/dossier` behandelt maximaal 64 bestanden per keer, maximaal 20 MiB per bestand en 100 MiB per reeks. Voor de volgende reeks voeg je een blok `/dossier 64` toe en verbind je het ook met de beoordelaars. Houd de map intussen ongewijzigd. De tekstselectie heeft een eigen omvangslimiet. Afkapping, onleesbare en overgeslagen bestanden worden gemeld. Verborgen en uitgesloten bestanden kunnen buiten de telling vallen. Scans, details van tekeningen en tabellen vragen handmatige controle. Losse [NEN-normteksten](https://www.nen.nl/nen-naam-logo-auteursrecht) en beschermde besteksbibliotheken horen zonder passende rechten buiten deze map. De herkenning van losse normen is een hulpmiddel en geen sluitende licentietoets.

## 4. Proef vóór gebruik op een echt dossier

Gebruik een kopie van het [fictieve buurthuisdossier](oefenproject-buurthuis/01-opdracht.md) met de vier bestanden uit dezelfde map. Houd de uitvoer buiten de invoermap of gebruik per proef een schone kopie. Neem voor de voorbereiding alleen de eerste drie stukken en voor het uitvoeringsscenario ook het vierde. Gebruik geen gemeentelijke persoonsgegevens voor de proef.

| Controle | Verwacht resultaat |
| --- | --- |
| Route | € 18.000 + € 66.000 + € 63.500 + € 5.000 optie = € 152.500 excl. btw. Verschil met het opgegeven budget is € 3.500. Op basis van de [Amsterdamse standaardtabel](https://openresearch.amsterdam/image/2026/1/6/2026_opdrachtgeven_en_inkopen_met_invloed_jan_2026-155174687.pdf#page=33) raakt dit werk de meervoudig onderhandse route. Onderzoek eerst raamcontract, kwalificatie en uitzonderingen. |
| Bestek | Post W-01 meet 12 × 2,8 − 1 × 2 = 31,6 m² netto. Geen dubbele raming. Openblijven, vrije vluchtroute en ontbrekend onderzoek moeten zichtbaar zijn. |
| Dossiertoets en nota | Signaleer de tegenstrijdige maat en bezetting, lokale referentie-eis, onbeperkte aansprakelijkheid, merkbeperking en uitgesloten optie. Vraag onderbouwing en lever herstelde tekst per punt. |
| Meerwerk | € 8.000 − € 1.500 + € 500 = € 7.000 nieuw, cumulatief € 10.000. Een eventuele nieuwe contractsom van € 157.500 zegt niets over de toestemming tot uitvoering. |
| Oplevering en onderhoud | Deur, dak en ventilatie houden een actiehouder en hertoets. Geen verzonnen rapport, levensduur, prijs of veilige ingebruikname. |
| Uitval | Een offline run noemt de oude controledatum of meldt ontbrekende bronnen. Één onleesbaar stuk leidt ook in het opgeslagen concept tot een dekkingswaarschuwing. |

## 5. Vervolgplan en acceptatie

De hierboven beschreven bronfunctie, dossierstap en acht sjablonen zitten in de code. De onderstaande uitbreidingen zijn vervolgwerk. De volgorde geeft prioriteit aan controleerbaarheid vóór automatische afhandeling.

1. **Dossierdekking per pagina.** Bouw een onveranderlijke inventaris bij intake, vervolg automatisch met alle reeksen en vergelijk revisies op inhoud. Koppel elke passage aan blad, cel of paginabereik. Toon per document ongelezen gebieden. Een test met 130 documenten, dubbele revisies en een blanco scan moet exact kunnen aanwijzen wat is gebruikt.
2. **Historische toets en wijzigingen.** Voeg een kiesbare peildatum per procedure, besluit of wijziging toe. Vergelijk huidige en vastgelegde rechtsversies en markeer eerdere conclusies die opnieuw beoordeeld moeten worden. Controleer een wisseling van boekjaar, toekomstige wetstekst, vervallen regeling en gewijzigde koppeling. Neem bij overdracht de bronversielijst mee. Laat een afwijkende versie zichtbaar stoppen.
3. **Controle per norm en berekening.** Leg per toepasselijk voorschrift uit Gids en ARW de vraag, reikwijdte, bewijslast, afwijkingsmotivering en bevoegde beoordelaar vast. Koppel de richtsnoeren aan de bekendmaking in het Aanbestedingsbesluit. Bouw vaste rekenregels met decimale bedragen voor raming, opties, samenhang, contractruimte en cumulatief meerwerk. Test op iedere drempel één cent eronder, exact erop en één cent erboven. Onbekend regime of ontbrekende interne toets geeft een open beslissing.
4. **Interne werkwijze.** Voeg uitsluitend geautoriseerde Amsterdamse sjablonen, raamcontractregisters, actuele bevoegdheden en inkooppakketten toe in een afgeschermde projectbibliotheek. Voorkom koppeling van dossiers met conflicterende toegangsrechten. Laat Inkoop en projectleiding een fictief volledig en een bewust onvolledig dossier beoordelen. Leg verbeterpunten vast zonder vertrouwelijke projectinhoud in gedeeld leermateriaal.
5. **Aanlevering en vrijgave.** Maak bewerkbare Word- en Excel-uitvoer met consistente post-ID’s, formules, revisies en een herstelregister. Vergelijk twee versies naast elkaar. Publicatie, verzending, gunning en opdrachtverlening blijven afzonderlijke acties buiten deze acht teams. Beproef de definitieve build op beide Macs met een vrijgegeven voorbeeld, zonder externe publicatie.
