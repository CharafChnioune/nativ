# iPhone en iPad als deelnemer aan MLX-inferentie

Onderzocht voor deze fork op 13 december 2026. De huidige build biedt alleen Macs als rekenapparaat aan. De geheugenplanner telt geen iPhone of iPad mee.

## Wat is haalbaar?

| Gebruik | Advies | Wat nog moet worden aangetoond |
| --- | --- | --- |
| Prompt versturen vanaf een iPhone of iPad | Bouw eerst een Swift-client die via Tailscale aan één Mac koppelt. | Koppeling, intrekking en hervatting na verlies van de verbinding met een echte iPhone of iPad. |
| Een volledig klein model op het mobiele apparaat draaien | Onderzoek de [Nativ SDK voor Swift](https://github.com/Neywa-Labs/nativ-sdk-swift). Die ondersteunt iOS en iPadOS vanaf versie 17 op een fysiek apparaat met geschikte Metal-GPU. | Controleer per model de ondersteuning, beschikbare procesruimte, piekbelasting, temperatuur en het energieverbruik op het doelapparaat. |
| Een deel van een groter model draaien | Experimenteel. De [Swift-binding van MLX](https://github.com/ml-explore/mlx-swift/blob/main/Source/MLX/Distributed.swift) heeft een ringbackend. | Bewijs eerst dat de iOS-build de ring bevat, dat de Swift- en Pythonprocessen dezelfde collectieve operaties uitvoeren en dat de bibliotheek van de oprichter op iOS uitsluitend de toegewezen lagen kan laden. |

De Mac-versie start afzonderlijke Pythonprocessen en gebruikt lokale sockets en bestandsvergrendeling. Een mobiele deelnemer heeft een eigen Swift-doel nodig. Start met de app zichtbaar en actief. Controleer `MLXDistributed.isAvailable(.ring)`, gebruik daarna `MLXDistributed.initialize(backend: .ring, strict: true)` en valideer de werkelijke groepsgrootte en rang. Een succesvolle initialisatie bewijst alleen dat de communicatiegroep bestaat. De [MLX-documentatie](https://ml-explore.github.io/mlx/build/html/usage/distributed.html) beschrijft de onderliggende collectieve communicatie.

## Grenzen van achtergrondwerk

Apple ondersteunt [door de gebruiker gestarte, doorlopende achtergrondtaken](https://developer.apple.com/documentation/BackgroundTasks/performing-long-running-tasks-on-ios-and-ipados). GPU-gebruik op de achtergrond vraagt de [Background GPU Access-capability](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.background-tasks.continued-processing.gpu). Controleer eerst of het apparaat GPU-werk ondersteunt via `supportedResources`. Vraag alleen dan `.gpu` aan. Het systeem kan het werk beëindigen. Een mobiele deelnemer mag daarom nooit als permanent beschikbaar gelden.

Test bij verlies van netwerk, vergrendelen van het scherm, lage batterij, geheugenwaarschuwingen en oververhitting. Stop bij uitval de hele inferentie, geef alle claims vrij en laat de gebruiker opnieuw starten. Stuur geen tweede kopie van een lopende prompt zonder expliciet verzoek.

## Capaciteit van een model met 1.000 miljard parameters

Bij 4 bits per gewicht is de ondergrens 500.000.000.000 bytes, of ongeveer 466 GiB. De [modelkaart van Kimi K2.5](https://huggingface.co/moonshotai/Kimi-K2.5) vermeldt 1.000 miljard totale en 32 miljard actieve parameters. Het lagere aantal actieve parameters verkleint de hoeveelheid rekenwerk per token. Alle experts moeten beschikbaar blijven als er geen gewichten van schijf worden gewisseld.

Een Mac met 128 GiB en een Mac met 16 GiB geven met de systeemreserve (25% van het geheugen, minimaal 4 GiB en maximaal 16 GiB) samen hoogstens 124 GiB ruimte voor MLX. Beschikbaar RAM, Metal, de context, de gedeelde gewichten, kwantisatiegegevens en tijdelijke buffers beperken dit verder. Toets elk specifiek checkpoint daarom aan de feitelijke capaciteit per apparaat. Een geslaagde rekensimulatie voor extra Macs zegt niets over de snelheid van een fysieke groep of de ondersteuning van een specifieke modelfamilie.
