# Agent Studio in Amsi Nativ

Open **Agent Studio** in de zijbalk of via het teamicoon in de chat. Je werkt in het hoofdvenster van Amsi. Met **Chat** ga je terug naar het gesprek.

Voor Amsterdamse projecten vind je onder **Vastgoed & inkoop** acht teams. Typ `/bronnen` in de gewone chat voor de beschikbare bronnen. De [praktijkhandleiding en het bouwplan](amsterdam-vastgoedplan.md) bevatten voorbeeldvragen, een oefendossier en de grenzen van de controles.

**Test** gebruikt een echt taalmodel en voorbeeldantwoorden voor tools. **Start** voert het huidige ontwerp uit en kan bestanden schrijven, apps bedienen of afspraken maken. **Publiceer** bepaalt welke versie een planning of een nieuwe gebeurtenisregel kan starten.

## Van ontwerp naar resultaat

1. Kies **Samenvatter**, open **Ontwerp** en plak een tekst in **Opdracht voor het team**. Kies bij een agent **Model** of laat **Amsi-standaard** staan.
2. Kies **Test** en open **Uitvoering**. De korte proef beperkt elk modelantwoord tot maximaal 512 tokens. Kies **Volledige simulatie met modelinstellingen** voor je gewone modelinstellingen. Ook **Test dit blok** gebruikt bij een tool het veld **Gesimuleerd antwoord**. Zonder dat antwoord stopt de toolstap.
3. Voeg op het canvas agenten, taken, voorwaarden en tools toe. Verbind een uitgang met de invoer van de volgende stap. Verbind bij een voorwaarde de Ja- en Nee-uitgang. Een stap ontvangt de opdracht en de uitvoer van zijn directe voorgangers. Verbind een bron dus ook rechtstreeks met de controleur die haar moet lezen. Lussen zijn uitgesloten.
4. Kies per tool **Op Mac** en controleer de toegangsregels. Vul voor bestanden de toegestane projectmap in en kies voor agenda-acties een concrete agenda op de uitvoerende Mac. Kies **Start**. Bekijk in **Uitvoering** de argumenten, de gebruikte Mac, de uitkomst en de beschikbare bewijsstukken per stap.
5. Bekijk het resultaat in het gekoppelde gesprek. Open een geleverd bestand via de bestandsknop of via **Uitvoering → Bestanden → Toon in Finder**. Controleer bijvoorbeeld in de PDF of de gevraagde tekst leesbaar is.

Onder **Team** kies je een agent om die op het canvas te bewerken. Klik op een leeg deel van het canvas voor **Teaminstellingen** en kies de **Manager**.

- **Vast** volgt de volgorde van de werkstroom.
- **Deels autonoom** verdeelt maximaal zestien aanvullende deeltaken over bestaande agenten en taken binnen de vaste fasen.
- **Autonoom** kan daarnaast bepalen welke van de beschikbare stappen voorrang krijgt en maximaal drie experts raadplegen. Elke expert adviseert één agent of taak aan de hand van de opdracht en de eigen adviesvraag. Experts hebben geen tools of toegang tot het opgeslagen geheugen.

Bekijk de verdeling onder **Uitvoering → Plan van de manager** en het advies bij de invoer van de betreffende stap. Amsi bewaart het plan en ontvangen adviezen bij de opdracht. Bij hervatten blijven afgeronde stappen staan. De manager kan geen stappen schrappen, afhankelijkheden overslaan of zelf de doel-Mac, tools, modellen of rechten wijzigen. Een ongeldig plan stopt de uitvoering vóór de eerste actie.

### Werken vanuit de chat

Schrijf bijvoorbeeld ‘Maak een team dat modelkaarten vergelijkt’. Voor een bestaand team selecteer je eerst het team in de studio. Stuur de opdracht in een vrij gesprek zonder bijlagen.

| Bericht | Wat er gebeurt |
| --- | --- |
| `/team ontwerp Voeg een broncontroleur toe` | Vraagt een aanpassing van het ontwerp, ook tijdens een lopende opdracht. |
| `/team start Vergelijk twee MLX-varianten van Qwen3-4B` | Start een echte uitvoering met de opgegeven tekst. |
| `/team Controleer voortaan de bron van ieder cijfer` | Geeft het lopende team een aanwijzing voor nu en voor volgende opdrachten. |

