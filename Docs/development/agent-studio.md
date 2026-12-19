# Agent Studio in Amsi Nativ

Open **Agent Studio** in de zijbalk of via het teamicoon rechtsboven in een chat. De editor gebruikt het bestaande hoofdvenster. Met **Chat** keer je terug. Amsi bewaart teams in de eigen Application Support-map onder `AgentStudio/teams.json`.

## Eerste opdracht

1. Kies **Samenvatter**, plak een tekst in **Opdracht voor het team** en kies **Test**. Deze korte proef gebruikt je geselecteerde taalmodel via de lokale Amsi-server met maximaal 512 tokens per antwoord. Waar het model dat ondersteunt, schakelt Amsi het uitgebreide denkproces voor de korte proef uit. Kies **Volledige simulatie met modelinstellingen** in het menu naast **Test** om je gewone instellingen te gebruiken. Toolblokken krijgen tijdens beide proeven alleen hun ingestelde voorbeeldantwoord. Ontbreekt dat, dan stopt die stap.
2. Open **Uitvoering** voor de invoer, het antwoord en de gebruikte Mac. Met **Start** voer je het huidige ontwerp uit. Een afgerond resultaat gaat naar het gekoppelde gesprek. Een start kan echte tools gebruiken. Controleer de regels en de doel-Mac vóór het starten.
3. Klik of sleep nieuwe blokken op het canvas. Verbind de uitgang met een invoer. Een voorwaarde heeft een Ja- en een Nee-uitgang. De editor weigert lussen. Versleep meerdere blokken samen met Shift of Command. Je kunt vanuit **Team** dezelfde agent bewerken.
4. Met **Publiceer** leg je de versie voor geplande taken vast. **Versies** laat je wijzigingen vergelijken en een ontwerp herstellen. De lokale rechten blijven apart bewaard. Een lopende opdracht houdt zijn eigen werkstroom.
5. Met het menu naast de teamnaam exporteer je een bewerkbaar JSON-bestand. Een import krijgt een nieuwe teamidentiteit, een uitgeschakelde planning en geen automatisch toegekende rechten. Instructies, voorbeeldgegevens en invoer staan in de export. Verwijder daarin opgenomen privégegevens vóór het delen.

## Ontwerpen en bijsturen

Begin in een chat met ‘Maak een team dat modelkaarten vergelijkt’. Gebruik in de gekoppelde chat bijvoorbeeld `/team Noem de redacteur Eindredactie` of `/team start Vergelijk deze twee rapporten`. Selecteer eerst het bedoelde team. De invoerbalk in de studio werkt ook zonder voorvoegsel.

De editor kan een hernoeming direct verwerken. Voor grotere wijzigingen verschijnt een voorstel. Je kunt daarin blokken bewerken, het voorstel afwijzen of toepassen. De studio herkent onder meer ‘voortaan’ en ‘vanaf de volgende keer’. Tijdens een opdracht pas je de gekozen geldigheid aan in **Uitvoering**. Een aanwijzing beïnvloedt volgende stappen. Afgeronde handelingen veranderen hierdoor niet.

## Uitvoering en bevoegdheden

