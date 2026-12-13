import CoreMedia
import Foundation
import Synchronization

/// Loudness of the microphone and the system-audio track while a meeting is
/// recorded. The saved WAV mixes both tracks, so this is the only record of
/// which speech came from this Mac's microphone.
struct MeetingTrackLevels: Codable, Equatable, Sendable {
    static let silence: Int8 = -96
    static let defaultBinSeconds = 0.25

    /// Seconds per bin, on the recording's audio timeline (bin 0 starts at the first sample).
    var binSeconds = MeetingTrackLevels.defaultBinSeconds
    /// Loudest buffer per bin in whole dBFS, stored as the byte pattern of an `Int8`.
    var microphone = Data()
    var system = Data()

    struct Thresholds: Equatable, Sendable {
        /// System audio is digital: anything above its noise floor is someone or something playing.
        var systemActive: Int8 = -60
        var microphoneActive: Int8 = -50
    }

    struct Activity: Equatable, Sendable {
        var system = 0.0
        var microphoneOnly = 0.0
        var total = 0.0
    }

    var duration: Double { Double(max(microphone.count, system.count)) * binSeconds }

    func level(_ track: Data, bin: Int) -> Int8 {
        track.indices.contains(track.startIndex + bin) ? Int8(bitPattern: track[track.startIndex + bin]) : Self.silence
    }

    /// Seconds of each kind of activity inside a time range, by whole bins.
    func activity(from start: Double, to end: Double, thresholds: Thresholds = .init()) -> Activity {
        guard binSeconds > 0, start.isFinite, end.isFinite, end > start else { return Activity() }
        var result = Activity()
        let first = max(0, Int((start / binSeconds).rounded(.down)))
        let last = Int((end / binSeconds).rounded(.up))
        guard last > first else { return result }
        for bin in first..<last {
            let overlap = min(end, Double(bin + 1) * binSeconds) - max(start, Double(bin) * binSeconds)
            guard overlap > 0 else { continue }
            result.total += overlap
            if level(system, bin: bin) >= thresholds.systemActive {
                result.system += overlap
            } else if level(microphone, bin: bin) >= thresholds.microphoneActive {
                result.microphoneOnly += overlap
            }
        }
        return result
    }
}

enum MeetingSpeakerLocality: String, Codable, Equatable, Sendable {
    /// Spoke into this Mac's microphone while nothing was playing.
    case local
    /// Was heard through the system audio, i.e. came in over the call.
    case remote
    case unknown
}

extension MeetingTrackLevels {
    struct LocalityOptions: Equatable, Sendable {
        var thresholds = Thresholds()
        /// Turn boundaries are imprecise; ignore this much at both ends of a solo turn.
        var trim = 0.2
        var minimumSoloSeconds = 3.0
        var remoteSystemShare = 0.5
        var localSystemShare = 0.15
        var localMicrophoneShare = 0.6
    }

    /// The system track decides: speech in a solo turn while the system track is
    /// silent can only have reached the recording through the microphone. Remote
    /// voices replayed by loudspeakers also reach the microphone, which is why the
    /// microphone level alone proves nothing.
    func locality(of diarization: AudioDiarization, options: LocalityOptions = .init()) -> [Int: MeetingSpeakerLocality] {
        guard let chunks = try? diarization.transcriptionChunks(maximumDuration: 3600) else { return [:] }
        var totals: [Int: Activity] = [:]
        for chunk in chunks where chunk.speakers.count == 1 {
            let start = chunk.start + options.trim, end = chunk.end - options.trim
            guard end > start else { continue }
            let part = activity(from: start, to: end, thresholds: options.thresholds)
            var sum = totals[chunk.speakers[0], default: Activity()]
            sum.system += part.system
            sum.microphoneOnly += part.microphoneOnly
            sum.total += part.total
            totals[chunk.speakers[0]] = sum
        }
        var result: [Int: MeetingSpeakerLocality] = [:]
        for speaker in diarization.speakerIDs {
            guard let sum = totals[speaker], sum.total >= options.minimumSoloSeconds else {
                result[speaker] = .unknown
                continue
            }
            let systemShare = sum.system / sum.total, microphoneShare = sum.microphoneOnly / sum.total
            if systemShare >= options.remoteSystemShare {
                result[speaker] = .remote
            } else if systemShare <= options.localSystemShare, microphoneShare >= options.localMicrophoneShare {
                result[speaker] = .local
            } else {
                result[speaker] = .unknown
            }
        }
        return result
    }
}

/// Fed from the capture queue with every audio buffer; read once when the recording stops.
final class MeetingTrackActivityMeter: Sendable {
    /// Twelve hours; a longer recording keeps its audio but stops collecting levels.
    static let maximumBins = 172_800

    struct Snapshot: Equatable, Sendable {
        let levels: MeetingTrackLevels
        /// `ProcessInfo.systemUptime` of audio time zero, to place UI observations on the audio timeline.
        let originUptime: TimeInterval
    }

    private struct State {
        var origin: CMTime?
        var originUptime: TimeInterval = 0
        var microphone: [Int8] = []
        var system: [Int8] = []
    }

