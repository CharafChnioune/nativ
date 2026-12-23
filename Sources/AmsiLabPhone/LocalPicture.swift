import Foundation
import MLX
import NativSDK
import os
import UIKit

// Pictures made on the iPad itself, with the Bonsai model and the SDK of Nativ's maker (nativ-sdk-swift).
//
// The SDK's single call keeps three parts in memory together, peaking at 5.98 GB on a Mac. Releasing the text
// encoder before loading the transformer and VAE reduced that to 3.71 GB at 512 × 512. The iPad's own limit varies.

extension Local.Kind {
    /// The models this device offers. A picture needs an iPad's memory.
    @MainActor static var offered: [Local.Kind] {
        let capable = UIDevice.current.userInterfaceIdiom == .pad
            && ProcessInfo.processInfo.physicalMemory >= Self.picture.size.memory * 1_000_000
        return allCases.filter { $0 != .picture || capable }
    }
}

extension Local {
    /// Said before a picture starts, so iOS does not end the app in the middle of one.
    struct NoRoom: LocalizedError {
        var errorDescription: String? {
            String(localized: "This iPad has too little free memory for a picture now. Close other apps, or use the Mac.")
        }
    }

    // The SDK's default layer dimensions and the memory measurements above are for these exact weights.
    private nonisolated static let pictureRevision = "2c24c81b934a658ba5590cf39088ba929985b4a8"
    private nonisolated static let pictureFiles = [
        "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json", "tokenizer/chat_template.jinja",
        "text_encoder-mlx-4bit/model.safetensors", "transformer-packed-mflux/quantization_config.json",
        "transformer-packed-mflux/diffusion_pytorch_model.safetensors", "vae/diffusion_pytorch_model.safetensors",
    ]

    /// Once fetched, drawing uses only the local files, even when the network is up.
    nonisolated static func pictureFolder() -> URL? {
        let snapshot = folders(.picture)[0].appending(path: "snapshots/\(pictureRevision)")
        return pictureFiles.allSatisfy { FileManager.default.fileExists(atPath: snapshot.appending(path: $0).path) } ? snapshot : nil
    }

    /// Brings the picture model's files onto this device, with the SDK's downloader and the files its own loader asks
    /// for. Nothing is loaded: the parts are in memory for one picture at a time.
    nonisolated static func fetchPicture(_ progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await HuggingFaceDownloader().snapshot(id: Kind.picture.repo, revision: pictureRevision, matching: pictureFiles) {
            progress($0.fractionCompleted)
        }
        guard pictureFolder() != nil else { throw Problem.missing }
    }

    /// Load after other models have made room. Both the tokenizer and the drawing stay off the main thread.
    @concurrent nonisolated static func draw(_ prompt: String) async throws -> (png: Data, least: Int) {
        try Task.checkCancellation()
        guard let folder = pictureFolder() else { throw Problem.missing }
        Memory.clearCache()
        defer { Memory.clearCache() }
        guard os_proc_available_memory() >= Kind.picture.size.memory * 1_000_000 else { throw NoRoom() }
        let tokenizer = try await DefaultTokenizerLoader().load(from: folder.appending(path: "tokenizer"))
        try Task.checkCancellation()
        return try render(prompt, in: folder, tokenizer: tokenizer)
    }

    /// One picture and the smallest amount of free memory observed during the trial.
    private nonisolated static func render(_ prompt: String, in folder: URL, tokenizer: any NativSDK.Tokenizer) throws -> (png: Data, least: Int) {
        guard os_proc_available_memory() >= Kind.picture.size.memory * 1_000_000 else { throw NoRoom() }
        let least = OSAllocatedUnfairLock(initialState: Int(os_proc_available_memory()))
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { least.withLock { $0 = min($0, Int(os_proc_available_memory())) } }
        timer.resume()
        defer { timer.cancel() }

        let embeddings: MLXArray, ids: MLXArray
        do {
            // Step one: the text encoder (2.3 GB) reads the prompt. It goes when this block ends.
            let encoder = Flux2TextEncoder()
            try BonsaiWeightLoader.loadTextEncoderWeights(from: folder.appendingPathComponent("text_encoder-mlx-4bit"), into: encoder)
            try Task.checkCancellation()
            let tokens = try Flux2PromptTokenizer.tokenize(prompt: prompt, tokenizer: tokenizer)
            embeddings = try encoder.promptEmbeddings(inputIDs: tokens.inputIDs, attentionMask: tokens.attentionMask)
            ids = Flux2PromptIDs.prepareTextIDs(for: embeddings)
            eval(embeddings, ids)
        }
        Memory.clearCache()
        try Task.checkCancellation()

        // Step two: the transformer and the VAE (1.6 GB) make the picture, in the model's own four steps.
        let transformer = Flux2Transformer(), vae = Flux2VAE()
        try BonsaiWeightLoader.loadTransformerWeights(from: folder.appendingPathComponent("transformer-packed-mflux"), into: transformer)
        try Flux2WeightLoader.loadVAEWeights(from: folder.appendingPathComponent("vae"), into: vae)
        try Task.checkCancellation()
        // The pipeline wants a text encoder. This one is never used, so MLX never makes its weights.
        let result = try BonsaiImagePipeline(textEncoder: Flux2TextEncoder(), transformer: transformer, vae: vae)
            .generate(promptEmbeddings: embeddings, textIDs: ids, parameters: .init(seed: UInt64(UInt32.random(in: .min ... .max)), width: 512, height: 512))
        let png = try ModelImageData(tensor: result.image).pngData()
        return (png, least.withLock { $0 })
    }
}
