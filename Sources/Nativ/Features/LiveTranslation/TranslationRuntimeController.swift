import Darwin
import Foundation
import NativServerKit
import NativTranslationKit
import Security

/// Owns only the child it launched. A backend/socket reset does not unload this model process.
actor TranslationRuntimeController {
  enum RuntimeError: LocalizedError, Sendable {
    case missingHelper, missingArtifact, launchFailed, readinessTimeout, exited, randomness
    var errorDescription: String? {
      switch self {
      case .missingHelper:
        String(localized: "The bundled LFM3 speech helper is missing or not executable. Rebuild the runtime.")
      case .missingArtifact:
        String(localized: "The selected model is missing. Download it first.")
      case .launchFailed: String(localized: "The local speech helper could not start.")
      case .readinessTimeout: String(localized: "The local speech helper did not become ready in time.")
      case .exited: String(localized: "The local speech helper stopped unexpectedly. Restart the translation session.")
      case .randomness: String(localized: "A private credential for the local speech helper could not be created.")
      }
    }
  }
  private struct Configuration: Equatable, Sendable {
    let executable: URL, model: URL
  }
  private var process: Process?
    private var computeLease: GenerationComputeLease?
  private var outputPipe: Pipe?
  private var listenerBuffer = ""
  private var listener: Int?
  private var configuration: Configuration?
  private var endpoint: LFMRuntimeEndpoint?
  private var launchID = UUID()
  private var startRequestID = UUID()
  private var preparation: Task<LFMRuntimeEndpoint, Error>?
  private var shutdown: Task<Void, Never>?
  private let readinessTimeout: Double

  private let leaseURL: URL

  /// `leaseURL`: tests pass their own file, so they do not wait for the installed app's server, which holds the real one
  /// while it generates.
  init(readinessTimeout: Double = 180, leaseURL: URL = GenerationComputeLease.defaultURL) {
    self.readinessTimeout = max(0.1, min(readinessTimeout, 180))
    self.leaseURL = leaseURL
  }

  deinit {
    preparation?.cancel()
    outputPipe?.fileHandleForReading.readabilityHandler = nil
    if process?.isRunning == true { process?.terminate() }
  }

  var isRunning: Bool { process?.isRunning == true }

  /// The Python of the bundled MLX runtime; the speech helper is one of its modules.
  static func bundledExecutable() throws -> URL {
    guard let url = try? Nativ.distributionURL().appendingPathComponent("python/bin/python3"),
      FileManager.default.isExecutableFile(atPath: url.path)
    else { throw RuntimeError.missingHelper }
    return url
  }

  /// `model` is the folder of an MLX model with its speech codec.
  func start(executable: URL, model: URL) async throws -> LFMRuntimeEndpoint {
    let desired = Configuration(
      executable: executable.standardizedFileURL, model: model.standardizedFileURL)
    if configuration == desired {
      if let endpoint, process?.isRunning == true { return endpoint }
      if let preparation { return try await preparation.value }
    }
    let requestID = UUID()
    startRequestID = requestID
    await stopOwnedProcess()
    try Task.checkCancellation()
    guard startRequestID == requestID else { throw CancellationError() }
    let id = UUID()
    launchID = id
    configuration = desired
    let task = Task { try await self.launch(desired, id: id) }
    preparation = task
    do {
      let result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
        Task { await self.cancelLaunch(id) }
      }
      guard launchID == id else { throw CancellationError() }
      preparation = nil
      endpoint = result
      return result
    } catch {
      if launchID == id { await stop() }
      throw error
    }
  }

  func stop() async {
    startRequestID = UUID()
    await stopOwnedProcess()
  }

  private func stopOwnedProcess() async {
    launchID = UUID()  // callers waiting for an older launch cannot publish its endpoint
    preparation?.cancel()
    preparation = nil
    endpoint = nil
    configuration = nil
    listener = nil
    listenerBuffer = ""
    if let shutdown {
      await shutdown.value
      return
    }
    guard let owned = process else { computeLease?.close(); computeLease = nil; return }
    let ownedLease = computeLease; computeLease = nil
    process = nil
    let pipe = outputPipe
    outputPipe = nil
    pipe?.fileHandleForReading.readabilityHandler = nil
    owned.terminationHandler = nil
    // Foundation's Process identity, not a name or arbitrary port, determines cleanup.
    let cleanup = Task { @concurrent in
      if owned.isRunning { owned.terminate() }
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      while owned.isRunning && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(25))
      }
      if owned.isRunning { _ = Darwin.kill(owned.processIdentifier, SIGKILL) }
      while owned.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
      try? pipe?.fileHandleForReading.close()
      try? pipe?.fileHandleForWriting.close()
    }
    shutdown = cleanup
    await cleanup.value
    shutdown = nil
    ownedLease?.close()
  }

  private func cancelLaunch(_ id: UUID) async { if launchID == id { await stop() } }

  private func launch(_ desired: Configuration, id: UUID) async throws -> LFMRuntimeEndpoint {
    guard FileManager.default.isExecutableFile(atPath: desired.executable.path) else {
      throw RuntimeError.missingHelper
    }
    let values = try? desired.model.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values?.isDirectory == true, values?.isSymbolicLink != true,
      FileManager.default.isReadableFile(atPath: desired.model.appendingPathComponent("config.json").path)
    else { throw RuntimeError.missingArtifact }
    let args = Self.arguments(model: desired.model)
    var random = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
      throw RuntimeError.randomness
    }
    let key = Data(random).base64EncodedString()
    try Task.checkCancellation()
    guard launchID == id else { throw CancellationError() }
    let child = Process()
    let pipe = Pipe()
    child.executableURL = desired.executable
    child.arguments = args
    child.environment = Self.sanitizedEnvironment(
      ProcessInfo.processInfo.environment, bearerToken: key)
    let acquired = try GenerationComputeLease.acquire(at: leaseURL)
    computeLease = acquired
    child.standardOutput = FileHandle.nullDevice
    child.standardError = pipe
    pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      if !data.isEmpty {
        Task { await self?.consumeOutput(data, id: id) }
      } else {
        handle.readabilityHandler = nil
      }
    }
    child.terminationHandler = { [weak self] _ in Task { await self?.didExit(id: id) } }
    process = child
    outputPipe = pipe
    do { try acquired.runOwnedProcess(child) } catch { throw RuntimeError.launchFailed }
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(readinessTimeout))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    while clock.now < deadline {
      try Task.checkCancellation()
      guard launchID == id else { throw CancellationError() }
      guard child.isRunning else { throw RuntimeError.exited }
      if let listener {
        let endpoint = try LFMRuntimeEndpoint(
          baseURL: URL(string: "http://127.0.0.1:\(listener)")!, bearerToken: key)
        var request = try endpoint.request(path: "/health")
        request.timeoutInterval = 2
        do {
          let (_, response) = try await session.data(for: request)
          guard launchID == id, child.isRunning else { throw CancellationError() }
          if let response = response as? HTTPURLResponse, response.statusCode == 200 {
            return endpoint
          }
        } catch is CancellationError { throw CancellationError() } catch
        { /* readiness is retried only within the bounded launch deadline */  }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw RuntimeError.readinessTimeout
  }

  private func consumeOutput(_ data: Data, id: UUID) {
    guard launchID == id, listener == nil else { return }
    // Diagnostic output is not logged or persisted; keep only a bounded readiness suffix.
    listenerBuffer += String(decoding: data.suffix(8192), as: UTF8.self)
    listenerBuffer = String(listenerBuffer.suffix(8192))
    if let port = Self.listenerPort(in: listenerBuffer) {
      listener = port
      listenerBuffer = ""
      // After discovery, drain without queueing diagnostic content onto the actor.
      outputPipe?.fileHandleForReading.readabilityHandler = { handle in
        if handle.availableData.isEmpty { handle.readabilityHandler = nil }
      }
    }
  }
  private func didExit(id: UUID) {
    guard launchID == id else { return }
    endpoint = nil
  }

  static func sanitizedEnvironment(_ inherited: [String: String], bearerToken: String) -> [String:
    String]
  {
    let allowed: Set<String> = ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL"]
    var clean = inherited.filter { allowed.contains($0.key) }
    clean["NATIV_SPEECH_KEY"] = bearerToken
    return clean
  }
  static func arguments(model: URL) -> [String] {
    // Isolated and without bytecode files: Python imports nothing from outside the signed runtime and
    // writes nothing into it. The helper itself picks a free loopback port, greedy text and a fixed seed.
    ["-I", "-B", "-m", "nativ_speech_helper", "--model", model.path]
  }
  static func listenerPort(in text: String) -> Int? {
    guard let range = text.range(of: "listening on http://127.0.0.1:", options: .backwards) else {
      return nil
    }
    let suffix = text[range.upperBound...]
    let digits = suffix.prefix(while: { $0.isASCII && $0.isNumber })
    // A pipe callback may end halfway through the decimal port. Wait for its delimiter.
    guard let delimiter = suffix.dropFirst(digits.count).first,
      delimiter.isWhitespace || delimiter == "/",
      let port = Int(digits), (1...65535).contains(port)
    else { return nil }
    return port
  }
}
