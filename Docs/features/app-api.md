# Amsi Lab vanuit je eigen Mac-app

Laat Amsi Lab op de achtergrond draaien. Het hoofdvenster mag dicht. Een gekoppelde app kan zelf de taak, schermbeelden, voortgang, vragen en resultaten tonen. De eerste keer dat je een sessie opent vergelijk je de code in beide apps en kies je op de Mac of je die app vertrouwt. macOS kan apart toestemming vragen voor Toegankelijkheid of Schermopname.

## Probeer het met Swift

Voeg [AmsiAppClient.swift](../../Sources/NativServerKit/AmsiAppClient.swift) en [AmsiPhoneWire.swift](../../Sources/NativServerKit/AmsiPhoneWire.swift) toe aan je eigen target. De [voorbeeldapp](../../Examples/AmsiApp.swift) gebruikt alleen Foundation en CryptoKit. Bouw vanuit de hoofdmap van de repo.

```sh
swiftc -swift-version 6 -parse-as-library \
  Sources/NativServerKit/AmsiAppClient.swift Sources/NativServerKit/AmsiPhoneWire.swift \
  Examples/AmsiApp.swift -o /tmp/amsi-app
/tmp/amsi-app --models
/tmp/amsi-app "Open Rekenmachine en tel 7 en 8 op"
```

Standaard leest de client de lokale poort en startsleutel uit `~/Library/Application Support/io.github.charafchnioune.nativ/AmsiTask.json`. De modelserver mag dan nog uitstaan. Om via de modelserver te werken, geef je de server-URL mee, bijvoorbeeld `AMSI_SERVER=http://127.0.0.1:8181 /tmp/amsi-app --models`. De poort staat onder **Developer → Apps**. Een sandbox-app kan de expliciet ingestelde server-API-sleutel gebruiken met de URL en heeft dan geen toegang tot dat bestand nodig. Geef deze sleutel in Swift door als `apiKey`. De voorbeeldapp leest desgewenst `AMSI_API_KEY` uit de omgeving.

```swift
let client = try AmsiAppClient(name: "Mijn app", scope: .computer)
// Toon client.mark in je eigen venster voordat de gebruiker koppelt.
let session = try await client.connect()
try await session.start("Open Rekenmachine en tel 7 en 8 op")
let state = try await session.state()
// Lees state opnieuw totdat busy false is. Toon een eventuele question.text volledig.
// Na de expliciete keuze van de gebruiker: try await session.answer(question, allow: keuze)
// Roep try await session.disconnect() aan als de gebruiker klaar is.
```

Elke sessie heeft een eigen sleutelpaar, taak en bevestigingen. Een sessie stopt bij `disconnect`, via **Disconnect** in het Mac-menubalkmenu of als Amsi Lab afsluit. Verbroken netwerkverbindingen tijdens een taak beëindigen de sessie niet automatisch. Er zijn maximaal acht actieve apps. Een stop of intrekking kan een uitgevoerde handeling niet terugdraaien.

## Toegang kiezen

| Toegang | Wat je toestaat |
| --- | --- |
| `models` | Chat zonder Mac-tools, spraak, beelden maken en bewerken, muziek en video inclusief lezen en maken in de mediabibliotheek. |
| `computer` | Taken via tekst of spraak, een foto meesturen, beide schermen bekijken, de Mac bedienen en gevoelige stappen bevestigen. |
| `workspace` | Alle bovenstaande mogelijkheden en toegang tot je werkruimte, inclusief de tools, documenten, bestanden, opnames, teams, bibliotheken, modellen en geplande taken. Deze app kan gegevens wijzigen of verwijderen. |

**Geef alleen vertrouwde apps toegang.** De app beheert haar eigen privésleutel. Een geldige handtekening bewijst welke app antwoordt. Je vertrouwt die app erop dat ze de volledige vraag toont en op jouw antwoord wacht. Amsi Lab houdt per taak rekening met de bestaande [bevestigingsregels](computer-use.md). De gebruiker kan de toegang van een app intrekken via de menubalk. De bestaande eenvoudige `/task`-koppeling houdt de bevestiging op de Mac.

## Computerbediening

Alle paden hieronder volgen op `/v1/amsi/apps/`. Kies een chatmodel met tools en voor beeld ook vision. Er kan één computertaak tegelijk draaien. Na starten lees je `computer/state` bijvoorbeeld elke 300 ms. Toon bij `busy=false` het veld `answer` of `error`. De app maakt geen eigen meekijkvenster voor deze taak. Toon in de aanroepende app steeds een stopknop.