De invoerbalk in de studio werkt ook zonder `/team`. Een eenvoudige hernoeming kan direct ingaan. Bij een voorstel kun je de blokken op het canvas bekijken en kiezen tussen **Toepassen** en **Afwijzen**. Bij een lopende opdracht kun je in **Uitvoering** de geldigheid wijzigen tussen **Alleen nu**, **Nu en voortaan** en **Volgende keer**. Afgeronde handelingen blijven staan. **Koppel los** verbreekt de koppeling met het gesprek.

## Vijf teams die werk kunnen opleveren

| Sjabloon | Inrichting en controle |
| --- | --- |
| **Onderzoeksbureau** | Geef concrete modelnamen en een schrijfmap voor het bewerkbare Markdown-bestand. Als `web_search` en `web_read` beide aanstaan, gebruikt een nieuw team de webtools. Anders gebruikt het `studio_mlx_search` en `studio_mlx_card` voor openbare MLX-kaarten en bronpublicaties op Hugging Face. Controleer versie, URL en aantallen. De schatting `parameters × bits / 8 / 2^30` geeft alleen het gewichtengeheugen in GiB. Context, werkgeheugen en reserves komen erbij. |
| **Softwareteam** | Gebruik een aparte projectmap met lees- en schrijftoegang en de ontwikkelgereedschappen van Xcode. Controleer de gegenereerde Swift-bron en de terminalopdracht vóór toestemming. Het sjabloon laat de notitie-app compileren en de PDF-export via `--pdf-proef` controleren. Vergelijk de bronhash met de geteste versie en open de opgeleverde PDF. De bediening van de interface vergt een afzonderlijke controle. |
| **Creatieve studio** | Kies beschikbare lokale profielen voor beeld, video en muziek. Controleer de gereedheid per tool. Open **Uitvoering → Montage** bij een opdracht met video. Haal bronnen op, vervang of verplaats een scène, stel de duur in, voeg muziek toe en kies **Exporteer MP4**. Controleer beeld, duur en geluid in de film. |
| **Mac-assistent** | Geef een openbare pagina met een bijlagelink en een afspraak met begin, einde en tijdzone. `studio_download` gebruikt een relatief pad in de toegestane schrijfmap. `studio_calendar_event` gebruikt de gekozen agenda. Controleer de inhoud van de bijlage en de afspraak in Agenda. |
| **Lerend team** | Kies **Leren → Gebruik vijf bronproeven** om broncodes, aantallen en de status van bronnen te controleren. Vergelijk de bestaande en voorgestelde versie en voer desgewenst de afzonderlijke bestandsproef uit. |

Voor `studio_download` gelden ook de regels voor `write_file`. Voor `studio_deliver` gelden ook de regels voor `read_file`.

In het nieuwe sjabloon **Creatieve studio** levert **Film opleveren** automatisch een MP4 met zes even lange scènes en de gekozen muziek. Verbind bij een eigen ontwerp de gewenste videoblokken en één muziekblok rechtstreeks met `studio_montage`. Geef de totale duur in hele seconden aan. De tool gebruikt alleen gecontroleerde bronnen van deze uitvoering. Bij een te korte scène meldt Amsi welke bron je moet vervangen. De montage blijft ook handmatig te bewerken.

Voor een bestaand projectbestand kan een toolblok met `studio_deliver` de levering controleren. Geef het pad binnen de toegestane leesmap en de SHA-256 uit de bouw- of exportstap. Bij een PDF is ook `pdf_text` met de verwachte tekst vereist. Ondersteunde formaten zijn Markdown, TXT, JSON, CSV, Swift, PDF, JPEG, PNG, MP4, WAV en M4A.

## Rechten en herstel

