import AppKit
import XCTest

@MainActor
final class NativWindowRegistryTests: XCTestCase {
    func testLoginWithNoRestoredWindowCanOpenBeforeFirstViewAppears() {
        let registry = NativWindowRegistry()
        var opens = 0
        registry.registerWindowOpener { opens += 1 }

        registry.openInitialWindowIfNeeded()
        registry.perform(.activate)
        registry.registerWindowOpener { opens += 1 }

        XCTAssertEqual(opens, 1)
    }

    func testRestoredWindowIsNotDuplicatedOrFocusedAtLaunch() {
        let registry = NativWindowRegistry()
        let state = NativWindowState(sharedDependencies: ControlPanelSharedDependencies())
        let window = TestWindowHandle()
        registry.registerWindowOpener { XCTFail("Already restored a window") }
        registry.register(state: state, window: window)

        registry.openInitialWindowIfNeeded()

        XCTAssertEqual(window.activationCount, 0)
    }

    func testEarlyReopenAllowsSystemFallbackAndKeepsQueuedDestination() {
        let registry = NativWindowRegistry()
        registry.perform(.openTab(.models))
        XCTAssertFalse(registry.perform(.activate))
        var opens = 0
        registry.registerWindowOpener { opens += 1 }
        XCTAssertTrue(registry.perform(.activate))
        XCTAssertEqual(opens, 1)

        let state = NativWindowState(sharedDependencies: ControlPanelSharedDependencies())
        let window = TestWindowHandle()
        registry.register(state: state, window: window)
        XCTAssertEqual(state.navigation.requestedTab, .models)
        XCTAssertEqual(window.activationCount, 1)
        XCTAssertTrue(registry.perform(.activate))
        XCTAssertEqual(window.activationCount, 2)
        XCTAssertEqual(opens, 1)
    }

    func testReopenRetriesWhenPreviousOpenDidNotCreateAWindow() async {
        let registry = NativWindowRegistry()
        var opens = 0
        registry.registerWindowOpener { opens += 1 }
        registry.perform(.newChat)
        registry.perform(.activate)
        XCTAssertEqual(opens, 1)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        registry.perform(.activate)
        XCTAssertEqual(opens, 2)
    }

    func testRoutesIntentToRegisteredWindow() {
        let registry = NativWindowRegistry()
        let state = NativWindowState(
            sharedDependencies: ControlPanelSharedDependencies()
        )
        let window = TestWindowHandle()
        registry.register(state: state, window: window)

        registry.perform(.openTab(.dashboard))

        XCTAssertEqual(state.navigation.requestedTab, .dashboard)
    }

    func testPendingIntentRunsWhenWindowRegisters() {
        let registry = NativWindowRegistry()
        var openWindowCount = 0
        registry.registerWindowOpener {
            openWindowCount += 1
        }

        registry.perform(.newChat)

        XCTAssertEqual(openWindowCount, 1)
        let state = NativWindowState(
            sharedDependencies: ControlPanelSharedDependencies()
        )
        let window = TestWindowHandle()
        registry.register(state: state, window: window)
        XCTAssertTrue(state.navigation.consumeNewChatRequest())
        XCTAssertEqual(window.activationCount, 1)
    }

    func testModelURLBeforeFirstWindowRetainsDestinationDuringOnboarding() throws {
        let registry = NativWindowRegistry()
        let url = try XCTUnwrap(URL(string: "amsi-nativ://model/mlx-community/Example"))
        registry.perform(try XCTUnwrap(NativWindowIntent(modelURL: url)))
        registry.perform(.activate)
        let state = NativWindowState(sharedDependencies: ControlPanelSharedDependencies())
        let window = TestWindowHandle()
        registry.register(state: state, window: window)
        XCTAssertEqual(state.navigation.requestedTab, .models)
        XCTAssertEqual(state.navigation.modelDiscoveryRepositoryID, "mlx-community/Example")
    }

    func testUnregisteredWindowNoLongerReceivesIntents() {
        let registry = NativWindowRegistry()
        let state = NativWindowState(
            sharedDependencies: ControlPanelSharedDependencies()
        )
        let window = TestWindowHandle()
        registry.register(state: state, window: window)
        registry.unregister(stateID: state.id, window: window)
        var openWindowCount = 0
        registry.registerWindowOpener {
            openWindowCount += 1
        }

        registry.perform(.newChat)

        XCTAssertEqual(openWindowCount, 1)
        XCTAssertFalse(state.navigation.consumeNewChatRequest())
    }

    private final class TestWindowHandle: NativWindowHandle {
        var appKitWindow: NSWindow? {
            nil
        }

        private(set) var activationCount = 0

        func activate() {
            activationCount += 1
        }
    }
}
