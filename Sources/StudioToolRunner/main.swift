import Darwin
import Foundation
import JavaScriptCore
import Security

/// The signed service is the only process allowed to evaluate tool code. It
/// accepts a pure function body and JSON, never file paths to open or handles.
private final class StudioToolRunner: NSObject, NSXPCListenerDelegate, StudioToolProtocol {
    private let gate = NSLock()

    private static func sandboxed() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
        else { return false }
        let prohibited = [
            "network.client", "network.server", "files.user-selected.read-only", "files.user-selected.read-write",
            "files.downloads.read-write", "automation.apple-events", "application-groups"
        ]
        return prohibited.allSatisfy {
            SecTaskCopyValueForEntitlement(task, ("com.apple.security." + $0) as CFString, nil) == nil
        } && SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) == nil
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard Self.sandboxed() else { return false }
        connection.exportedInterface = NSXPCInterface(with: StudioToolProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func evaluate(_ request: Data, reply: @escaping (Data?) -> Void) {
        guard request.count <= 1024 * 1024, gate.try() else { return reply(nil) }
        defer { gate.unlock() }
        // One invocation at a time. Stop this service, never the app, if
        // JavaScript doesn't return or its memory footprint grows too far.
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        let deadline = DispatchTime.now() + .seconds(2)
        watchdog.schedule(deadline: .now(), repeating: .milliseconds(10))
        watchdog.setEventHandler {
            if DispatchTime.now() >= deadline || Self.overBudget() { _exit(70) }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        let result = autoreleasepool { Self.transform(request) }
        reply(result)
    }

    private static func overBudget() -> Bool {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result != KERN_SUCCESS || info.resident_size > 128 * 1024 * 1024
    }

    private static func transform(_ data: Data) -> Data? {
        guard let request = try? JSONDecoder().decode(StudioToolRequest.self, from: data),
              request.source.utf8.count <= StudioToolRequest.sourceLimit,
              request.input.utf8.count <= StudioToolRequest.inputLimit,
              let context = JSContext() else { return nil }

        // Fresh JS virtual machine per invocation. Pass a string by value,
        // never interpolate project data into executable source.
        let source = """
        (function(json) {
          'use strict';
          const stringify = JSON.stringify;
          const input = JSON.parse(json);
          return stringify((function(input) {
            \(request.source)
          })(input));
        })
        """
        guard let fn = context.evaluateScript(source), context.exception == nil,
              let value = fn.call(withArguments: [request.input]), context.exception == nil, value.isString,
              let output = value.toString(), output.utf8.count <= StudioToolRequest.outputLimit else { return nil }
        return Data(output.utf8)
    }
}

private let delegate = StudioToolRunner()
private let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