Per opdracht gelden standaard 128 stappen, 48 toolaanroepen, 12 herstelpogingen en 120 minuten actieve tijd. Iedere toolstap mag maximaal drie keer worden uitgevoerd. Bij een pauze door een totaallimiet kun je onder **Uitvoering** eenmalig 50% extra ruimte geven. Een herstart bewaart het verbruik. Bij een onverwachte uitval kan de laatste halve minuut ontbreken. Bij herhaalde gelijke acties vraagt Amsi om controle.

De strengste regel van het team, de betrokken blokken en de tool geldt op de uitvoerende Mac. **Blokkeren** gaat voor **Eerst vragen** en **Automatisch**. Tools vragen standaard toestemming. Je kunt per tool onder meer de Mac, submap, actie of ontvanger beperken. Terminal, `computer_use`, `chat_work` en een actie met een vastgelegde ontvanger vereisen beoordeling. Controleer de concrete argumenten in de chat of in **Uitvoering** en kies **Sta één keer toe** of **Weiger**. Een ingebouwde tool inschakelen voor Amsi heeft ook effect buiten dit team. De projecttoegang en macOS-machtigingen blijven gelden.

- **Pauzeer** bewaart afgeronde stappen. Een ingediende mediataak kan doorlopen. **Hervat** controleert dezelfde taak. Na **Stop** kan Amsi nog wachten op een bevestiging van de mediaserver.
- Bij **Mislukt** kun je de oorzaak en de vorige uitvoer bekijken en **Probeer opnieuw** kiezen. Bij **Controle nodig** kan de handeling al zijn uitgevoerd. Controleer de doelapp of het bestand voordat je **Ik heb de uitvoering bevestigd** kiest. Met **Sluit af zonder herhaling** beëindig je die opdracht.
- **Versies → Herstel als ontwerp** zet een ontwerp klaar. Publiceer het wanneer nieuwe geplande opdrachten het mogen gebruiken. Een lopende opdracht houdt zijn eigen werkstroom. Los gelijktijdige wijzigingen op via **Versies** of **Geheugen**.
- Via het menu naast de teamnaam exporteer je een bewerkbaar JSON-bestand. Controleer instructies, invoer en voorbeeldgegevens vóór delen. Import geeft het team een nieuwe identiteit, schakelt de planning uit en laat tools om toestemming vragen.

## Gedeelde tools

Open **Ontwerp → Teaminstellingen → Gedeelde tools**. Hier beheer je op deze Mac het maken en ontvangen van tools, de inventaris en de beschikbaarheid per functie voor chat en teams. Onder **Herkomst en werking** vind je invoer, uitvoer, broncode of stappen, versie en ontvangst per Mac. **Herstel versie** test de gekozen versie opnieuw. Bekijk mislukte installaties onder **Afgekeurde versies**.

Vraag bijvoorbeeld in de gewone chat ‘Zoek een bestaande functie die dubbele broncodes verwijdert. Maak er zo nodig een met fictieve testgegevens en controleer haar ook met een lege lijst.’ Het model kan `studio_list_tools` en `studio_make_tool` gebruiken. In een werkstroom kies je hiervoor expliciet toolblokken.

- Een nieuwe tool verwerkt JSON met een JavaScript-functie in een afzonderlijk XPC-proces of combineert twee tot zes bestaande Studio-functies. De uitvoerder biedt de functie alleen de opgegeven gegevens. Voor bestanden, netwerk en appbediening gebruik je aparte acties met hun eigen toegangsregels.
- Geef twee tot acht proeven met minstens twee verschillende invoeren en verwachte uitkomsten. Gebruik fictieve waarden. Gekoppelde Macs ontvangen de functie **inclusief code en proeven** en toetsen die lokaal vóór installatie. Een samengestelde tool vereist toegang tot de gebruikte functies.
- Een update verwijst naar de huidige versie en doorloopt ook de proeven van de vorige versie. Amsi legt de gebruikte toolversies bij de start van een chatopdracht of werkstroom vast. Beschikbaarheid en rechten worden op de uitvoerende Mac opnieuw getoetst.

## Geheugen en zelfverbetering

