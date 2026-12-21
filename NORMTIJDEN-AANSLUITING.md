# Normtijden aansluiten op Amsi Lab

## Onafhankelijke controle op 21 december 2026

De tweede versie (**R2**) is gebouwd in een afzonderlijke macOS-testmap. Alle 77 tests uit de zeven MCP-testgroepen slaagden, waaronder 34 voor Normtijden. Xcode waarschuwde over een al bestaande ontbrekende afhankelijkheid van de testtarget. Voor deze proef is eerst de app gebouwd en daarna de testtarget. De geïnstalleerde app, bestaande MCP-instellingen en het persoonlijke browserprofiel zijn ongemoeid gelaten.

Een aanvullende integratieproef gebruikte de Swift-host uit deze versie, de Python-helper, het lokale MLX-model van Amsi Lab en een afzonderlijk Chrome-testprofiel met een fictieve normensite. De uitgeschakelde verbinding bood geen opdrachten aan. Na inschakeling werden 13 opdrachten gevonden. Een bestand buiten de gekozen map werd geweigerd. De twee fictieve offertes in die map, een Excel-bestand en een PDF, gaven elk € 10 rekenverschil en € 100 afwijking. Beide dossiers waren zichtbaar in het testprofiel. Na uitschakelen verdwenen de opdrachten weer.

Zonder toestemming voor gedeelde opslag bleef van de € 110 alleen het controleerbare deel van € 35 in het rapport staan. Met een fictief deelrecht in de tijdelijke database bleef € 110 bewaard en werd de norm opnieuw gebruikt. Dit bewijst de lokale koppeling. Het geeft geen rechten op echte normgegevens of gedeelde toegang vanaf andere computers.

Voor gebruik is een build met deze wijzigingen nodig, plus een apart aangesloten Chrome-extensie en helper. De knop **Controleer offerte…** zet een verzoek klaar. De gebruiker plakt en verstuurt het zelf in de chat en geeft daar de gebruikelijke toestemmingen.

## Wat de gebruiker kan

Extensies → MCP → groep **Normtijden**:

- **Stel in…**: kies `helper/mcp.py`, kies apart één map met offertes, laat Python automatisch zoeken of kies het zelf. Bewaren controleert alles eerst.
- **R2** "Zet aan voor agenten" staat bij een nieuwe aansluiting **uit**. Aanzetten kan in het instelscherm of met de schakelaar in de lijst; bij wijzigen blijft de bestaande stand staan.
- Status (aantal tools, bezig, fout met reden), aan/uit, opnieuw verbinden, wijzigen, verwijderen.
- **R2** **Controleer offerte…** (alleen als Normtijden verbonden is): kies een pdf of xlsx in de vrijgegeven map. Er opent een scherm met drie stappen en het kant-en-klare verzoek voor de chat, met het echte pad en de exacte toolnamen van de verbonden helper in de juiste volgorde (`submit_quote`, dan `check_quote`; `view_result` en `resolve_uncertainty` als de helper ze aanbiedt). Er wordt pas gekopieerd na een klik op **Kopieer verzoek**. Versturen en de toestemming per tool blijven in de chat, zoals bij elke MCP-tool.

Zonder instellen bestaat er geen aansluiting: niets wordt geïnstalleerd, gezocht of aangezet.

## Wat er wordt bewaard en gestart

Een gewone `MCPServerConfig` met `catalogID` `normtijden`:

| Veld | Waarde |
|---|---|
| `command` | absoluut pad van Python 3.10+ |
| `arguments` | `[absoluut pad van mcp.py]` (losse argumenten, geen shell) |
| `environment` | `NORMTIJDEN_BIJLAGEN` = precies de gekozen map, `NORMTIJDEN_AGENT` = `amsi` |

`NORMTIJDEN_MAP` wordt nooit gezet of doorgegeven: de helper gebruikt zijn eigen standaardmap. Rechten, delen en normen blijven bij de helper.

## Grenzen

- Helper: volledig pad, heet `mcp.py`, met `opdrachten.py` ernaast.
- Map: volledig pad, bestaande map, opgeslagen als echte map. Geweigerd: `/`, de thuismap en alles daarboven, en een pad met `:` of regeleinde.
- Python: versie wordt aan de interpreter zelf gevraagd; `/usr/bin/python3` wordt niet gestart.
- Bij elke start controleert de host de aansluiting opnieuw.
- **R2** Bij **elke toolaanroep** dezelfde controle: is de goedgekeurde map nog precies dezelfde echte map (niet vervangen door een koppeling), staat de helper er nog, is de configuratie ongewijzigd. Zo niet, dan gaat geen enkele aanroep naar de helper, ook niet een zonder `path`.
- **R2** Een `path` moet een leesbaar, gewoon bestand met extensie pdf of xlsx binnen de map zijn, ook na het volgen van koppelingen (naam én doel). De helper krijgt het echte pad. Een map, een koppeling naar iets anders of naar buiten, en een onleesbaar bestand worden geweigerd.
- Andere MCP-servers: ongewijzigd.

## Bevindingen uit de controle (R2)

