import Foundation
import NativServerKit
import XCTest

final class StudioTemplateTests: XCTestCase {
    private let host = "Werk-Mac"

    func testNativePickerGroupsAreDisjointAndAllProjectsRemainEditable() throws {
        XCTAssertEqual(StudioTemplate.general, [.empty, .summary, .research, .software, .builder, .production, .assistant, .learning])
        XCTAssertEqual(StudioTemplate.property, [.purchaseRoute, .renovationSpecification, .tenderAudit, .clarifications,
                                                 .maintenancePlan, .permits, .contractChanges, .acceptance])
        XCTAssertEqual(StudioTemplate.general + StudioTemplate.property, StudioTemplate.allCases)
        for template in StudioTemplate.property {
            var team = template.makeForStudio(host: host, configuredForWeb: false)
            XCTAssertFalse(template.icon.isEmpty)
            XCTAssertFalse(template.description.isEmpty)
            XCTAssertFalse(team.input.isEmpty)
            XCTAssertEqual(team.graph.mode, .fixed)
            XCTAssertFalse(team.schedule.enabled)
            let steps = try team.graph.ordered()
            XCTAssertEqual(steps.first?.tool, PublicSourceTool.name)
            XCTAssertEqual(steps.filter { $0.tool == StudioDossier.name }.count, 1)
            XCTAssertTrue(steps.allSatisfy { !$0.readsMemory && $0.target == host })
            XCTAssertTrue(steps.filter { $0.kind == .tool }.allSatisfy { $0.fixture.contains("simulatie") ||
                $0.fixture.contains("Simulatie") })
            XCTAssertEqual(Set(steps.filter { $0.kind == .tool }.map(\.tool)), [PublicSourceTool.name, StudioDossier.name, "write_file"])
            XCTAssertEqual(Set(steps.map(\.title)).count, steps.count)
            try team.publish("Toetsversie")
            let copy = try StudioTeam.importing(team.archive)
            XCTAssertEqual(copy.graph, team.graph)
            XCTAssertEqual(copy.policy.team, .ask)
            XCTAssertTrue(copy.policy.tools.isEmpty)
        }
    }

    func testOnlyPublicLookupsAreAutomaticAndNeverUseTheProjectText() throws {
        for template in StudioTemplate.property {
            let team = template.make(host: host)
            let policy = team.policy
            XCTAssertEqual(Set(policy.tools.keys), [PublicSourceTool.name])
            for step in team.graph.nodes where step.kind == .tool {
                let args: String
                switch step.tool {
                case PublicSourceTool.name:
                    let cmd = try XCTUnwrap(PublicSourceTool.command(step.prompt))
                    let query = try PublicSourceTool.Request(command: cmd, fallback: "PRIVÉDOSSIER")
                    args = try query.arguments()
                    XCTAssertFalse(args.contains("PRIVÉDOSSIER"))
                    XCTAssertFalse(query.query.isEmpty)
                    XCTAssertNotNil(query.source)
                    XCTAssertEqual(try PublicSourceTool.Request(arguments: args).source, query.source)
                case StudioDossier.name:
                    args = try StudioDossier.arguments(step.prompt)
                    XCTAssertEqual(try StudioDossier.offset(args), 0)
                default:
                    args = #"{"path":"Uitvoer.md","content":"Concept"}"#
                }
                let access = policy.access(node: step, agents: [], host: host, arguments: args)
                XCTAssertEqual(access, step.tool == PublicSourceTool.name ? .automatic : .ask)
                XCTAssertEqual(policy.access(node: step, agents: [], host: "Andere Mac", arguments: args), .deny)
                var blocked = policy
                blocked.team = .deny
                XCTAssertEqual(blocked.access(node: step, agents: [], host: host, arguments: args), .deny)
            }
        }
    }

    func testEverySourceIsReviewedAgainstTheDossierWithoutOneUnboundedPrompt() throws {
        for template in StudioTemplate.property {
            let graph = template.make(host: host).graph
            let nodes = try graph.ordered()
            let evidence = Set(nodes.filter { $0.tool == PublicSourceTool.name }.map(\.id))
            let dossier = try XCTUnwrap(nodes.first { $0.tool == StudioDossier.name })
            let reviews = nodes.filter { $0.title.hasPrefix("Broncontrole ") }
            let editor = try XCTUnwrap(nodes.first { $0.title == "Concept afronden" })
            func inputs(_ node: StudioNode) -> Set<UUID> {
                Set(graph.edges.filter { $0.to == node.id }.map(\.from))
            }
            XCTAssertTrue(evidence.isSubset(of: graph.predecessors(of: dossier.id)))
            XCTAssertEqual(Set(reviews.flatMap { inputs($0).intersection(evidence) }), evidence)
            XCTAssertTrue(reviews.allSatisfy { inputs($0).contains(dossier.id) && inputs(editor).contains($0.id) })
            XCTAssertTrue(nodes.filter { $0.kind == .agent }.allSatisfy { inputs($0).intersection(evidence).count <= 3 })
            XCTAssertTrue(inputs(editor).contains(dossier.id))
            for requirement in ["beleid", "norm", "contract", "advies", "dossierdekking", "open punten", "menselijke goedkeuring"] {
                XCTAssertTrue(editor.prompt.contains(requirement), "\(template.rawValue) · \(requirement)")
            }
        }
    }

