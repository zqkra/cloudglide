import Foundation

/// The utterances the latency benchmark replays, loaded from a JSON manifest.
public struct LatencyCorpus: Codable, Sendable, Equatable {
    public struct Preparation: Codable, Sendable, Equatable {
        /// `activate` (app name), `openURL` (http(s) URL, or a path relative to the manifest),
        /// `openNewFile` (app name; opens an empty temporary text file in it) or
        /// `stageFile` (path; creates a small file there for the command to use).
        public let kind: String
        public let value: String

        public init(kind: String, value: String) {
            self.kind = kind
            self.value = value
        }
    }

    public struct Item: Codable, Sendable, Equatable {
        public let id: String
        /// BCP 47 language of the spoken text, such as `es` or `en`.
        public let language: String
        public let text: String
        /// `local` when the command should run on the no-model fast path, `model` otherwise.
        public let expectedRoute: String
        /// What the first visible action should be: openApp, openSite, click, type, drag, scroll, shortcut, find.
        public let action: String
        /// Recording to replay, relative to the manifest. Synthesized with `say` when missing.
        public let wav: String?
        /// Preferred `say` voice for synthesis; any installed voice of `language` is used otherwise.
        public let voice: String?
        public let prepare: [Preparation]?

        public init(id: String, language: String, text: String, expectedRoute: String, action: String,
                    wav: String? = nil, voice: String? = nil, prepare: [Preparation]? = nil) {
            self.id = id
            self.language = language
            self.text = text
            self.expectedRoute = expectedRoute
            self.action = action
            self.wav = wav
            self.voice = voice
            self.prepare = prepare
        }

        /// Where the recording for this item lives (whether or not it exists yet).
        public func wavURL(relativeTo directory: URL) -> URL {
            directory.appendingPathComponent(wav ?? "audio/\(id).wav")
        }
    }

    public let version: Int
    public let items: [Item]

    public init(version: Int = 1, items: [Item]) {
        self.version = version
        self.items = items
    }

    public static func load(from url: URL) throws -> LatencyCorpus {
        let corpus = try JSONDecoder().decode(LatencyCorpus.self, from: Data(contentsOf: url))
        var seen = Set<String>()
        for item in corpus.items {
            guard seen.insert(item.id).inserted else {
                throw PCMWave.Error.invalid("Duplicate corpus id \(item.id)")
            }
            guard item.expectedRoute == "local" || item.expectedRoute == "model" else {
                throw PCMWave.Error.invalid("\(item.id): expectedRoute must be local or model")
            }
        }
        return corpus
    }
}

/// Minimal RIFF/WAVE reader and writer for 16 kHz mono benchmark audio.
public enum PCMWave {
    public enum Error: Swift.Error, LocalizedError, Equatable {
        case invalid(String)

        public var errorDescription: String? {
            switch self {
            case .invalid(let message): return message
            }
        }
    }

    /// Decodes integer PCM (8, 16, 24, 32 bit) or 32/64-bit float WAVE data, mixes it to mono and
    /// resamples it linearly to `sampleRate`.
    public static func decode(_ data: Data, sampleRate targetRate: Double = 16_000) throws -> [Float] {
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard bytes.count >= 12, String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: bytes[8..<12], encoding: .ascii) == "WAVE" else {
            throw Error.invalid("Not a RIFF/WAVE file")
        }
        var format = 0, channels = 0, rate = 0, bits = 0
        var payload: Range<Int>?
        var offset = 12
        while offset + 8 <= bytes.count {
            let id = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            let body = offset + 8
            let end = min(bytes.count, body + size)
            if id == "fmt ", size >= 16, end - body >= 16 {
                format = u16(body)
                channels = u16(body + 2)
                rate = u32(body + 4)
                bits = u16(body + 14)
                if format == 0xFFFE {
                    guard end - body >= 26 else { throw Error.invalid("Truncated WAVE_FORMAT_EXTENSIBLE header") }
                    format = u16(body + 24)
                }
            } else if id == "data" {
                guard body + size <= bytes.count else { throw Error.invalid("Truncated data chunk") }
                payload = body..<end
            }
            offset = body + size + (size & 1)
        }
        guard let payload, channels > 0, rate > 0, bits > 0 else { throw Error.invalid("Missing fmt or data chunk") }
        let width = bits / 8
        guard bits % 8 == 0, (format == 1 && [1, 2, 3, 4].contains(width)) || (format == 3 && (width == 4 || width == 8)) else {
            throw Error.invalid("Unsupported WAVE encoding (format \(format), \(bits) bit)")
        }
        let frameBytes = width * channels
        let frames = payload.count / frameBytes
        var mono = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels {
                let o = payload.lowerBound + frame * frameBytes + channel * width
                let value: Float
                switch (format, width) {
                case (1, 1): value = (Float(bytes[o]) - 128) / 128
                case (1, 2): value = Float(Int16(bitPattern: UInt16(u16(o)))) / 32_768
                case (1, 3):
                    let raw = Int32(bitPattern: UInt32(bytes[o]) << 8 | UInt32(bytes[o + 1]) << 16 | UInt32(bytes[o + 2]) << 24)
                    value = Float(raw >> 8) / 8_388_608
                case (1, 4): value = Float(Int32(bitPattern: UInt32(u32(o)))) / 2_147_483_648
                case (3, 4): value = Float(bitPattern: UInt32(u32(o)))
                default:
                    let low = UInt64(UInt32(u32(o))), high = UInt64(UInt32(u32(o + 4)))
                    value = Float(Double(bitPattern: low | high << 32))
                }
                sum += value
            }
            mono[frame] = sum / Float(channels)
        }
        return resample(mono, from: Double(rate), to: targetRate)
    }

    public static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard sourceRate != targetRate, !samples.isEmpty else { return samples }
        let count = Int((Double(samples.count) * targetRate / sourceRate).rounded())
        let step = sourceRate / targetRate
        return (0..<count).map { i in
            let position = Double(i) * step
            let index = Int(position)
            guard index + 1 < samples.count else { return samples[min(index, samples.count - 1)] }
            let fraction = Float(position - Double(index))
            return samples[index] + (samples[index + 1] - samples[index]) * fraction
        }
    }

    /// 16-bit PCM mono WAVE data.
    public static func encode(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        var data = Data()
        func append(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF"); append32(36 + samples.count * 2); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1); append32(sampleRate); append32(sampleRate * 2); append16(2); append16(16)
        append("data"); append32(samples.count * 2)
        for sample in samples {
            let clipped = max(-1, min(1, sample))
            withUnsafeBytes(of: Int16((clipped * 32_767).rounded()).littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// The first and last sample of 10 ms frames whose RMS reaches 10% of the loudest frame (-20 dB),
    /// with an absolute floor so a silent file has no voiced range. This is the benchmark's ground
    /// truth for when the speaker started and stopped.
    public static func voicedRange(_ samples: [Float], sampleRate: Double = 16_000) -> Range<Int>? {
        let frame = max(1, Int(sampleRate / 100))
        let count = samples.count / frame
        guard count > 0 else { return nil }
        var rms = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var sum: Float = 0
            for s in samples[(i * frame)..<((i + 1) * frame)] { sum += s * s }
            rms[i] = (sum / Float(frame)).squareRoot()
        }
        let threshold = max(0.003, (rms.max() ?? 0) * 0.1)
        guard let first = rms.firstIndex(where: { $0 >= threshold }),
              let last = rms.lastIndex(where: { $0 >= threshold }) else { return nil }
        return (first * frame)..<((last + 1) * frame)
    }
}
