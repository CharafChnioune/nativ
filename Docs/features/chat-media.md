# Media maken in de chat

Kies op de Mac een chatmodel dat tools ondersteunt. Zorg dat het gewenste mediamodel in Amsi Lab klaarstaat en dat de betreffende tool in deze chat aan staat. Een gekoppelde iPhone of iPad kan dezelfde route via de Mac gebruiken voor ondertekende verzoeken. De zelfstandige telefoonmodus voert deze Mac-tools niet uit.

- “Genereer een Nederlandstalig nummer over de laatste trein naar huis.”
- “Maak een liggende afbeelding van een rode zeilboot bij zonsopkomst.”
- “Maak een verticale video van een fiets die door een plas rijdt.”

Vermeld voor muziek desgewenst de taal, stijl, lengte, sfeer en of je zang wilt. Plak een eigen tekst in dezelfde opdracht. Zet voor een poster de gewenste letters tussen aanhalingstekens. Beschrijf voor een korte video één duidelijke beweging. Een creatief voorstel blijft een voorstel. De uitvoer is afhankelijk van het model.

## Wat de chat doet

1. Bij een duidelijke maakopdracht zonder bijlage maakt het chatmodel een intern JSON-plan. Het krijgt de opdracht, maximaal drie korte eerdere tekstberichten en aanwijzingen voor het beschikbare model. Bij een ongeldig plan volgt hooguit één herstelpoging. Andere formuleringen en bewerkingen met bijlagen gebruiken de gewone toolkeuze.
2. De app controleert de velden en bestaande toestemmingen. Een plan kan geen account, server, lokaal pad of model kiezen. Muziek en video gebruiken bij voorkeur het geschikte lokale model dat in de werkruimte is geselecteerd. Een externe dienst vereist een aparte keuze. Voor afbeeldingen blijft de bestaande modelkiezer beschikbaar.
3. De eigen server geeft ongebruikte modellen vrij voordat de generatie start. Een model dat nog werkt wordt niet geforceerd afgesloten. De chat volgt de bestaande taak en dient tijdens het wachten geen tweede aanvraag in.
4. De taakkaart verschijnt na ontvangst van het taaknummer. Voor een voltooid muziek- of videobestand controleert de chat de bibliotheek, taak, sessie, het bestand en de grootte. De lokale worker moet afsluiten. Voor afbeeldingen levert de bestaande beeldtool de bijlagen.
5. Na het vrijgeven van het mediamodel antwoordt het oorspronkelijke chatmodel met de uitkomst. In deze laatste stap zijn tools uitgeschakeld. Het resultaat blijft zichtbaar als de werkstappen inklappen. Via de details van de tool kun je het plan bekijken.

De onderstaande keuzes vertalen de modelhandleidingen naar de functies die de lokale MLX-profielen beschikbaar stellen. Instellingen zoals het aantal stappen blijven die van het geïnstalleerde profiel.

## Muziek