    private let state = Mutex(State())

    func reset() {
        state.withLock { $0 = State() }
    }

    func note(_ sampleBuffer: CMSampleBuffer, isSystem: Bool, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let time = sampleBuffer.presentationTimeStamp
        guard time.isValid, time.isNumeric else { return }
        let level = Self.decibels(of: sampleBuffer)
        state.withLock { state in
            if state.origin == nil {
                // The writer starts its session at this same first buffer, so bin 0 is WAV time zero.
                state.origin = time
                // Capture timestamps normally use the host clock; fall back to arrival time otherwise.
                state.originUptime = abs(time.seconds - uptime) < 2 ? time.seconds : uptime
            }
            guard let origin = state.origin, let level else { return }
            let offset = (time - origin).seconds
            guard offset.isFinite, offset >= 0 else { return }
            let bin = Int(offset / MeetingTrackLevels.defaultBinSeconds)
            guard bin < Self.maximumBins else { return }
            if isSystem {
                Self.store(level, bin: bin, in: &state.system)
            } else {
                Self.store(level, bin: bin, in: &state.microphone)
            }
        }
    }

    func snapshot() -> Snapshot? {
        state.withLock { state in
            guard state.origin != nil else { return nil }
            return Snapshot(
                levels: MeetingTrackLevels(
                    microphone: Data(state.microphone.map { UInt8(bitPattern: $0) }),
                    system: Data(state.system.map { UInt8(bitPattern: $0) })),
                originUptime: state.originUptime)
        }
    }

    /// How long the system track has been silent up to now. Zero until system audio has arrived.
    func systemSilentSeconds(threshold: Int8 = MeetingTrackLevels.Thresholds().systemActive) -> Double {
        state.withLock { state in
            var bins = 0
            for level in state.system.reversed() {
                guard level < threshold else { break }
                bins += 1
            }
            return Double(bins) * MeetingTrackLevels.defaultBinSeconds
        }
    }

    private static func store(_ level: Int8, bin: Int, in track: inout [Int8]) {
        if track.count <= bin {
            track.append(contentsOf: repeatElement(MeetingTrackLevels.silence, count: bin + 1 - track.count))
        }
        track[bin] = max(track[bin], level)
    }

    /// RMS over every channel of the buffer. ScreenCaptureKit delivers system audio
    /// as separate channel buffers, so a single-buffer read would see nothing.
    static func decibels(of sampleBuffer: CMSampleBuffer) -> Int8? {
        guard let format = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              format.mFormatID == kAudioFormatLinearPCM else { return nil }
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSigned = format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let bits = format.mBitsPerChannel
        var sum = 0.0, count = 0
        let read: ()? = try? sampleBuffer.withAudioBufferList { buffers, _ in
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let bytes = Int(buffer.mDataByteSize)
                if isFloat, bits == 32 {
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: bytes / 4)
                    for sample in samples where sample.isFinite { sum += Double(sample) * Double(sample) }
                    count += samples.count
                } else if isSigned, bits == 16 {
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: bytes / 2)
                    for sample in samples {
                        let value = Double(sample) / Double(Int16.max)
                        sum += value * value
                    }
                    count += samples.count
                } else if isSigned, bits == 32 {
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int32.self), count: bytes / 4)
                    for sample in samples {
                        let value = Double(sample) / Double(Int32.max)
                        sum += value * value
                    }
                    count += samples.count
                }
            }
        }
        guard read != nil, count > 0 else { return nil }
        let rootMeanSquare = (sum / Double(count)).squareRoot()
        guard rootMeanSquare > 0 else { return MeetingTrackLevels.silence }
        return Int8(max(Double(MeetingTrackLevels.silence), min(0, (20 * log10(rootMeanSquare)).rounded())))
    }
}

/// Decides when an online meeting is over: the meeting app let go of the microphone
/// and nothing has been playing for a while. Both are required, because some apps
/// release the microphone whenever the user mutes.
struct MeetingEndDetector: Sendable {
    var requiredMeetingSeconds = 30.0
    var quietSeconds = 60.0

    private var meetingSeconds = 0.0
    private var lastMicrophoneUse: Double?
    private var lastUpdate: Double?

    /// Call every few seconds with a steady clock. Returns true once, when the meeting has ended.
    mutating func update(now: Double, meetingAppUsesMicrophone: Bool, systemSilentSeconds: Double) -> Bool {
        defer { lastUpdate = now }
        if meetingAppUsesMicrophone {
            // A long pause between updates (sleep, a stalled timer) is not meeting time.
            if let lastUpdate, lastMicrophoneUse != nil { meetingSeconds += min(10, max(0, now - lastUpdate)) }
            lastMicrophoneUse = now
            return false
        }
        guard meetingSeconds >= requiredMeetingSeconds, let lastMicrophoneUse,
              now - lastMicrophoneUse >= quietSeconds, systemSilentSeconds >= quietSeconds else { return false }
        meetingSeconds = 0
        self.lastMicrophoneUse = nil
        return true
    }
}
