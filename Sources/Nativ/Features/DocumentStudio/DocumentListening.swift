@preconcurrency import AVFoundation
import Foundation
import NativServerKit
import NativTranslationKit

/// Cuts one stream of speech into turns, with the voice detector of Live Translate, and hands on the audio of
/// each turn as 16 kHz mono 16-bit PCM.
actor DocumentSpeechTurns {
    static let format = TranslationPCMFormat(sampleRate: 16_000, channels: 1, encoding: .signedInt16LittleEndian)
    /// Half a second of audio. Less is a cough or a click: no words to write out.
    static let shortest = 16_000
    /// 45 seconds of audio. The segmenter cuts a speaker who does not pause every 12 seconds, in the middle of a
    /// word; those pieces stay together up to this length, so the speech model gets whole sentences.
    static let longest = 45 * 32_000

    private let segmenter: TranslationSpeechSegmenter
    private let finished: @Sendable (Data) -> Void
    private var audio = Data()

    init(detector: any TranslationVoiceActivityDetecting, finished: @escaping @Sendable (Data) -> Void) {
        // The longest pause the segmenter takes: a speaker who stops to think stays in one turn.
        segmenter = TranslationSpeechSegmenter(detector: detector, endpointSilence: 0.6)
        self.finished = finished
    }

    func consume(_ frame: OwnedPCMFrame) async throws {
        for event in try await segmenter.consume(frame) {
            switch event {
            case .audio(let piece): audio.append(piece.bytes)
            case .commit(_, let continuation): if !continuation || audio.count >= Self.longest { flush() }
            }
        }
    }

    /// Hands on what was said so far: at the end of a turn, and when listening stops in the middle of one.
    func flush() {
        if audio.count >= Self.shortest { finished(audio) }
        audio = Data()
    }
}

/// One side of a recorded meeting, from the recorder's samples to turns.
private final class DocumentMeetingSide: @unchecked Sendable {
    let turns: DocumentSpeechTurns
    private let bridge: TranslationPCMBridge
    private let delivery: AudioInputCaptureDelivery
    private let receiver: AudioInputSampleReceiver
    private var consumer: Task<Void, Never>?

    init(sourceID: String, finished: @escaping @Sendable (Data) -> Void, onFailure: @escaping @Sendable (Error) -> Void) throws {
        let bridge = try TranslationPCMBridge(format: DocumentSpeechTurns.format, context: .init(sourceID: sourceID))
        let turns = DocumentSpeechTurns(detector: try WebRTCTranslationVoiceActivityDetector(), finished: finished)
        self.bridge = bridge
        self.turns = turns
        delivery = AudioInputCaptureDelivery(tap: { buffer, _ in bridge.submit(buffer) })
        receiver = AudioInputSampleReceiver(delivery: delivery, onFailure: onFailure)
        consumer = Task.detached {
            do {
                for await _ in bridge.signals {
                    while let frame = try bridge.take() {
                        try await turns.consume(frame)
                        bridge.didConsume(frame)
                    }
                }
            } catch {
                if !Task.isCancelled { onFailure(error) }
            }
        }
    }

    /// Called on the recorder's sample queue, one sample at a time.
    func consume(_ sample: CMSampleBuffer) { receiver.consume(sample) }

    func stop() async {
        delivery.stop()
        bridge.finish()
        await consumer?.value
        await turns.flush()
    }
}

/// Speech as text, turn by turn: the microphone when the user speaks to a document, or both sides of a meeting
/// that the app is recording. The speech model on this Mac's own server writes each turn out.
@MainActor
final class DocumentListening {
    enum Speaker: Sendable { case me, others }
    /// The audio of one turn, as a WAV file, to its text.
    typealias Transcribe = @Sendable (Data) async throws -> String
    typealias OnTurn = @MainActor @Sendable (Speaker, String) -> Void
    typealias OnFailure = @MainActor @Sendable (Error) -> Void

    private var microphone: TranslationAudioCapture?
    private var microphoneTurns: DocumentSpeechTurns?
    private var sides: [DocumentMeetingSide] = []
    private var tap: MeetingAudioTap?
    private var queue: AsyncStream<(Speaker, Data)>.Continuation?
    private var writing: Task<Void, Never>?

    /// Listens to the microphone until `stop`.
    func startMicrophone(transcribe: @escaping Transcribe, onTurn: @escaping OnTurn, onFailure: @escaping OnFailure) async throws {
        await stop()
        let detector = try WebRTCTranslationVoiceActivityDetector()
        let queue = begin(transcribe: transcribe, onTurn: onTurn, onFailure: onFailure)
        let turns = DocumentSpeechTurns(detector: detector) { queue.yield((.me, $0)) }
        let capture = TranslationAudioCapture(makeInput: { _ in
            AudioInputCaptureSession(owner: .init(name: String(localized: "Documents")))
        })
        microphone = capture
        microphoneTurns = turns
        do {
            try await capture.start(
                deviceUniqueID: try? AudioInputDeviceResolver.captureDeviceID(
                    preferredID: AudioInputDevicePreferences.shared.selectedDeviceID),
                format: DocumentSpeechTurns.format, sessionID: .init(), generation: .init(),
                onPCM: { frame in try await turns.consume(frame) }, onFailure: onFailure)
        } catch {
            await stop()
            throw error
        }
    }

    /// Listens to a meeting recording that is running: the microphone is "me", the system audio "the others".
    func startMeeting(
        tap: MeetingAudioTap, transcribe: @escaping Transcribe, onTurn: @escaping OnTurn, onFailure: @escaping OnFailure
    ) async throws {
        await stop()
        let queue = begin(transcribe: transcribe, onTurn: onTurn, onFailure: onFailure)
        let failed: @Sendable (Error) -> Void = { error in Task { @MainActor in onFailure(error) } }
        do {
            let me = try DocumentMeetingSide(sourceID: "microphone", finished: { queue.yield((.me, $0)) }, onFailure: failed)
            sides.append(me)
            let others = try DocumentMeetingSide(sourceID: "systemAudio", finished: { queue.yield((.others, $0)) }, onFailure: failed)
            sides.append(others)
            self.tap = tap
            tap.set { sample, isSystemAudio in (isSystemAudio ? others : me).consume(sample) }
        } catch {
            await stop()
            throw error
        }
    }

    /// Ends listening. Returns when the last turn has been written out.
    func stop() async {
        tap?.set(nil)
        tap = nil
        await microphone?.stopAndWait()
        microphone = nil
        await microphoneTurns?.flush()
        microphoneTurns = nil
        for side in sides { await side.stop() }
        sides = []
        queue?.finish()
        queue = nil
        await writing?.value
        writing = nil
    }

    /// Writes the turns out one after the other, in the order they were spoken.
    private func begin(
        transcribe: @escaping Transcribe, onTurn: @escaping OnTurn, onFailure: @escaping OnFailure
    ) -> AsyncStream<(Speaker, Data)>.Continuation {
        let (stream, continuation) = AsyncStream<(Speaker, Data)>.makeStream()
        queue = continuation
        writing = Task {
            for await (speaker, audio) in stream {
                do {
                    let text = try await transcribe(KnowledgeMedia.wav(from: audio))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { onTurn(speaker, text) }
                } catch NativAudioTranscriptionError.emptyTranscript {
                    // A turn without words, such as a laugh.
                } catch {
                    onFailure(error)
                }
            }
        }
        return continuation
    }
}