| Model en bron | Invulling van het plan |
| --- | --- |
| [ACE Music V1 Flash](https://github.com/ACE-Music/ACE-Music-V1-Flash/blob/main/docs/PROMPTING.md) | Korte Engelse klankbeschrijving van ongeveer 350 tekens. Zangtekst in de gevraagde taal, Engelse sectielabels op eigen regels, genummerde coupletten en herhaalde refreinen volledig uitgeschreven. Beschrijving en zangtekst samen maximaal 4.096 tekens. De duur is een bovengrens. |
| [ACE-Step 1.5 XL Turbo](https://github.com/ACE-Music/ACE-Step-1.5/blob/main/docs/en/Tutorial.md) | Compacte stijl- en klankbeschrijving van maximaal 512 tekens. Sectielabels sturen het verloop. De lokale XL-versie gebruikt een streefduur tussen 10 en 600 seconden. |
| [MiniMax Music-3](https://huggingface.co/MiniMaxAI/MiniMax-Music3) | Beschrijf hoe de instrumentatie verandert en hoe de stem herkenbaar blijft. Gebruik secties in de tekst. Het lokale profiel ondersteunt maximaal 300 seconden. |
| [Stable Audio 3 Small en Medium](https://kb.stability.ai/knowledge-base/stable-audio-3-prompt-guide) | Instrumentaal. Beschrijf de geluidsbronnen, speelwijze, ritmiek en opnametextuur. De profielen ondersteunen respectievelijk 120 en 380 seconden. Voor een lied met zang is een zangmodel nodig. |

Het plan bevat een titel, beschrijving, arrangement, productie, tempo, duur, zangkeuze en tekst. Als het profiel geen afzonderlijke BPM-instelling biedt, gaat het tempo als aanwijzing mee in de beschrijving. Dat garandeert geen exact tempo. De contracten staan in [de muziekcatalogus](../../PythonDistribution/Overlay/nativ_music/catalog.py) en [de lokale workers](../../PythonDistribution/Overlay/nativ_music/workers.py).

## Afbeeldingen

Het plan scheidt onderwerp, compositie, belichting en stijl van de afmetingen en het aantal afbeeldingen. Het beschrijft de volgende keuzes in natuurlijke taal.

- [Qwen Image 2.1](https://huggingface.co/Qwen/Qwen-Image-2.1) krijgt materiaal, ruimtelijke relaties en precieze tekstplaatsing. De chat adviseert op Macs vanaf 48 GiB grotere maten tot 2.048 pixels per zijde. De beeldtool controleert de uiteindelijke afmetingen.
- [FLUX](https://docs.eu.bfl.ai/guides/prompting_unified_basics) krijgt medium, onderwerp, plaatsing en licht. Voor [Ideogram](https://docs.ideogram.ai/prompting/prompting) en [ERNIE Image](https://huggingface.co/baidu/ERNIE-Image/blob/main/README.md) ligt de nadruk op de leesvolgorde, tekstblokken en uitlijning.
- [Bonsai](https://huggingface.co/prism-ml/bonsai-image-ternary-4B-mlx-2bit/blob/main/README.md) krijgt een voorkeur voor 1.024 pixels en veelvouden van 32. Voor [Z-Image](https://huggingface.co/Tongyi-MAI/Z-Image-Turbo/blob/main/README.md) beschrijft de planner de gewenste details positief.
- Voor [LLaDA Image](https://huggingface.co/inclusionAI/LLaDA-Image/blob/main/README.md) en [MiniMax H3 Image](https://huggingface.co/MiniMaxAI/MiniMax-H3-Image/blob/main/README.md) noemt het plan herkenbare eigenschappen, positie en licht. Voor [MOSS Image](https://huggingface.co/OpenMOSS-Team/MOSS-Image-Base/blob/main/README.md) en [Mage Flow](https://huggingface.co/SceneWorks/Mage-Flow) zet het de scène om in doorlopende beschrijvende tekst.

## Video

De app kiest de grootste beschikbare voorinstelling die past bij de gevraagde oriëntatie en tekst-naar-video. Lengte en geluid volgen [de lokale videocatalogus](../../PythonDistribution/Overlay/nativ_video/catalog.py).

| Model en bron | Invulling van het plan |
| --- | --- |
| [LTX 2.3 en 2.5](https://docs.ltx.io/open-source-model/usage-guides/prompting-guide/) | Eén doorlopende scène in de tegenwoordige tijd, met beweging, camera, licht en synchroon omgevingsgeluid. Ongeveer vier seconden bij 2.3 en vijf bij 2.5. |
| [Wan 2.2](https://www.alibabacloud.com/blog/model-studio-wan-video-generation-prompts-recipe_602777) | Eén onderwerp, omgeving, actie, snelheid, camera en licht. Het lokale profiel maakt ongeveer drie seconden stille video. |
| [MiniMax H3](https://huggingface.co/MiniMaxAI/MiniMax-H3/blob/main/docs/VIDEO_PROMPT_WRITING_GUIDE_base_en.md) | De adapter beschrijft de opname in tijdsvolgorde en zet omgevingsgeluid in een apart veld. Het lokale profiel biedt alleen liggend beeld. De bestaande voorwaarden voor beschikbaarheid blijven gelden. |
