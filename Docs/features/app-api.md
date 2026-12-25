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

Het koppelvenster toont de appnaam, de gevraagde toegang en een unieke controlecode. Bestaande sessies blijven actief tijdens je keuze. Weigeren, het venster sluiten en het koppelverzoek afbreken geven geen toegang. Heeft een ander verzoek al een venster open, dan krijgt de nieuwe aanvrager HTTP 409.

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

## Nederlandse spraak streamen

Alle paden hieronder beginnen met `/v1/amsi/apps/`. Onderteken elk verzoek zoals bij de andere app-routes. Met elke toegang kun je `POST speak` gebruiken. Met `models` of `workspace` kun je ook `POST api/v1/audio/speech` gebruiken voor dezelfde stream, met `input` in plaats van `text`.

```json
{"text":"Goedemorgen. Wat gaan we vandaag doen?","model":"gradium/phonon-40m-nl","stream":true,"response_format":"pcm","require_macbook_pro":true,"allow_local_fallback":false}
```

De stream bevat **ruwe PCM zonder WAV-header**, één kanaal, 24.000 Hz, signed 16-bit little-endian. De headers zijn `Content-Type: audio/pcm`, `X-Amsi-Audio-Format: pcm_s16le`, `X-Amsi-Sample-Rate: 24000` en `X-Amsi-Channels: 1`. Bewaar een eventueel oneven laatste byte voor de volgende leesactie. `X-Amsi-Route` is `local` of `peer` en `X-Amsi-Hardware` bevat de modelcode van de uitvoerende Mac. Stuur maximaal 4.000 tekens. De standaardstem is `gradium/phonon-40m-nl`. Je kunt ook `gradium/phonon-40m-en` kiezen als die is geïnstalleerd.

Swift geeft met `let bytes = try await session.speakStream("Goedemorgen", requireMacBookPro: true)` direct de audiostream. Stop hem met `bytes.task.cancel()`. Het bestaande `POST speak` met `text` en `part` zonder streaming blijft WAV per deel teruggeven.

## Livegesprek met Omni

