import Foundation

/// Shared by the native chooser and by StudioTemplate.make. Only a fixed public
/// query is sent to search_sources. The project is read in its own later step.
struct StudioPropertyWorkflow {
    struct Lookup {
        let title: String
        let command: String

        init(_ title: String, _ code: String, _ terms: String) {
            self.title = title
            command = "/bronnen [\(code)] \(terms)"
        }

        static let policy = Self("Inkoop Amsterdam", "amsterdam", "pagina 33")
        static let guide = Self("Proportionaliteit", "gids", "voorschriften 3.9A 3.9B 3.9C 3.9D 3.9E")
        static let mandate = Self("Mandaat Amsterdam", "mandaat", "Gemeentelijk Vastgoed opdrachten vastgoedexploitatie")
        static let renewal = Self("Regels verbouw", "bbl", "verbouw rechtens verkregen niveau energiezuinigheid")
        static let asbestos = Self("Asbestonderzoek", "asbest", "asbestinventarisatierapport sloopwerkzaamheden 1994")
    }

    let icon: String
    let description: String
    let file: String
    let question: String
    let sources: [Lookup]
    let role: String
    let assignment: String
    let check: String
    var annex: String? = nil
}

extension StudioTemplate {
    var propertyWorkflow: StudioPropertyWorkflow? {
        switch self {
        case .purchaseRoute:
            .init(
                icon: "eurosign.square", description: "Opdrachtwaarde, procedure en mandaat", file: "Inkooproute",
                question: "Bepaal voor dit Amsterdamse project de inkooproute en maak een controleerbare raming uit de projectstukken.",
                sources: [
                    .init("Opdrachtwaarde", "aw", "artikelen 2.13 2.14 2.15 2.16 2.17 2.18"),
                    .init("Europese drempels", "eu", "Klassieke overheid"),
                    .policy, .mandate
                ],
                role: "Inkoopadviseur",
                assignment: """
                    Lever een onderbouwde beslisnotitie en rekenblad in Markdown. Baken samenhangende behoeften af. Classificeer werk, levering,
                    dienst, gemengd of bijzonder regime en motiveer het hoofdvoorwerp. Controleer bestaande raamcontracten en maximale waarde.
                    Geef per perceel de hoeveelheid × eenheidsprijs, prijspeil, looptijd, verlengingen en opties. Tel zonder dubbeltelling op tot
                    de geraamde opdrachtwaarde exclusief btw. Scheid investeringsbudget, btw, risico en exploitatie. Toon onzekerheden en
                    scenario’s aan weerszijden van een geraakte drempel. Vergelijk met de actuele Europese en Amsterdamse grensbedragen.
                    Geef procedure, minimale stukken, marktbenadering, motivering, mogelijke afwijking, Lead Buyer, budgethouder en mandaat.
                    """,
                check: "Herbereken bedrag, looptijd en grensgevallen inclusief gelijkheid. Toets splitsing, ontbrekende posten en uitzonderingen. Een onbewezen interne bevoegdheid blijft open."
            )
        case .renovationSpecification:
            .init(
                icon: "ruler", description: "Werkpakketten, keuringen en aparte meetstaat", file: "Bestek-verbouwing",
                question: "Schrijf een uitvoerbaar conceptbestek voor de verbouwing en maak een afzonderlijke meetstaat met dezelfde postnummers.",
                sources: [.renewal, .asbestos, .guide,
                          .init("Technische eisen", "aw", "technische specificaties gelijkwaardig normen")],
                role: "Bestekschrijver",
                assignment: """
                    Schrijf het hele bestek in eigen woorden. Nummer de hoofdstukken en werk ieder toepasselijk pakket inhoudelijk uit.
                    1 Documentbeheer, begrippen, locatie, peildatum, revisies, rangorde en bijlagen.
                    2 Gebruiksfuncties, opdrachtgever, gebruiker, demarcatie, werkgrenzen, interfaces, uitgesloten en door derden uit te voeren werk.
                    3 Vergelijk traditioneel, bouwteam en geïntegreerd. Benoem ontwerpverantwoordelijkheid, gekozen voorwaarden en editie,
                    afwijkingen, prijsbasis, stelposten, betaling, wijzigingen, verzekering, garanties, planning en overleg.
                    4 Bestaande toestand, onderzoek, vergunningen, monumentale waarden, asbest, V&G, omgeving, hinder en fasering bij openblijven.
                    5 Werkpakketten voor demontage en hergebruik, casco, dak, gevel, binnenbouw, afwerking, elektra, werktuigbouw,
                    brandveiligheid, terrein en herstel. Motiveer uitsluitingen. Geef per post ID, ruimte, afbakening, materiaalprestatie,
                    meetbare eis, gelijkwaardigheid, tolerantie, aansluiting, uitvoeringsvolgorde, keuringsmoment, bewijs en verantwoordelijke.
                    6 Meetstaat met post-ID, tekening en revisie, meetregel, formule, bruto, aftrek, netto, eenheid, verrekening en onzekerheid.
                    7 Beproeving, oplevercriteria, revisies, instructies, onderhoud en nazorg. Sluit af met bijlagenregister en ontbrekende gegevens.
                    """,
                check: "Kruis alle posten met meetstaat en tekeningen. Herreken maten. Zoek doublures, ontbrekende raakvlakken, verborgen merkspecificaties en onmeetbare acceptatiecriteria. Presenteer geen gelicentieerde STABU- of RAW-tekst.",
                annex: "Meetstaat"
            )
        case .tenderAudit:
            .init(
                icon: "checklist", description: "Dekking van alle stukken en toets aan de Gids", file: "Dossiertoets",
                question: "Toets alle aangeleverde aanbestedingsstukken voor Amsterdam. Lever een dekkingsmatrix en concrete tekstcorrecties.",
                sources: [
                    .init("Voorschriften Gids", "gids", "voorschriften 3.4A 3.4B 3.5B 3.5F 3.5G 3.9D"), .guide,
                    .init("Aanbestedingsbesluit", "besluit", "artikelen 10 11"),
                    .init("ARW voor werken", "arw", "aanbestedingsstukken inschrijving toelichting procedure"),
                    .init("Gelijke behandeling", "aw", "artikelen 1.4 1.5 1.8 1.9 1.10 1.13 1.16 1.22"),
                    .policy
                ],
                role: "Dossiercontroleur",
                assignment: """
                    Begin met een documentenregister van elk bestand en alle versies, ook onleesbare en overgeslagen stukken.
                    Geef per toepasselijk voorschrift van de Gids Proportionaliteit, Aanbestedingswet, Aanbestedingsbesluit, ARW en lokaal beleid
                    een rij met nummer, toepasselijkheid, document-ID, vindplaats, bevinding, motivering van afwijking, risico, hersteltekst en eigenaar.
                    Gebruik de statussen aangetoond, strijdig, ontbrekend, niet beoordeelbaar of gemotiveerd buiten toepassing.
                    Vergelijk leidraad, programma van eisen, bestek, tekeningen, prijzenblad, planning, overeenkomst, bijlagen en eerdere nota’s.
                    Controleer samenvoegen, percelen, procedure, indienlasten, termijnen, eisen, referenties, selectie, gunning, weging,
                    prijsformule, contractrisico’s en aansprakelijkheid. Maak een aparte lijst tegenstrijdigheden en publicatieblokkades.
                    """,
                check: "Tel de stukken na en verantwoord ieder ontbrekend document. Scheid een onvolledig dossier van ontbrekend bewijs in de zoekresultaten. Zonder de volledige Gids en complete stukken blijft de eindtoets open."
            )
        case .clarifications:
            .init(
                icon: "questionmark.bubble", description: "Vragen, antwoordteksten en wijzigingsregister", file: "Nota-van-Inlichtingen",
                question: "Maak een geanonimiseerde conceptnota uit de ontvangen vragen, eerdere nota’s en meest recente aanbestedingsstukken.",
                sources: [
                    .init("Inlichtingen", "aw", "nadere inlichtingen aanbestedingsstukken termijnen wijzigingen"),
                    .init("Nota volgens ARW", "arw", "nota van inlichtingen vragen termijnen"), .guide
                ],
                role: "Redacteur inlichtingen",
                assignment: """
                    Geef elke vraag en deelvraag een stabiel nummer. Behoud herleidbaarheid via document-ID en vraagnummer zonder namen,
                    contactgegevens of vertrouwelijke bedrijfsinformatie. Bundel doublures met kruisverwijzingen. Schrijf per vraag een
                    publiceerbaar conceptantwoord met vindplaats, betrokken eis, redenering en effect op andere inschrijvers.
                    Lever een wijzigingsregister met document, artikel, huidige strekking, vervangende tekst, nieuwe revisie en gevolgen voor
                    termijnen, prijsblad, weging en gelijke informatie. Houd interne notities apart. Leg wezenlijke aanpassingen voor aan
                    de jurist voor beoordeling van rectificatie, termijnverlenging of heraanbesteding. Laat onbeantwoorde vragen expliciet open.
                    """,
                check: "Vergelijk het aantal vragen en deelvragen met de antwoorden. Toets gelijke behandeling, vertrouwelijkheid, terugwerkende wijzigingen en conflicten met eerdere nota’s. Publicatie vergt menselijke vrijgave."
            )
        case .maintenancePlan:
            .init(
                icon: "calendar.badge.clock", description: "Jaarplanning, risico’s en verduurzaming", file: "Onderhoud-MJOP",
                question: "Werk het MJOP van dit gebouw bij. Vergelijk noodzakelijk onderhoud en gecombineerd verduurzamen over de gevraagde periode.",
                sources: [
                    .init("Bestaande bouw", "bbl", "bestaand bouwwerk zorgplicht onderhoud installaties"),
                    .init("Energiebesparing", "bbl", "verduurzaming energiegebruik energiebesparende maatregelen"),
                    .init("Duurzaam inkopen", "amsterdam", "circulair duurzaamheid klimaat bouwmaterialen")
                ],
                role: "Onderhoudsplanner",
                assignment: """
                    Maak een meerjarenonderhoudsplan (MJOP) per object, verdieping, bouwdeel en installatie. Leg inspectie, datum, gebrek,
                    conditiebron, gevolgschade, wettelijke termijn, urgentie, eigenaar of huurder, garantie en contractdekking vast.
                    Gebruik NEN 2767-scores alleen uit een toegestane meting. Plan herinspectie bij onzekerheid. Geef jaar, cyclus, maatregel,
                    hoeveelheid, kostengrondslag, prijspeil, indexatie, btw, financiering en jaarbedrag. Toon per jaar een som van bekende
                    posten en houd ongeprijsde posten apart. Gebruik bij ontbrekende looptijd tien jaar als expliciet te bevestigen scenario.
                    Vergelijk basis en duurzaam MJOP op meerkosten, energie, hinder en afhankelijkheden. Benoem werk dat samen kan,
                    wettelijke urgentie, uitstelrisico, dagelijkse storingen en de eerstvolgende acties voor beheer en gebruiker.
                    """,
                check: "Controleer demarcatie, garantie, cycli, indexering, dubbeltellingen, ontbrekende keuringen en ongedekte bedragen. Herleid jaartotalen tot posten. Conditie en veiligheidsrisico zijn afzonderlijke criteria."
            )
        case .permits:
            .init(
                icon: "building.columns", description: "Omgevingsplan, participatie en veiligheid", file: "Vergunningen",
                question: "Maak per activiteit een Amsterdamse vergunningen- en meldingenplanning voor het omschreven gebouw en het beoogde gebruik.",
                sources: [
                    .init("Omgevingswet", "ow", "omgevingsplanactiviteit rijksmonumentenactiviteit bouwactiviteit"),
                    .init("Technisch bouwen", "vergunning", "omgevingsvergunning technische bouwactiviteit"),
                    .init("BOPA Amsterdam", "participatie", "artikel 2 buitenplanse participatie derden"),
                    .init("Bouw- en sloopveiligheid", "bbl", "risicomatrix sloopmelding veiligheidscoördinator"), .asbestos
                ],
                role: "Vergunningencoördinator",
                assignment: """
                    Maak een activiteitenregister met gebouwdeel, adres, functie, bezetting, bevoegd gezag, toepassingscriterium,
                    uitzondering, vergunning of melding, onderzoeken, indienmoment, doorlooptijd, opvolgberichten en vrijgavebewijs.
                    Scheid technische bouwactiviteit, omgevingsplanactiviteit, functiewijziging, gevolgklasse en brandveilig gebruik.
                    Behandel Amsterdamse participatie vóór een BOPA-aanvraag en raadsadvies afzonderlijk. Onderzoek monument, beschermd
                    gezicht, welstand, archeologie, bodem, natuur, water, sloop, asbest, logistiek, openbare ruimte en tijdelijke maatregelen.
                    Scheid V&G voor werknemers van risico’s voor de directe omgeving. Verbind de benodigde acties aan start en ingebruikname.
                    Zet de locatiecheck in het Omgevingsloket en overleg met deskundigen open zolang het adresbewijs ontbreekt.
                    """,
                check: "Controleer bewijzen per activiteit, uitzonderingen, lokale regels, gebruik tijdens de bouw en termijnen. Vermeld geen vergunningvrijstelling of afgegeven vergunning zonder verifieerbare grond."
            )
        case .contractChanges:
            .init(
                icon: "plus.forwardslash.minus", description: "Prijs, contract, opdrachtwijziging en akkoord", file: "Wijzigingsregister",
                question: "Beoordeel elk verzoek om meer- of minderwerk tegen het contract, de oorspronkelijke uitvraag en eerdere wijzigingen.",
                sources: [
                    .init("Wijzigingsgronden", "aw", "artikelen 2.163a 2.163b 2.163c 2.163d 2.163e 2.163f 2.163g"),
                    .mandate, .guide
                ],
                role: "Contractmanager",
                assignment: """
                    Registreer per wijzigings-ID aanleiding, meldingsdatum, oorspronkelijke prestatie, laatste overeengekomen versie,
                    tekening, instructie, waarschuwing en risicoverdeling. Splits contractuele aanspraak, prijstoets, aanbestedingsrecht
                    en mandaat. Herbereken toegevoegde en vervallen hoeveelheden, tarieven, opslagen, index, btw, netto-effect, cumulatie,
                    nieuwe contractsom en tijdseffect. Toets herzieningsclausule, wijzigingsgrond, aard, omvang en eventuele publicatie.
                    Lever een register en per verzoek een conceptbesluit met alternatieven, ontbrekend bewijs, budget en beslisser.
                    """,
                check: "Controleer vervallen posten, cumulatieve wijzigingen, dubbele opslagen, wettelijke reikwijdte, termijnen, budget en mandaat. Houd financiële dekking en opdrachtbevoegdheid gescheiden."
            )
        case .acceptance:
            .init(
                icon: "checkmark.seal", description: "Bewijs per eis, restpunten en overdracht", file: "Oplevering",
                question: "Maak een conceptproces-verbaal van oplevering met toetsing per eis, hertoetsplanning en overdracht aan beheer.",
                sources: [
                    .init("Veilig gebruik", "bbl", "gebruiksmelding brandveilig gebruik bouwwerk"),
                    .init("Installaties", "bbl", "controle onderhoud installaties brandmeldinstallatie"), .mandate
                ],
                role: "Opleveringscoördinator",
                assignment: """
                    Maak een conceptproces-verbaal en restpuntenlijst. Koppel eis en ruimte aan inspectie, testwaarde, criterium,
                    bewijsstuk, afwijking, ernst, herstelactie, eigenaar, datum en hertoets. Registreer geblokkeerde ingebruikname.
                    Controleer vergunningvoorwaarden, brandveiligheid, inregeling, toegankelijkheid, revisies, onderhoud, instructies,
                    V&G-dossier, garanties, sleutels en nazorg. Houd het opleverdossier voor de opdrachtgever, de stukken voor
                    het bevoegd gezag en de beheeroverdracht apart. Plan eindafrekening, garantieschouw en actualisatie van het MJOP.
                    Vermeld per onderdeel wat feitelijk is aangetoond en welk besluit van wie nog nodig is. Laat ondertekening open.
                    """,
                check: "Traceer elke aanvaardingseis naar meting of controle. Markeer ontbrekende testen, onveilige restpunten en ontbrekende beheerstukken. Behandel veilig gebruik, juridische aanvaarding en betaling apart."
            )
        case .empty, .summary, .research, .software, .builder, .production, .assistant, .learning:
            nil
        }
    }
}