| Verzoek | Gebruik |
| --- | --- |
| `POST computer/task` | JSON met `{"text":"Open Rekenmachine"}`, maximaal 4.000 tekens. Geeft meteen antwoord dat de taak begonnen is. |
| `POST computer/say` | WAV als binaire body, maximaal 8 MiB. Amsi schrijft de opdracht uit, start die en geeft `heard` terug. De aanroepende app neemt het geluid op. |
| `POST computer/photo` | JPEG tot 2 MiB bij de eerstvolgende taak. Lege body verwijdert de foto. |
| `GET computer/state` | `busy`, `paused`, `status`, `heard`, `answer`, `error`, `question`, `photo` en het aantal spraakfragmenten in `voice`. |
| `GET computer/frame/amsi`, `GET computer/frame/mine` | JPEG van Amsi's eigen scherm of het hoofdscherm. Vraag maximaal tien beelden per seconde. Voor de eerste computeractie kan het virtuele scherm nog ontbreken. |
| `POST computer/pause`, `POST computer/resume` | Pauzeren tussen acties en doorgaan. |
| `POST computer/steer` | JSON met `text`. Stuurt tijdens de taak bij. De huidige actie mag aflopen. De nieuwe instructie gaat bij de volgende modelronde mee. Beantwoord een open vraag eerst. |
| `POST computer/answer` | Toon `question.text` volledig. Stuur na de keuze `id`, `ok` als boolean en `shown` als de SHA-256 van de getoonde UTF-8-tekst in kleine hexletters. Na vijf minuten geldt weigering. |
| `POST computer/stop` | Breek de eigen taak af. |
| `GET computer/voice/{index}` | WAV van een antwoorddeel, vanaf index nul tot en met `voice - 1`. |

## Praten met Amsi vanuit je eigen app

Controleer of `GET /v1/amsi/apps/capabilities` een veld `conversation` teruggeeft. Kies toegang `computer` of `workspace`. Gebruik voor iedere nieuwe dialoog één UUID en hergebruik die bij vervolgvragen. Stuur per beurt een ondertekende `POST computer/task` met bijvoorbeeld `{"text":"Welke kleur noemde ik?","conversation":"4B0EEEE9-35FF-46F2-963D-AEA33E85DBDC"}`. Laat de gebruiker zelf een gesprek starten en stoppen. De app beheert de microfoon en speelt het geluid af.

```swift
let conversation = UUID() // Bewaar deze waarde tot het gesprek eindigt.
let words = try await session.hear(wav) // Alleen transcriptie.
// Verwerk lokale stopwoorden eerst. Start pas daarna een bedoelde opdracht.
try await session.start(words, conversation: conversation)
```

Volg daarna `session.state()`. Toon elke vraag volledig en stuur alleen de keuze van de gebruiker met `session.answer(_:allow:)`. Is de taak klaar en is `error` leeg, speel dan `try await session.voice(part: index)` af voor elke index in `0..<state.voice`. Stop bij onderbreking eerst het geluid en een eventueel lopende taak via `computer/stop`. Wacht tot `busy` onwaar is voor de volgende beurt. De losse WAV-route `computer/say` blijft een eenmalige opdracht.

Elke gekoppelde app heeft één eigen gespreksgeheugen in RAM. Het bevat maximaal zes afgeronde vraag-antwoordparen en 8.000 tekens, met maximaal 2.000 tekens per antwoord. Een ander gesprek, een losse opdracht, een kwartier inactiviteit of ontkoppelen wist die context. De laatste taak blijft zoals voorheen beschikbaar via `computer/state` totdat een nieuwe taak begint of de sessie eindigt. Foto’s, schermbeelden en bevestigingen maken geen deel uit van de gesprekscontext.

## Chat, media en werkruimte

Met `session.send("GET", "app")` lees je de gekozen modellen. Gebruik `session.request(...)` met een streaming client voor grote bestanden en SSE. De server stuurt de gegevens door zonder dat een app een lokaal pad hoeft te kennen. Volg geen HTTP-omleidingen met ondertekende verzoeken.