- **Vast** volgt de verbindingen. **Deels autonoom** maakt eerst een taakverdeling. **Autonoom** laat de manager daarnaast per agent een vervolgopdracht uitwerken. De manager houdt de vastgelegde controles en toolblokken aan.
- Elk agentblok start een afgeschermde CrewAI-opdracht. Het gebundelde Python-proces heeft geen rechtstreekse netwerktoegang nodig. Een modelvraag gaat terug naar Swift en via de bestaande MLX-server naar het geschikte apparaat. CrewAI gebruikt geen externe modeldienst of ingebouwde clouddatabase.
- Kies per toolblok een echte actie, de doel-Mac, een voorbeeldantwoord en een regel. Team-, agent- en toolregels gelden samen. Blokkeren gaat voor vragen, vragen gaat voor automatisch. Terminal, computerbediening, het werkpaneel en acties met een afgeschermde ontvanger vereisen een concrete beoordeling. De machtigingen van macOS blijven van toepassing.
- Bij **Start** controleert de studio vooraf of de tools voor deze Mac beschikbaar zijn. Een uitgeschakelde ingebouwde tool kun je in het eigenschappenpaneel weer inschakelen voor Amsi. Dat verandert ook de beschikbaarheid buiten de studio. Per team blijven de toegangsregels gelden.
- De agendatool gebruikt de agenda die je in het blok kiest. Geef begin en einde met tijdzone op. Controleer de actie voordat je haar toestaat. Gebruik voor praktijktests een aparte testagenda. Een mislukte bevestiging van een mogelijk uitgevoerde handeling vereist controle. De studio herhaalt die stap niet automatisch.
- **Geheugen** ondersteunt opdracht, agent, team, project en persoonlijk gebruik. De voorgestelde reikwijdte is aanpasbaar. Verwijderen sluit de herinnering uit van nieuwe aanvragen. Bestaande resultaten, opdrachten en eerdere chatberichten blijven in de geschiedenis staan.
- **Leren** vergelijkt een aanpassing aan de instructie van de eerste agent met de oorspronkelijke instructie. Geef oefenvoorbeelden en apart gehouden controlevoorbeelden. De vergelijking gebruikt vaste tekstcriteria en gesimuleerde tools. Automatische publicatie vereist een hogere score en alle controles geslaagd. Met **Eerst beoordelen** blijft een geteste verbetering na het wisselen van team of herstarten beschikbaar in **Ontwerp**. Een gewijzigde instructie wordt een concept. Bij een gewijzigde testset moet de vergelijking opnieuw plaatsvinden. Werkstromen met voorwaarden vergen handmatige beoordeling.
- Kies in het creatief sjabloon een lokale videobron en muziek. In **Uitvoering** kun je scènes vervangen, herschikken, inkorten en een film exporteren. De montagelijst vraagt redactionele controle.

## Samenwerking tussen Macs

Beide Macs moeten dezelfde Studio-versie draaien, met de bestaande Amsi-koppeling via Tailscale. De studio synchroniseert ontwerp, geheugen en voortgang. De lokale toegangsregels en agenda blijven per Mac ingesteld. De status staat in **Planning**. Een aanroep op de Air kan op de Pro worden berekend. Dit verplaatst geen handeling in een app.

De Mac met het meeste fysieke geheugen plant de dagelijkse uitvoering. Kies **Alleen de laatste** of **Elke gemiste dag** en stel de tijdzone in. Per team is er één dagelijkse planning. Amsi controleert die tijdens het draaien van de app en haalt gemiste tijdstippen bij de volgende start in. Bij uitval van de primaire Mac kan een andere gekoppelde Mac een taak zonder toolblokken overnemen als het model daar beschikbaar is. Bij herstel kan de primaire Mac een mislukte berekening één keer overnemen. **Alleen de laatste** laat een nieuw overzicht doorgaan na een eerdere mislukte berekening zonder tools. Een onzekere of nog te beoordelen handeling blijft wachten. Grote taken zijn afhankelijk van de bestaande MLX-geheugenbewaking.

Een tool voor een andere Mac wacht op overdracht. Draag de taak vanuit **Uitvoering** over en kies **Hervat** op de doel-Mac. Die controleert de bevoegdheden opnieuw. Onzekere acties blokkeren overdracht. Bewerkingsconflicten staan bij **Versies** of **Geheugen**. Bij meer dan 16 MB per synchronisatiebericht stopt de synchronisatie met een melding.

## Validatie

De Swift-bronnen staan onder `Sources/Nativ/Features/AgentStudio`, de interne worker in `PythonDistribution/Overlay/nativ_studio` en de vastgezette extra pakketten in `PythonDistribution/Requirements/studio-crew-macos-arm64.txt`. Maak na nieuwe bronbestanden het project opnieuw aan met XcodeGen. Volg de [bouwprocedure van de fork](fork-maintenance.md). De eerste bouw moet de Python-resources installeren.

De tests `Studio*Tests` controleren onder meer de native weergaven, de CrewAI-koppeling, gesimuleerde tools, onzekere uitkomsten, interacties op het canvas, versiebeheer, agendacontroles, tijdzones en overdracht. `scripts/tests/test_studio_peers.py` controleert de uitwisseling via de bestaande peerverbinding. Voor een vrijgave blijven praktijktests op beide Macs met de doelmodellen en echte, vooraf gekozen testbestanden nodig.


## Praktijkverslag van de lokale testversie

De proef van 19 december 2026 gebruikte de werkmap bovenop Git-versie `86f735f2`, de lokaal ondertekende Debug-app, CrewAI 1.15.54 en het bestaande MLX-model `Huihui-Qwen4-35B-A3B-abliterated-4bit`. De volledige productietest van de vijf scenario’s staat nog open.

