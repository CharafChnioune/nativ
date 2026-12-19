import Darwin
import Foundation
import NativServerKit

/// One CrewAI kickoff has exactly one model exchange. Scheduling, access checks,
/// tools, memory and model selection all stay with the native runner.
@MainActor
enum StudioCrew {
    enum Failure: LocalizedError, Sendable {
        case runtime, input, limit, protocolError, timeout, execution

        var errorDescription: String? {
            switch self {
            case .runtime: "CrewAI ontbreekt of kan niet starten. Werk Amsi Nativ bij en probeer opnieuw."
            case .input: "Vul de rol, het doel en de opdracht in. Controleer ook het modelantwoord."
            case .limit: "Deze stap is te groot voor CrewAI. Verdeel de invoer over meerdere stappen."
            case .protocolError: "CrewAI gaf een ongeldig antwoord. Controleer de invoer en probeer de stap opnieuw."
            case .timeout: "CrewAI reageerde een minuut lang niet. Probeer deze stap opnieuw."
            case .execution: "CrewAI kon deze stap niet afronden. Controleer de rol en het doel."
            }
        }
    }

    static func perform(
        role: String, goal: String, input: String,
        complete: @escaping @MainActor (String) async throws -> String
    ) async throws -> String {
        try Task.checkCancellation()
        guard let python = try? Nativ.distributionURL().appendingPathComponent("python/bin/python3"),
              FileManager.default.isExecutableFile(atPath: python.path) else { throw Failure.runtime }
        let worker = StudioCrewWorker()
        try worker.start(python)
        let result: String
        do {
            result = try await withTaskCancellationHandler {
                let prompt = try await worker.exchange(["role": role, "goal": goal, "input": input], expecting: "model")
                try Task.checkCancellation()
                let answer = try await complete(prompt)
                try Task.checkCancellation()
                return try await worker.exchange(["answer": answer], expecting: "result")
            } onCancel: {
                worker.stop()
            }
        } catch {
            worker.stop()
            await worker.close()
            try Task.checkCancellation()
            throw error
        }
        await worker.close()
        try Task.checkCancellation()
        return result
    }
}

private struct StudioCrewWorker: Sendable {
    private typealias Failure = StudioCrew.Failure
    private struct Frame: Decodable {
        let kind: String
        let text: String
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amsi-crew-" + UUID().uuidString)
    private let frameLimit = 16 * 1024 * 1024

    func start(_ python: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            process.executableURL = python
            process.arguments = ["-I", "-B", "-m", "nativ_studio"]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "TMPDIR": directory.path]
            process.currentDirectoryURL = directory
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            // A cancellation can close stdin in the middle of a large write.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw Failure.runtime
            }
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw Failure.runtime
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    func close() async {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                try? input.fileHandleForWriting.close()
                process.waitUntilExit()
                try? output.fileHandleForReading.close()
                try? FileManager.default.removeItem(at: directory)
                done.resume()
            }
        }
    }

    // Only the two pipe exchanges have a startup/response deadline. The native
    // MLX call in between has its own budget and may legitimately take longer.
    func exchange(_ payload: [String: String], expecting kind: String) async throws -> String {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { done in
                    DispatchQueue.global(qos: .userInitiated).async {
                        done.resume(with: Result { try transact(payload, expecting: kind) })
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(60))
                stop()
                throw Failure.timeout
            }
            defer { group.cancelAll() }
            guard let text = try await group.next() else { throw Failure.execution }
            return text
        }
    }

    private func transact(_ payload: [String: String], expecting kind: String) throws -> String {
        guard payload.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw Failure.input }
        var data = try JSONEncoder().encode(payload)
        data.append(0x0A)
        guard data.count <= frameLimit else { throw Failure.limit }
        try input.fileHandleForWriting.write(contentsOf: data)

        var response = Data()
        while response.last != 0x0A {
            // read(upToCount:) can block until the whole request is filled on
            // Darwin pipes, while the worker is waiting for our next message.
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw Failure.runtime }
            guard response.count + chunk.count <= frameLimit else { throw Failure.limit }
            response.append(chunk)
        }
        guard let frame = try? JSONDecoder().decode(Frame.self, from: response)
        else { throw Failure.protocolError }
        if frame.kind == "error" {
            switch frame.text {
            case "runtime": throw Failure.runtime
            case "format": throw Failure.protocolError
            default: throw Failure.execution
            }
        }
        guard frame.kind == kind, !frame.text.isEmpty else { throw Failure.protocolError }
        return frame.text
    }
}