    func testDraftWritesRetainTheirOwnCompleteTextAndTheSourceTrail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var context = ChatToolExecutionContext(imageGenerationModelID: nil, baseURL: URL(string: "http://127.0.0.1:8181")!,
                                               apiKey: nil, imageReferences: [], modelSearchPath: "", additionalModelSearchPaths: [])
        context.fileWriteRootPath = directory.path
        var fileCount = 0
        for template in StudioTemplate.property {
            let team = template.make(host: host)
            let version = StudioVersion(graph: team.graph, reason: "Test")
            var run = StudioRun(team: team.id, version: version, input: team.input, host: host, simulated: false)
            let source = "[Proefbron](https://example.invalid/regel) · versie test"
            for node in run.graph.nodes where node.tool == PublicSourceTool.name {
                run.steps[node.id] = StudioStep(phase: .done, output: source)
            }
            let writes = run.graph.nodes.filter { $0.tool == "write_file" }
            let dossier = try XCTUnwrap(run.graph.nodes.first { $0.tool == StudioDossier.name })
            run.steps[dossier.id] = StudioStep(phase: .done, output: """
                Dossier · project Proef · totaal 2 · volledig gelezen 1 · deels gelezen 0 · onleesbaar 1 · overgeslagen 0 · meer resultaten nee
                Kennishiaten · Eén bestand is onleesbaar.
                """)
            XCTAssertEqual(writes.count, template == .renovationSpecification ? 2 : 1)
            var files = Set<String>()
            for step in writes {
                let edges = run.graph.edges.filter { $0.to == step.id }
                XCTAssertEqual(edges.count, 1)
                let author = try XCTUnwrap(edges.first?.from)
                XCTAssertEqual(run.graph.node(author)?.kind, .agent)
                XCTAssertThrowsError(try StudioDraft.arguments(step, run: run))
                let original = "# Concept\n\n| Onderdeel | Hoeveelheid |\n| --- | --- |\n| \(author) | 31,60 m² |\n"
                run.steps[author] = StudioStep(phase: .done, output: original)
                let json = try XCTUnwrap(StudioDraft.arguments(step, run: run))
                let write = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
                let path = try XCTUnwrap(write["path"])
                let content = try XCTUnwrap(write["content"])
                XCTAssertTrue(content.contains(original))
                XCTAssertTrue(content.contains(source))
                XCTAssertTrue(content.contains("Hercontrole nodig"))
                XCTAssertTrue(content.contains("onleesbaar 1"))
                let call = MLXChatToolCall(id: step.id.uuidString, function: .init(name: "write_file", arguments: json))
                let receipt = try await ChatFileWriteToolExecutor().execute(call: call, context: context)
                let result = try JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any]
                XCTAssertEqual(result?["verified"] as? Bool, true)
                XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8), content)
                XCTAssertTrue(path.hasSuffix(".md"))
                XCTAssertFalse(path.contains("/"))
                XCTAssertTrue(files.insert(path).inserted)
                fileCount += 1
            }
            if template == .renovationSpecification {
                XCTAssertTrue(files.contains { $0.hasPrefix("Meetstaat-") })
                XCTAssertTrue(files.contains { $0.hasPrefix("Bestek-verbouwing-") })
            }
        }
        XCTAssertEqual(fileCount, 9)
    }

    func testCriticalAmsterdamChecksHaveTheirOwnLegalQueries() throws {
        func queries(_ template: StudioTemplate) throws -> [PublicSourceTool.Request] {
            try template.make(host: host).graph.nodes.filter { $0.tool == PublicSourceTool.name }.map {
                try PublicSourceTool.Request(command: XCTUnwrap(PublicSourceTool.command($0.prompt)))
            }
        }
        let route = try queries(.purchaseRoute)
        XCTAssertTrue(route.contains { $0.source == "amsterdam" && $0.query == "pagina 33" })
        XCTAssertTrue(route.contains { $0.source == "aw" && $0.query.contains("2.13") && $0.query.contains("2.18") })
        let audit = try queries(.tenderAudit)
        XCTAssertEqual(audit.filter { $0.source == "gids" }.count, 2)
        XCTAssertTrue(audit.contains { $0.source == "aw" && $0.query.contains("1.22") && $0.limit >= 8 })
        XCTAssertTrue(try queries(.contractChanges).contains { $0.query.contains("2.163g") && $0.limit >= 7 })
        XCTAssertTrue(try queries(.permits).contains { $0.source == "participatie" && $0.query.contains("artikel 2") })
    }
}