Kies in **Geheugen** voor opdracht, agent, team, project of persoonlijk gebruik. Je kunt de automatische suggestie wijzigen. Gebruik **Koppel projectkennis** voor gedeelde kennis tussen teams. Via **Geheugen gebruiken** bepaal je per blok of het herinneringen mag lezen. Verwijderen sluit de herinnering uit van nieuwe aanvragen. Eerdere antwoorden kunnen de informatie nog bevatten.

1. Kies onder **Leren** de modus **Uit**, **Eerst beoordelen** of **Na geslaagde proef**. Stel desgewenst een vergelijking in na een fout of een geslaagde opdracht. Controleer een opgeslagen foutmelding, kies **Maak oefenvoorbeeld** en vul het juiste resultaat in.
2. Geef minstens één oefenvoorbeeld en één apart controlevoorbeeld met verschillende opdrachten. Geef bij eigen voorbeelden aan welke tekst moet voorkomen en welke tekst je wilt uitsluiten. De ontwerper krijgt alleen de oefenvoorbeelden. De ingebouwde set van vijf bronproeven vervangt de ongewijzigde drie startvoorbeelden en houdt vier gevallen apart voor controle.
3. Markeer verplichte controles. Voor een nieuwe tool in een leervoorstel leg je vooraf de verwachte JSON-aanroep en het testantwoord vast. **Analyseer en vergelijk** kan rollen, instructies, modelkeuzes, tools, voorwaarden en verbindingen wijzigen. De proef gebruikt modelantwoorden en vaste toolresultaten. Ze leest geen opgeslagen herinneringen en verstuurt geen werkelijke toolacties.
4. Vergelijk de resultaten per geval. Amsi meet beide versies tweemaal en herhaalt bij wisselende scores of routes. Een verbetering vereist minstens één extra juist geval, alle controles geslaagd, geen achteruitgang en uitvoering van alle stappen en van beide uitgangen van elke voorwaarde in de meetreeks. Een wisselend resultaat kan hoogstens een concept opleveren. Gewijzigde rechten, proeven of versies kunnen een voorstel ongeldig maken.
5. Kies bij **Eerst beoordelen** voor **Bekijk op canvas**. Controleer en accepteer of verwerp het voorstel. Bewerk je het voorstel, dan krijg je een concept waarvoor de eerdere meting niet meer geldt. Met **Vorige versie herstellen…** activeer je de vorige werkstroom voor nieuwe opdrachten. De geldende rechten, proeven en lopende opdrachten blijven behouden.

**Proef met bestanden…** voert echte bestandsacties uit voor een gepubliceerd team met bronproeven. Kies dezelfde toegestane lees- en schrijfmap. Controleer de twee bestandsnamen en bevestig met **Schrijven en teruglezen**. Amsi gebruikt `write_file` en `read_file` voor de invoer en de modelantwoorden en beoordeelt de teruggelezen resultaten.

## Planning, meldingen en samenwerking tussen Macs

Gebruik op beide Macs dezelfde Amsi-versie en koppel ze in Amsi via Tailscale. Kijk onder **Planning** naar de verbindingsstatus en kies zo nodig **Synchroniseer nu**. De koppeling deelt onder meer teams, geheugen, voorbeelden, gebeurtenissen, opdrachtgegevens en voortgang. De toegangsregels, agendakeuze, chatkoppelingen en offlinekeuze blijven per Mac ingesteld. Houd rekening met de inhoud van invoer, toolresultaten en herinneringen bij het delen.

### Rekenen, uitvoeren en afleveren