Op de Pro zijn alle vijf teams via het native venster gestart met **Test**. De tabel geeft de tijd tussen het aanmaken en afronden van de opgeslagen opdracht. De agenten gebruikten het echte taalmodel. De toolblokken gebruikten voorbeeldgegevens. Bij alle vijf proeven bleef het aantal echte toolaanroepen nul. De Air ontving deze vijf afgeronde opdrachten via de bestaande koppeling.

| Team | Stappen en tijd op de Pro | Bewijs | Openstaande praktijkproef |
| --- | --- | --- | --- |
| Onderzoeksbureau | 5 in 32,64 s | Twee fictieve bronnen gaven 4 en 6 bits voor 8 miljard parameters. In het rapport staan beide bronnen, de afwijking en de berekende 3,73 en 5,59 GiB. | Met ingeschakelde zoektool actuele modelkaarten ophalen en de claims toetsen. |
| Softwareteam | 6 in 43,52 s | De tester kreeg de voorbeeldgegevens van de schrijfactie en de PDF-controle. Een test controleert of beide versiebewijzen aankomen. | Dezelfde bron op beide Macs bouwen, de notitie-app bedienen en de geëxporteerde PDF met PDFKit lezen. |
| Creatieve studio | 5 in 19,05 s | De montageplanner kreeg het draaiboek en alle gesimuleerde mediaresultaten. De AVFoundation-proef leverde daarnaast een film van 30 seconden met audio en een variant met een vervangen scène op. | Alle bronmedia met de gekozen lokale modellen maken en het eindresultaat inhoudelijk beoordelen. |
| Mac-assistent | 4 in 6,74 s | De proef gebruikte een voorbeeldpagina, een bestandsbewijs en een agendaresultaat. Losse tests controleerden tijdzones en onzekere uitkomsten. | Op de Air een bijlage opslaan en precies één gebeurtenis in een gekozen testagenda verifiëren na een onderbreking. |
| Lerend team | 1 in 3,32 s | Het model beantwoordde de telvraag. Afzonderlijke tests met vaste antwoorden meten een verbetering van 1/3 naar 3/3, automatische en handmatige invoering, regressies en versieherstel. | De volledige verbetercyclus met vrije modelantwoorden vergelijken en op beide Macs terugdraaien. |

### Overige controles

- De samenvatter leverde op de Pro een Nederlands antwoord via de gebundelde CrewAI-worker en MLX. Een gestopte opdracht kon opnieuw worden uitgevoerd. Een eerste langdurige onderzoeksproef hield de rekenvergrendeling na stoppen vast. Na omschakeling naar streaming kwam die bij een herhaling binnen 0,24 seconde vrij. Dit is één meting.
- Op beide Macs renderden de bibliotheek en 49 combinaties van teams en tabbladen met een bewaard chatconcept. De test gebruikte native AppKit-weergaven op twee vensterformaten en licht en donker uiterlijk. Op de Air ontbrak toegang voor bediening via de externe testverbinding. Handmatige bediening en een VoiceOver-controle op de Air staan open.
- In de native prestatietest met 100 blokken en 150 verbindingen bleven alle 100 selecties per Mac onder 100 ms. Het 95e percentiel was 15,54 ms op de Pro en 26,02 ms op de Air, gemeten tot en met het verwerken van de weergave buiten beeld. De proef meet geen schermverversing of langdurige belasting.
- De apps meldden twee verbonden Macs. Zowel op de Pro als op de Air zijn de vijf voltooide proeven teruggevonden. De onderbrekings-, overdrachts- en inhaaltests gebruikten gecontroleerde toestanden. Een fysieke verbindingsonderbreking tijdens een echte toolactie is nog niet beproefd.
- De volledige Xcode-controle vóór de laatste aanpassing aan het bewaren van leeradviezen doorliep 2.096 XCTest-gevallen met 8 overgeslagen en nul fouten. De verplichte testklassen zijn gecontroleerd via `verify_translation_test_results.py`. De afzonderlijke optionele kwalificatie van het vertaalmodel is overgeslagen. De Swift Testing-reeksen van 92 en 34 tests slaagden, evenals de 34 SwiftPM-tests. De Python-controle doorliep 486 tests waarvan 3 overgeslagen.
- Na de laatste wijziging zijn alle 61 Studio-tests op de Pro en alle 61 op de Air geslaagd. Daaronder vallen het bewaren en afwijzen van een leeradvies na een herstart. De Pro heeft daarnaast de vertaaltests opnieuw doorlopen met alleen de optionele lokale kwalificatie overgeslagen.