| Verzoek | Functie |
| --- | --- |
| `POST chat/v1/chat/completions` | Stream met het gekozen model en de instellingen van de Mac. Stuur `messages` in OpenAI-formaat. |
| `POST hear`, `POST speak` | WAV naar tekst of JSON met `text` en `part` naar WAV. De header `X-Amsi-Parts` geeft het aantal delen. |
| `POST api/v1/images/generations`, `POST api/v1/images/edits` | Geïnstalleerd model, prompt, maten en eventueel meegeleverde beelden. |
| `api/v1/music/…`, `api/v1/video/…` | Lees eerst `info` en `models`. Gebruik `X-Nativ-Store-ID` en `Idempotency-Key` bij aanmaken. Beschikbaar zijn sessies, generaties, voortgang, annuleren en mediabestanden. Zie [muziek](music.md) en [video](video.md). |
| `GET mac/chats`, `POST mac/chats` | Chats opsommen of met `{}` een sessie maken. |
| `POST mac/chats/{id}/send`, `GET mac/chats/{id}` | Stuur `{"text":"Maak een afbeelding van een rode zeilboot"}` en lees `messages`, `work` en `busy`. Een ondertekende beurt krijgt de beschikbare tools en de [mediaplanner](chat-media.md). De automatische planner vereist een geschikt lokaal profiel. |
| `POST mac/chats/{id}/answer`, `POST mac/chats/{id}/stop` | Bevestigen, selecteren of stoppen. Voor een open toolvraag stuur je het bericht-ID in `message`, je keuze in `ok` en de hash van `tool.name + "\n" + tool.arguments + "\n" + text` in `shown`. Bij beeldmodelselectie geef je ook `model` mee uit `choices`. |
| `GET mac/chats/{id}/file/{message}/{attachment}` | Download het bestand met de ID uit `messages[].files`. |
| `GET mac/models`, `POST mac/models/choose`, `POST mac/models/download` | Modellen opvragen, wisselen en downloaden. |
| `GET mac/status`, `POST mac/status/repair`, `POST mac/video/input` | Mac-status, runtime herstellen en een beginbeeld voor video. |
| `mac/recordings`, `mac/documents`, `mac/routines`, `mac/teams`, `mac/files`, `mac/knowledge` | Dezelfde lees- en schrijfroutes als in de [gekoppelde app](computer-use.md#the-phone-app). Begin met GET op het genoemde pad. Bestands-ID's komen uit de lijsten. |

De Mac gebruikt dezelfde [routehandlers](../../Sources/Nativ/Features/PhoneDoor) als de iPhone-app. Losse modelaanroepen, embeddings, audio, transcripties en de overige standaardroutes blijven ook bereikbaar via de [modelserver](developer.md). De nieuwe koppeling werkt alleen op dezelfde Mac. Voor een telefoon of iPad blijft de aparte apparaatkoppeling gelden.

## HTTP zonder Swift

1. Lees `GET /v1/amsi/apps/capabilities` op de modelserver. Stuur op die server telkens `Authorization: Bearer <server-API-sleutel>` mee als er een is ingesteld. De routes accepteren lokale clients zonder browser-Origin.
2. Maak een tijdelijke P-256-signatuursleutel. Toon de eerste tien bytes van de SHA-256 van de onbewerkte publieke sleutel als hoofdletters in vijf groepjes van vier hextekens met koppeltekens. Stuur `POST /v1/amsi/apps/connect` met JSON-velden `name`, `scope` en `sign`. Gebruik voor `sign` de publieke sleutel in ongecomprimeerd X9.63-formaat, standaard base64. Zonder ingestelde server-API-sleutel stuur je bij het koppelen de startsleutel uit het lokale bestand mee als `X-Amsi-Key`.
3. Na goedkeuring krijg je `key`, `pairing`, `mark` en `scope`. Controleer de code en de toegang. Bewaar de sleutel en de sessie alleen in geheugen. Stuur `key` mee als `X-Amsi-Key` bij volgende verzoeken. Gebruik je de native poort uit het bestand rechtstreeks, dan gaat de start- of sessiesleutel in `Authorization: Bearer …` in plaats van `X-Amsi-Key`.
4. Onderteken elk vervolgverzoek met ECDSA P-256 en SHA-256. Gebruik `X-Amsi-Time` voor hele Unix-seconden en `X-Amsi-Nonce` voor een nieuwe UUID. De handtekening in `X-Amsi-Sign` is standaard base64 van de 64 ruwe bytes `r || s`. Het tijdvenster is twee minuten. Een herhaling vraagt een nieuwe nonce en handtekening.
5. De invoer bestaat uit UTF-8 van `pairing + "\n" + method + "\n" + target + "\n" + time + "\n" + nonce + "\n"`, gevolgd door de 32 ruwe bytes van de SHA-256 van de exacte body, ook als die leeg is. Gebruik de hoofdlettermethode en het exacte pad vanaf `/v1/amsi/apps/` met eventuele query. Voeg voor elke aanwezige header in volgorde `x-nativ-store-id`, `idempotency-key`, `x-mlx-continuation`, `x-apc-tenant`, `last-event-id` aan target toe `"\n" + lowercaseName + ":" + value`. De [gedeelde implementatie](../../Sources/NativServerKit/AmsiPhoneWire.swift) bepaalt de exacte bytes.
6. Sluit af met een ondertekende `POST /v1/amsi/apps/disconnect`. Een 401 vraagt een nieuwe sessie of juiste server-API-sleutel. Controleer bij 403 de toestemming, het pad, de tijd en de ondertekening. Lees bij 409 de actuele status voordat je iets opnieuw probeert.