- Bij automatische routering kan de Air een beschikbaar model op de primaire Mac gebruiken. De Mac waarop een app moet worden bediend staat apart bij **Op Mac**. Kijk bij een stap in **Uitvoering** naar **Modelroute** en de uitvoerende Mac.
- Een toolstap voor een andere Mac wacht op overdracht. Kies **Draag over aan …** en vervolgens **Hervat** op de doel-Mac. Controleer daar de projectkoppeling en de lokale rechten. Een onzekere handeling blokkeert de overdracht.
- Bij een handmatige start is de startende Mac de bestemming voor eindbestanden. Kies voor geplande taken de bestemming onder **Bestanden van geplande taken**. De opdracht wacht bij overdracht op een gecontroleerde kopie van ieder geregistreerd eindbestand op de werk-Mac.
- Haal bronnen op met **Haal op** of **Hervat**. De overdracht verloopt in delen van 1 MiB. Amsi controleert grootte en SHA-256 en houdt bij het reserveren 512 MiB schijfruimte vrij. Maak bij ruimtegebrek plaats en hervat. Met **Bewaar als nieuwe versie** behoud je een gewijzigde kopie naast het oorspronkelijke bestand.
- Kies **Houd het hele project offline beschikbaar** voor de geregistreerde bestanden van dit team op deze Mac. Wacht tot alle bestanden lokaal gecontroleerd zijn. Modellen en externe tools kunnen nog een verbinding vereisen. **Lokale kopie vrijgeven** verschijnt voor een bron van een andere Mac als die Mac een complete kopie meldt en de offlinekeuze uitstaat.

### Dagelijkse taken

Vul de teamopdracht in, publiceer het ontwerp en kies onder **Planning** het tijdstip, de tijdzone en **Planning actief**. Per team is er één dagelijkse planning. Amsi verwerkt die zolang de app draait. Kies **Alleen de laatste** om gemiste dagen samen te voegen of **Elke gemiste dag** om ze afzonderlijk in te halen.

De gekoppelde Mac met het meeste fysieke geheugen verzorgt de planning. Bij uitval kan een andere Mac berekeningen zonder toolblokken overnemen als **Laat een andere Mac veilig werk overnemen** aanstaat en het model daar beschikbaar is. Bij herstel kan de primaire Mac een mislukte overgenomen berekening eenmaal terugnemen. Controleer wachtende acties in **Uitvoering**.

### Een team laten reageren op een oefenticket

De ingebouwde proefkoppeling werkt met oefentickets in Amsi. Chrome en TOPdesk hebben hier nog geen eigen koppeling.

1. Kies onder **Planning → Bij een oefenmelding** het gebeurtenistype, een optioneel tekstfilter en de werk-Mac. Kies **Markeer als verwerkt**, **Start de werkstroom** of **Markeer en start**. Voor een teamstart heb je een gepubliceerde versie en een ingevulde opdracht nodig.
2. Geef een fictief ticket en voorbeeldtekst op. Kies **Bekijk voorbeeld**, controleer de versie en tools en kies **Activeer deze regel**. Na een nieuwe publicatie controleer je de regel opnieuw. Deactiveer een verouderde regel en maak er een voor de bedoelde versie.
3. **Plaats oefenmelding** wijzigt het lokale ticket. Alle passende regels kunnen een **echte uitvoering** starten. Probeer dit eerst met een team zonder externe acties. De gewone chat en een toolblok kunnen met `studio_ticket` een ticket lezen en met de actuele `event_id` als verwerkt markeren.
4. Met **Test verloren bevestiging** stel je de bevestiging uit. Kies **Verwerk wachtrij opnieuw** en controleer of dezelfde melding één verwerking per regel heeft. Een eigen terugmelding activeert geen volgende regel. Bij ontbrekende historie wacht Amsi op de bron-Mac. Bij strijdige gegevens stopt de verwerking van die bron.

## Ontwikkeling en praktijkproeven

De Swift-code staat in [AgentStudio](../../Sources/Nativ/Features/AgentStudio). [StudioRunner.swift](../../Sources/Nativ/Features/AgentStudio/StudioRunner.swift) voert de werkstroom uit. [StudioInference.swift](../../Sources/Nativ/Features/AgentStudio/StudioInference.swift) gebruikt de bestaande MLX-server en toolkoppelingen. De [CrewAI-worker](../../PythonDistribution/Overlay/nativ_studio) stuurt modelvragen terug naar Swift. De [vastgezette pakketten](../../PythonDistribution/Requirements/studio-crew-macos-arm64.txt) horen bij de gebundelde Python-omgeving. De [StudioToolRunner](../../Sources/StudioToolRunner) voert de gegevensfuncties uit. Volg de [bouwprocedure van de fork](fork-maintenance.md) en vernieuw het Xcode-project na toevoeging van bronbestanden.