1. **Bewaren na annuleren of wijzigen.** `NormtijdenMCP.SaveGate` laat één controle tegelijk toe. Het resultaat telt alleen als de controle niet is geannuleerd en de keuzes nog dezelfde zijn. Tijdens de controle zijn de keuzes en Bewaar uitgeschakeld. Annuleren en sluiten van het scherm trekken de controle in; het hoofdscherm bewaart bovendien alleen voor het scherm dat nog open staat.
2. **Python-proef.** Na een time-out wordt het proces gestopt (eerst beëindigen, dan afdwingen) en wordt de afsluitstatus niet gelezen. De uitvoer wordt zonder blokkeren gelezen, zodat een achtergebleven kindproces de proef niet laat hangen.
3. **Handgemaakte servers.** Bewaren wijzigt of verwijdert alleen nog de beheerde aansluiting (zelfde id). Een met de hand toegevoegde server voor `mcp.py` blijft met al zijn opties onder Aangepast staan. Start hij dezelfde helper, dan meldt de groep Normtijden dat met naam; de gebruiker kiest zelf wat hij uitzet of verwijdert.
4. **Map en bestand bij elke aanroep**: zie Grenzen.
5. **Controleer offerte…**: zie boven. Rechtstreeks een chat starten is niet gebouwd: het MCP-scherm heeft geen veilige ingang naar de chat, en een verzoek automatisch versturen zou de toestemming van de gebruiker voorbijgaan.

## Gewijzigde bestanden

| Bestand | Wijziging |
|---|---|
| `Sources/Nativ/Features/MCP/MCPServerCatalog.swift` | `enum NormtijdenMCP`; R2: `SaveGate`, `Choices`, `duplicates`, `checkTools`, `checkRequest`, `checkedToolArguments`, strengere `validatedQuote`, nieuwe Python-proef, geen `removeAll` meer |
| `Sources/Nativ/Features/MCP/MCPHostManager.swift` | startcontrole, `NORMTIJDEN_MAP` niet doorgeven; R2: controle bij elke aanroep en het echte pad doorgeven |
| `Sources/Nativ/Features/Extensions/MCPSectionView.swift` | groep Normtijden en instelscherm; R2: bewaren via `SaveGate`, standaard uit, melding van doublures, Controleer offerte… met verzoekscherm |
| `Sources/Nativ/Resources/Localizable.xcstrings` | Nederlandse teksten, ook voor het verzoek zelf |
| `Tests/NativTests/MCPServerCatalogTests.swift` | `NormtijdenMCPTests` en `NormtijdenMCPHostTests` |

Geen nieuw bestand in een target, geen wijziging aan projectbestanden, engines, serverlimieten of MLX. `NormtijdenReferentie/` is alleen gelezen.

## Geteste onderdelen van R2

Alle gegevens zijn verzonnen en staan in een tijdelijke map.

- `testOnlyOneCheckRunsAndItsResultCountsOnce`, `testCancelledOrOutdatedCheckSavesNothing`: dubbel bewaren, annuleren, verouderde keuze.
- `testSlowInterpreterIsStoppedWithoutWaitingForIt`: een interpreter die niet antwoordt en een die een kindproces achterlaat.
- `testHandmadeServersKeepTheirOptionsAndAreOnlyReportedAsDoubles`, `testSecondManagedConnectionIsReportedAndTheFirstKeepsItsIdentity`.
- `testOnlyAReadableRegularPdfOrXlsxCounts_AlsoBehindLinks`, `testEveryCallChecksTheApprovedFolderAndForwardsTheRealFile`.
- `testCheckRequestNamesTheExactToolsInOrder`, `testNoRequestWithoutAConnectedHelperThatOffersBothTools`.
- Host: `testRunningHelperGetsTheRealFileAndNoCallOnceTheFolderPointsElsewhere`; de eerste hosttoets controleert nu ook de exacte toolnamen voor het verzoek.

Aangepast: de namaak-helper biedt nu vier tools aan (was twee), dus de aantallen in de bestaande hosttoetsen zijn 4. De oude toets voor het overnemen van een handgemaakte server is vervangen, omdat overnemen niet meer gebeurt.

## Niet bewezen

- **Het scherm** van R2 is niet bekeken: het verzoekscherm, de uitgeschakelde keuzes tijdens de controle, de melding van doublures en de nieuwe Nederlandse teksten.
- **Het verzoek in een echte chat**: of het lokale model de tools in de gevraagde volgorde aanroept, de voortgang meldt en vragen voorlegt, is niet geprobeerd. De toetsen bewijzen alleen dat de tekst het pad en de exacte toolnamen in volgorde bevat.
- **`SaveGate` in het scherm**: de regels zijn getoetst, de bedrading in SwiftUI (annuleren, sluiten met Escape, `onDisappear`) niet.
- **Tussen controle en lezen** kan een bestand of map nog worden verwisseld; de helper lost het pad daarna zelf opnieuw op. De host verkleint dat venster, sluit het niet.
- **Onleesbaar bestand**: die toets werkt niet als de tests als root draaien.
- Alle 38 toegevoegde Nederlandse teksten staan met de verwachte waarden in de testbuild. De weergave van de ingevulde tekst in een geopend venster is nog niet bekeken. Sommige foutmeldingen met paden zijn Engelstalig.
- Uit de eerste ronde nog open: automatisch Python vinden op een echte machine; de toets voor `NORMTIJDEN_MAP` kan slagen zonder iets te bewijzen als het toetsproces zijn omgeving niet opnieuw leest.

## Nog niet gebouwd

- De controle rechtstreeks vanuit Amsi Lab starten in een chat, zonder plakken.