Kies `models` of `workspace`. Lees `GET capabilities` voor de ondersteunde opties. De [realtime-gebeurtenissen](https://developers.openai.com/api/docs/guides/realtime-conversations) zijn hier een subset via ondertekende HTTP-verzoeken. Houd `POST realtime` open en lees de respons als NDJSON, één JSON-object per regel. Stuur invoer en opdrachten via afzonderlijk ondertekende `POST realtime/events` op een tweede verbinding. De app beheert opname, spraakdetectie en afspelen.

```swift
let settings = Data(#"{"require_macbook_pro":true,"allow_local_fallback":false}"#.utf8)
let stream = try await session.realtime(settings)
defer { stream.task.cancel() }
for try await line in stream.lines {
    guard let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
    if event["type"] as? String == "session.created",
       let info = event["session"] as? [String: Any], let id = info["id"] as? String {
        let message = #"{"type":"conversation.item.create","item":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hoe gaat het?"}]}}"#
        try await session.event(Data(message.utf8), sessionID: id)
        try await session.event(Data(#"{"type":"response.create"}"#.utf8), sessionID: id)
    }
    // Speel de base64-gedecodeerde delta van response.output_audio.delta direct af.
    // Stuur session.close via session.event wanneer de gebruiker het gesprek beëindigt.
}
```

Standaard draait `abliter8-ai/lfm3-2b-omni-abliter8-mlx`. Kies met `model` eventueel `LiquidAI/LFM3-Omni-2B`. Met `voice: "omni"` maakt het model zelf spraak en tekst. Kies `voice: "gradium/phonon-40m-nl"` om de antwoordtekst door Phonon te laten uitspreken. Bij functies bepaalt het model eerst of een aanroep nodig is. Het leest de argumenten niet voor. Optioneel zijn `instructions` en `max_output_tokens` (1–512, standaard 384).

**Controleer de uitvoerende Mac.** `session.created` geeft `session.id`, `model`, `voice`, `audio` en `host`. Het veld `session.model_running` is bij het openen nog onwaar. Wacht voor bewijs van laden op `response.model_running` met `model`, `response_id` en `host`. Gebruik `host.is_macbook_pro`, `hardware`, `identifier`, `device_id` en `route`. De aanpasbare naam bepaalt het apparaattype niet. De sessie blijft op één Mac. Bij verbindingsverlies open je een nieuwe sessie.

- `allow_local_fallback: false` weigert lokaal starten als de ingestelde voorkeurs-Mac wegvalt (HTTP 409, `fallback_disabled`).
- `require_macbook_pro: true` weigert elke andere of onbekende hardware (409, `macbook_pro_required`). Combineer beide voor alleen de Pro. Deze opties werken ook bij streaming via `speak`.
- Een ontbrekend model geeft 409 met `model_unavailable`. De API haalt geen modellen op. Een app kan één livegesprek tegelijk voeren. De afgelopen zes afgeronde beurten blijven in RAM tot het gesprek sluit, de stream verbreekt of de app 15 minuten geen invoer stuurt.

### Beurten en onderbrekingen

Stuur bij HTTP elk event met `session_id` van dezelfde gekoppelde app. De Swift-methode `session.event` voegt dit toe. Wacht steeds op de ontvangstbevestiging voor je het volgende event verstuurt.

| Event naar de server | Gedrag |
| --- | --- |
| `input_audio_buffer.append` | `audio` is standaard base64 van **16.000 Hz mono PCM S16LE**. Stuur bijvoorbeeld 100 ms per bericht, maximaal 30 seconden per beurt en 256 KiB per verzoek. Begin zodra je spraak detecteert. |
| `input_audio_buffer.commit` of `input_audio_buffer.clear` | Maak van de opname een beurt of gooi de invoer weg. Tekst kan ook via `conversation.item.create` zoals hierboven. |
| `response.create` | Start het antwoord. Volg `response.created`, `response.model_running`, `response.output_text.delta` en `response.output_audio.delta`. Elke audiodelta is afzonderlijk base64-gecodeerde **24.000 Hz mono PCM S16LE**. |
| `response.cancel` | Geef bij voorkeur `response_id` mee. De eerste nieuwe audio-invoer of een nieuw tekstbericht onderbreekt ook een lopend antwoord. Stop meteen je lokale speler, wis de afspeelbuffer en negeer late delen van de oude ID. De server meldt `output_audio_buffer.cleared` en `response.done` met status `cancelled`. |
| `conversation.item.truncate` | Stuur `item_id` als een afgerond antwoord nog speelde toen de gebruiker onderbrak. Zonder woordtijdstempels verwijdert de server de hele laatste beurt uit het geheugen. |
| `session.update` | Wijzig `session.instructions` of `session.tools` tussen beurten. |
| `session.close` | Sluit het gesprek. De app kan gekoppeld blijven. |

`response.output_audio.done` bevat het aantal samples. Controleer `response.done.response.status` op `completed`, `cancelled`, `incomplete` (tokenlimiet) of `failed`. Een event `error` bevat `error.code`. De server stuurt tijdens stilte `session.ping`.

### Functies in de gekoppelde app

Geef bij het openen of bij een update een lijst `tools` mee. Dit voorbeeld gebruikt één functie.

```json
{"tools":[{"type":"function","name":"get_weather","description":"Vraag het weer op voor een stad","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}]}
```

Lees `response.function_call_arguments.done`. Controleer `name`, ontleed de JSON-string `arguments` en valideer de argumenten en bevoegdheden zelf. Vraag expliciete bevestiging bij gevoelige acties. Alleen je app voert de functie uit. Antwoord voor elke `call_id` precies één keer met een ondertekend resultaat. Vraag vervolgens een nieuw antwoord aan. Vervang de voorbeeld-ID's door de ontvangen waarden.

```json
{"session_id":"session_…","type":"conversation.item.create","item":{"type":"function_call_output","call_id":"call_…","output":"{\"celsius\":18}"}}
```
```json
{"session_id":"session_…","type":"response.create","response":{"tool_choice":"none"}}
```

Gebruik `tool_choice: "auto"` voor eventuele vervolgoproepen. Een functieaanroep verleent geen computerrechten. De bestaande ondertekende bevestigingen voor computerbediening blijven gelden.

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