Amsi bewaart de werkstand in `AgentStudio/teams.json.sqlite3` onder de eigen Application Support-map. De migratie van `teams.json` maakt een gecontroleerde reservekopie in `teams.json.before-studio`. De toolbibliotheek staat in `tools.json` en gecontroleerde kopieën staan in `Bestanden/`. De grens van 16 MiB per synchronisatiebericht geldt voor de gesynchroniseerde administratie. De bestandsoverdracht verloopt afzonderlijk.

De [Swift-tests](../../Tests/NativTests) met het voorvoegsel `Studio` controleren onder meer de editor, uitvoering, leveringsbewijzen, leerproeven, toolversies, wachtrij en overdracht. [test_studio_peers.py](../../scripts/tests/test_studio_peers.py) controleert de uitwisseling via de peerverbinding. Controleer de bedoelde versie op elke Mac en inspecteer het geleverde werk.

### Opties voor een ondertekende Debug-app

Combineer `--amsi-studio-review-ui` met `--amsi-studio-learning` voor de schermcontrole van de beoordeling en het terugzetten. Met `--amsi-studio-chat-tool` controleert de gewone chat een tweede proefdocument via de geteste PDF-tool. Daarvoor is op deze Mac eerst een geslaagde softwareproef nodig.

Geef de opties als startargumenten aan een nieuw app-proces in een ontgrendelde macOS-sessie. Begin steeds met `--amsi-studio-check`. De controle werkt buiten XCTest en gebruikt echte apps en bestanden. Ze controleert de machtigingen, opent een nieuw TextEdit-proefbestand, typt een unieke zin en leest die via Toegankelijkheid terug. Ze kan ook `studio_qualification_equality` installeren in de gedeelde toolbibliotheek en de MLX-server starten. Houd de voorgrond vrij tijdens computerbediening. Controleer in `AgentStudio/Qualification/<id>/preflight.json` de afzonderlijke resultaten.

