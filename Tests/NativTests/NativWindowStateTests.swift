import XCTest

@MainActor
final class NativWindowStateTests: XCTestCase {
    func testWindowUsesItsIdentifierForDependencies() {
        let id = UUID()
        let state = NativWindowState(
            sharedDependencies: ControlPanelSharedDependencies(),
            id: id
        )

        XCTAssertEqual(state.id, id)
        XCTAssertEqual(state.dependencies.windowID, id)
    }

    func testWindowsOwnIndependentStateAndShareApplicationDependencies() {
        let shared = ControlPanelSharedDependencies()
        let first = NativWindowState(sharedDependencies: shared)
        let second = NativWindowState(sharedDependencies: shared)

        XCTAssertFalse(first.navigation === second.navigation)
        XCTAssertFalse(first.dependencies.chat === second.dependencies.chat)
        XCTAssertTrue(first.dependencies.mcpHost === second.dependencies.mcpHost)
        XCTAssertTrue(first.dependencies.systemMonitor === second.dependencies.systemMonitor)
        XCTAssertTrue(first.dependencies.inferenceActivity === second.dependencies.inferenceActivity)
    }

    func testModelsPageStateSurvivesNavigationAndIsIndependentPerWindow() {
        let shared = ControlPanelSharedDependencies()
        let first = NativWindowState(sharedDependencies: shared)
        let second = NativWindowState(sharedDependencies: shared)
        let page = first.dependencies.modelsPage
        page.section = .discover
        page.searchQuery = "music"
        page.hubAccessFilter = .gated
        page.discoverScrollID = "publisher/track"
        page.readmeSelection = ModelReadmeSelection(repoID: "publisher/track", provider: nil, localSnapshotURL: nil)
        first.perform(.openTab(.chat))
        first.perform(.openTab(.models))

        XCTAssertTrue(first.dependencies.modelsPage.hubLibrary === page.hubLibrary)
        XCTAssertEqual(first.dependencies.modelsPage.searchQuery, "music")
        XCTAssertEqual(first.dependencies.modelsPage.readmeSelection?.repoID, page.discoverScrollID)
        XCTAssertEqual(first.dependencies.modelsPage.hubAccessFilter, .gated)
        XCTAssertEqual(second.dependencies.modelsPage.section, .installed)
        XCTAssertNil(second.dependencies.modelsPage.discoverScrollID)
        XCTAssertFalse(second.dependencies.modelsPage.hubLibrary === page.hubLibrary)
    }

    func testPermissionReviewOnlyOffersUnrequestedPermissionsOnce() throws {
        let name = "permission-review-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let statuses: [NativPermission: NativPermissionStatus] = [
            .microphone: .granted, .screenRecording: .needsAttention, .accessibility: .notRequested
        ]
        XCTAssertEqual(WelcomePreferences.unreviewedPermissions(statuses: statuses, defaults: defaults), [.accessibility])
        WelcomePreferences.markPermissionsReviewed(defaults: defaults)
        XCTAssertTrue(WelcomePreferences.unreviewedPermissions(statuses: statuses, defaults: defaults).isEmpty)
    }

    func testGatedAccessDistinguishesApprovalFromAuthenticationAndServiceErrors() throws {
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/api/models/owner/name/auth-check"))
        func status(_ code: Int, message: String = "") throws -> GatedModelAccessStatus {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                                       headerFields: ["X-Error-Message": message]))
            return GatedModelAccessStatus(response: response)
        }
        XCTAssertEqual(try status(200), .approved)
        XCTAssertEqual(try status(401), .tokenRequired)
        XCTAssertEqual(try status(403, message: "Awaiting review"), .restricted("Awaiting review"))
        XCTAssertEqual(try status(503), .unavailable)
    }

    func testWindowRoutesIntentsToItsNavigation() {
        let state = NativWindowState(
            sharedDependencies: ControlPanelSharedDependencies()
        )

        state.perform(.openTab(.settings))

        XCTAssertEqual(state.navigation.requestedTab, .settings)
    }
}