| Aanvullend argument | Reikwijdte en controle |
| --- | --- |
| `--amsi-studio-paired` | Wacht op de gekoppelde primaire Mac en het gedeelde proefmodel `Huihui-Qwen4-35B-A3B-abliterated-4bit`. Als de koppeling of het model ontbreekt, kijk dan in `paired.json`. Deze optie verandert de gewone modelvoorkeur niet. |
| `--amsi-studio-research` | Leest openbare Hugging Face-kaarten en hun bronpublicatie, start de modelkeuze vanuit een proefchat en opent de geleverde `research/Vergelijking.md` in TextEdit. Controleer de berekening, links en `research/chat.json`. |
| `--amsi-studio-software` | Bouwt en bedient een afgebakende notitie-app met een bekende fout. Controleert de correctie, de bewaarde tekst en de PDF. Kan een gedeelde PDF-controlefunctie installeren. Voor vergelijking met de andere Mac kan `Qualification/SoftwareSource/Notities.swift` de eerder gecontroleerde bron bevatten. Vergelijk beide bronhashes. |
| `--amsi-studio-assistant` | Bedient een afzonderlijke proefpagina in de Amsi-browser, haalt een openbare bijlage op en gebruikt een tijdelijke agenda zonder genodigden. Volledige agendatoegang is vereist. De proef gebruikt een lokale bron of anders de persoonlijke iCloud-bron. Bekijk in `assistant-evidence.json` of de invoer echt uit de browser kwam en welke stappen geblokkeerd waren. |
| `--amsi-studio-assistant-stage` | Combineer met `--amsi-studio-assistant` om de bijlage, afspraak en `Qualification/assistant-pending.json` voor een herstart te bewaren. Wacht op **Klaar voor herstart** en sluit het proces volledig af. |
| `--amsi-studio-assistant-resume` | Start op dezelfde Mac met alleen deze optie naast `--amsi-studio-check`. De proef controleert de oorspronkelijke bijlage en afspraak en ruimt de gecontroleerde proefagenda op. Bekijk `assistant-resume-evidence.json`. |
| `--amsi-studio-learning` | Vergelijkt vijf bronproeven via MLX en echte bestandsbewerkingen in een tijdelijke map. Controleer `learning/planner-input.txt`, `comparison.json` en `summary.json`. Alleen `verified` bevestigt ook handmatige en automatische invoering en terugzetten in de aparte proefbibliotheek. `incomplete` vermeldt de laatst bereikte stap. `not_promoted` betekent dat de kandidaat geen nieuwe actieve versie werd. |
| `--amsi-studio-creative` | Boven 32 GiB fysiek geheugen probeert de proef lokaal bronnen te maken. Op een Mac met maximaal 32 GiB gebruikt ze het gecontroleerde pakket `creative/Sources` van de productie-Mac, aangeleverd als `Qualification/CreativeSource`. Controleer `creative/checks.json`, beide films van 30 seconden en de vervanging van de derde scène. |
| `--amsi-studio-repair-media` | Alleen samen met de creatieve productieproef. Kan een geïnstalleerde muziek- of videoruntime met verouderde werkercode herstellen. Dit vereist een al ingeschakeld lokaal profiel met aanvaarde licentie. De proef richt zich op `ltx-2.5-distilled-local` en `stable-audio-3-medium-local`. |
| `--amsi-studio-offline-edit` | Combineer met `--amsi-studio-creative` om op elke Mac de geverifieerde bronnen uit `Qualification/CreativeSource` te gebruiken. De proef bedient het montagepaneel, speelt af, vervangt scène drie en exporteert beide versies. Controleer `creative/editor.json` en `creative/checks.json`. |
| `--amsi-studio-review-replay` | Controleert de knoppen voor invoering en herstel met eerder gemeten leerresultaten in een tijdelijke bibliotheek. `review-replay-evidence.json` vermeldt de oorspronkelijke meting. Deze herhaling gebruikt geen nieuwe modelaanroepen. |
| `--amsi-studio-idle` | Controleert een koude start met het lokaal aanwezige Cohere-spraakmodel en synthetische audio. Laat de app ruim zestien minuten open zonder andere spraakherkenning te gebruiken. Controleer de geheugenreserveringen vóór, tijdens en na gebruik in `idle-evidence.json`. |
| `--amsi-studio-continue-creative` | Combineer met `--amsi-studio-creative` op de productie-Mac. Zet het eerdere `draaiboek.txt` en de bijbehorende map `Sources` naast elkaar in `Qualification/CreativeResume`. Hervatten kan na een aantoonbaar geweigerde laatste video wegens geheugentekort. De proef controleert de eerdere bestanden en taakbewijzen vóór hervatten. |
| `--amsi-studio-canvas` | Controleert het echte canvas met 100 blokken en 150 verbindingen, muis- en toetsenbordgebeurtenissen binnen de app, toegankelijkheidsacties en behoud van het chatconcept. De proef schakelt VoiceOver niet in. |
| `--amsi-studio-events` | Gebruikt twee proefbibliotheken. Start met `--amsi-event-prepare` op de Pro, kopieer `Qualification/EventRelay/rule.json` naar de Air, start daar met `--amsi-event-send` en kopieer `source.json` terug. Start de Pro achtereenvolgens met `--amsi-event-stage` en `--amsi-event-resume` in nieuwe processen. Voeg bij hervatten desgewenst `--amsi-event-run-team` toe voor een echte modelaanroep. Kopieer `receipt.json` naar de Air en controleer met `--amsi-event-verify`. |

Deze gerichte proeven gebruiken afgebakende opdrachten en eigen proefgegevens. Controleer daarnaast de normale bediening van elk sjabloon met een eigen testproject. Lees ook het verslag per gekozen proef in `AgentStudio/Qualification/<id>/<naam>.json`. Controleer zowel de opgeslagen bestanden als de uitkomsten van alle stappen. Voer zware modelproeven bij geheugenconcurrentie achtereenvolgens uit en laat de geheugenbewaking ingeschakeld. Leg per Mac de geteste revisie, het model, de uitvoerende Mac, de uitkomst en eventuele ontbrekende controles vast.
