import Foundation

/// Pure-Swift 16 kHz mono Voice Activity Detector (VAD) tuned for hands-free desktop assistants.
///
/// Combines four lightweight DSP cues (~0.02 ms per 10 ms frame) so background noise (AC, fans,
/// room murmur, keyboard taps, mouse clicks) never keeps an utterance hanging after the user
/// stops talking, while natural mid-sentence pauses (up to ~420-560 ms) never cut speech in half:
/// 1. Speech-band filter (~220 Hz - 3,400 Hz) rejecting low-frequency rumble and high-frequency hiss.
/// 2. Lag-autocorrelation voicing periodicity (85 Hz - 320 Hz human pitch band) + Zero-Crossing Rate.
/// 3. Speaker-locked loudness tracking (updated ONLY on clearly voiced speech frames, never decayed by noise).
/// 4. Sustained speech-resume confirmation (50 ms) + strong-speech deadlock timeout (750 ms) so
///    transient clicks or elevated room noise can never reset or stall end-of-speech detection.
public struct SpeechVADEngine: Sendable {
    public enum Event: Sendable {
        case speechStarted
        case previewReady([Float])
        /// Trailing silence reached `endpointCandidateSilenceFrames`. If the speaker stays silent,
        /// `utteranceCompleted` will carry exactly these samples, so work derived from them can start early.
        case endpointCandidate([Float])
        /// Speech resumed after an `endpointCandidate`; anything derived from it is obsolete.
        case endpointCandidateRevoked
        case utteranceCompleted(samples: [Float], voiceEndMs: Double)
    }

    public static let sampleRate: Double = 16_000
    public static let frameSamples: Int = 160              // 10 ms analysis frame
    public static let frameDurationMs: Double = 10.0
    public static let leadInSamples: Int = 4_800           // 300 ms pre-roll
    public static let maxUtteranceSamples: Int = 400_000   // 25.0 s ceiling
    public static let maxTrailingSilenceSamples: Int = 3_200 // 200 ms acoustic tail kept for STT

    private static let hpfAlpha: Float = 0.918             // ~220 Hz 1st-order HPF (cuts fan/AC rumble)
    private static let lpfAlpha: Float = 0.57              // ~3,400 Hz 1st-order LPF (cuts hiss/rustle)
    private static let initialNoiseFloor: Float = 0.0025
    private static let minNoiseFloor: Float = 0.0008
    private static let maxNoiseFloor: Float = 0.090
    private static let minStartThreshold: Float = 0.011
    private static let minHoldThreshold: Float = 0.007

    // Speech onset gating (rejects clicks, keyboard taps, and short room thumps)
    private static let triggerVoicedFrames: Int = 12       // 120 ms speech-like frames
    private static let triggerConsecutiveFrames: Int = 7   // 70 ms unbroken speech
    private static let triggerStrongFrames: Int = 4        // 40 ms clearly voiced above start threshold
    private static let preTriggerAbortSilenceFrames: Int = 18 // 180 ms silence cancels false start
    private static let preTriggerMaxFrames: Int = 80       // 800 ms cap on unconfirmed candidate

    // Balanced endpointing: crisp on short commands, patient on natural mid-sentence pauses
    private static let shortSpeechCutoffFrames: Int = 220  // 2.2 s threshold between short and longer speech
    private static let shortSilenceEndpointFrames: Int = 42 // 420 ms silence ends short command cleanly
    private static let longSilenceEndpointFrames: Int = 56  // 560 ms silence preserves natural breaths mid-sentence
    private static let maxNoStrongVoiceFrames: Int = 75    // 750 ms without real speech breaks any noise deadlock
    private static let resumeSpeechConfirmFrames: Int = 5  // 50 ms sustained speech required to cancel countdown

    /// Equal to the retained acoustic tail, so the candidate is the same prefix `finishUtterance` trims to.
    public static let endpointCandidateSilenceFrames: Int = maxTrailingSilenceSamples / frameSamples

    private static let previewIntervalFrames: Int = 95     // 950 ms between partial previews
    private static let maxPreviewTrailingSilenceFrames: Int = 2
    private static let noiseWindowFrames: Int = 30         // 300 ms rolling minimum window during speech

    private static let busyBargeInVoicedFrames: Int = 22
    private static let busyBargeInConsecutiveFrames: Int = 12

    // Pitch autocorrelation window at 16 kHz: 50 samples (320 Hz) ... 188 samples (85 Hz)
    private static let pitchMinLag: Int = 50
    private static let pitchMaxLag: Int = 188
    private static let pitchHistorySize: Int = 400         // 25 ms rolling speech-band history

    public var assistantBusy: Bool = false

    public private(set) var inSpeech: Bool = false
    public private(set) var triggered: Bool = false
    public private(set) var noiseFloor: Float = SpeechVADEngine.initialNoiseFloor
    /// Timestamp of the first frame of the current utterance candidate, before `speechStarted` confirmed it.
    public private(set) var speechOnsetMs: Double = 0

    private var leadIn: [Float] = []
    private var speechSamples: [Float] = []
    private var activeSpeechFrames: Int = 0
    private var voicedFrames: Int = 0
    private var strongOnsetFrames: Int = 0
    private var consecutiveVoicedFrames: Int = 0
    private var maxConsecutiveVoicedFrames: Int = 0
    private var trailingSilenceFrames: Int = 0
    private var silenceBreakVoicedFrames: Int = 0
    private var framesSinceStrongSpeech: Int = 0
    private var speakerVoiceEnergy: Float = 0
    private var lastPreviewAudioFrames: Int = 0
    private var lastVoiceSampleCount: Int = 0
    private var lastStrongVoiceSampleCount: Int = 0
    private var lastVoiceAtMs: Double = 0
    private var lastStrongVoiceAtMs: Double = 0
    private var endpointCandidateOpen: Bool = false

    private var windowMinEnergy: Float = .greatestFiniteMagnitude
    private var windowFrameCount: Int = 0

    // Filter state (VAD analysis only; raw PCM sent to STT stays untouched)
    private var hpfPrevX: Float = 0
    private var hpfPrevY: Float = 0
    private var lpfPrevY: Float = 0
    private var bandHistory: [Float] = []

    public init() {
        bandHistory.reserveCapacity(Self.pitchHistorySize + Self.frameSamples)
    }

    public mutating func resetAll() {
        leadIn.removeAll(keepingCapacity: true)
        resetUtterance()
        noiseFloor = Self.initialNoiseFloor
        hpfPrevX = 0
        hpfPrevY = 0
        lpfPrevY = 0
        bandHistory.removeAll(keepingCapacity: true)
    }

    public mutating func resetUtterance() {
        speechSamples.removeAll(keepingCapacity: true)
        inSpeech = false
        triggered = false
        activeSpeechFrames = 0
        voicedFrames = 0
        strongOnsetFrames = 0
        consecutiveVoicedFrames = 0
        maxConsecutiveVoicedFrames = 0
        trailingSilenceFrames = 0
        silenceBreakVoicedFrames = 0
        framesSinceStrongSpeech = 0
        speakerVoiceEnergy = 0
        lastPreviewAudioFrames = 0
        lastVoiceSampleCount = 0
        lastStrongVoiceSampleCount = 0
        lastVoiceAtMs = 0
        lastStrongVoiceAtMs = 0
        speechOnsetMs = 0
        endpointCandidateOpen = false
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    /// Processes exactly one 10 ms frame (160 samples at 16 kHz) and returns UI audio level + VAD events.
    public mutating func processFrame(
        _ frame: ArraySlice<Float>,
        timestampMs: Double
    ) -> (level: Float, events: [Event]) {
        let features = extractFeatures(frame)
        let energy = features.bandEnergy
        let normalizedLevel = min(1.0, max(0.0, energy * 10.0))

        // Speech likelihood cue: reject broadband hiss/clicks (high ZCR + low pitch periodicity)
        // and low-frequency rumble (poor speech-band energy ratio).
        let isPitchPeriodic = features.periodicity >= 0.32
        let isSpeechLikeSpectrum = features.bandRatio >= 0.28 && (isPitchPeriodic || features.zcr <= 0.26)
        let isUnvoicedFricative = features.bandRatio >= 0.35 && features.zcr <= 0.44

        let startBoost: Float = assistantBusy ? 1.45 : 1.0
        let startThreshold = max(Self.minStartThreshold, noiseFloor * 2.8 + 0.0045) * startBoost
        let baseHold = max(Self.minHoldThreshold, noiseFloor * 1.9 + 0.0028)
        // Speaker-relative release threshold: tracks ONLY strong speech peaks so room noise
        // below ~30% of the speaker's loudness immediately counts as silence.
        let relativeHold = min(speakerVoiceEnergy * 0.30, 0.045)
        let holdThreshold = max(baseHold, relativeHold)

        var events: [Event] = []

        if !inSpeech {
            leadIn.append(contentsOf: frame)
            if leadIn.count > Self.leadInSamples {
                leadIn.removeFirst(leadIn.count - Self.leadInSamples)
            }
            if energy < startThreshold || !isSpeechLikeSpectrum {
                updateIdleNoiseFloor(energy: energy, isSpeechLike: isSpeechLikeSpectrum && energy >= startThreshold)
                return (normalizedLevel, events)
            }

            inSpeech = true
            triggered = false
            speechSamples = leadIn
            leadIn.removeAll(keepingCapacity: true)
            activeSpeechFrames = 0
            voicedFrames = 0
            strongOnsetFrames = 0
            consecutiveVoicedFrames = 0
            maxConsecutiveVoicedFrames = 0
            trailingSilenceFrames = 0
            silenceBreakVoicedFrames = 0
            framesSinceStrongSpeech = 0
            speakerVoiceEnergy = energy
            lastPreviewAudioFrames = 0
            lastVoiceSampleCount = speechSamples.count
            lastStrongVoiceSampleCount = speechSamples.count
            lastVoiceAtMs = timestampMs
            lastStrongVoiceAtMs = timestampMs
            speechOnsetMs = timestampMs
            windowMinEnergy = energy
            windowFrameCount = 0
        } else {
            let remaining = Self.maxUtteranceSamples - speechSamples.count
            if remaining > 0 {
                if frame.count <= remaining {
                    speechSamples.append(contentsOf: frame)
                } else {
                    speechSamples.append(contentsOf: frame.prefix(remaining))
                }
            }
        }

        activeSpeechFrames += 1
        updateInSpeechNoiseFloor(energy: energy, isPitchPeriodic: isPitchPeriodic)

        // Strong speech frame: genuinely above start threshold (or well above room floor with speech spectrum)
        let strongSpeechFloor = max(startThreshold, speakerVoiceEnergy * 0.36)
        let isStrongSpeech = energy >= strongSpeechFloor && isSpeechLikeSpectrum
        // Continuation voiced frame: keeps natural soft syllable tails/fricatives alive while speaking,
        // without letting flat broadband noise hold the mic open.
        let isVoiced = energy >= holdThreshold && (isSpeechLikeSpectrum || (trailingSilenceFrames == 0 && isUnvoicedFricative))

        if isStrongSpeech {
            if energy > speakerVoiceEnergy {
                speakerVoiceEnergy = speakerVoiceEnergy * 0.65 + energy * 0.35
            } else {
                // Very gentle decay ONLY during real strong speech (never dragged down by background noise)
                speakerVoiceEnergy = speakerVoiceEnergy * 0.996 + energy * 0.004
            }
            framesSinceStrongSpeech = 0
            lastStrongVoiceSampleCount = speechSamples.count
            lastStrongVoiceAtMs = timestampMs
        } else {
            framesSinceStrongSpeech += 1
        }

        if isVoiced {
            voicedFrames += 1
            if isStrongSpeech { strongOnsetFrames += 1 }
            consecutiveVoicedFrames += 1
            if consecutiveVoicedFrames > maxConsecutiveVoicedFrames {
                maxConsecutiveVoicedFrames = consecutiveVoicedFrames
            }

            if trailingSilenceFrames > 0 {
                // Require 50 ms of sustained speech-like audio before cancelling trailing silence.
                // Never allow a single 10-20 ms click/cough/spike to reset the end-of-speech countdown.
                if isSpeechLikeSpectrum {
                    silenceBreakVoicedFrames += 1
                } else {
                    silenceBreakVoicedFrames = 0
                }
                if silenceBreakVoicedFrames >= Self.resumeSpeechConfirmFrames {
                    trailingSilenceFrames = 0
                    silenceBreakVoicedFrames = 0
                    lastVoiceSampleCount = speechSamples.count
                    lastVoiceAtMs = timestampMs
                } else {
                    trailingSilenceFrames += 1
                }
            } else {
                lastVoiceSampleCount = speechSamples.count
                lastVoiceAtMs = timestampMs
            }
        } else {
            consecutiveVoicedFrames = 0
            silenceBreakVoicedFrames = 0
            trailingSilenceFrames += 1
        }

        if !triggered {
            let reqVoiced = assistantBusy ? Self.busyBargeInVoicedFrames : Self.triggerVoicedFrames
            let reqConsec = assistantBusy ? Self.busyBargeInConsecutiveFrames : Self.triggerConsecutiveFrames
            let reqStrong = assistantBusy ? max(Self.triggerStrongFrames + 3, 7) : Self.triggerStrongFrames
            if voicedFrames >= reqVoiced,
               maxConsecutiveVoicedFrames >= reqConsec,
               strongOnsetFrames >= reqStrong {
                triggered = true
                lastPreviewAudioFrames = 0
                events.append(.speechStarted)
            } else if trailingSilenceFrames >= Self.preTriggerAbortSilenceFrames ||
                      activeSpeechFrames >= Self.preTriggerMaxFrames ||
                      speechSamples.count >= Self.maxUtteranceSamples {
                abortCandidateSpeech()
                return (normalizedLevel, events)
            }
        }

        if triggered,
           activeSpeechFrames - lastPreviewAudioFrames >= Self.previewIntervalFrames,
           trailingSilenceFrames < Self.maxPreviewTrailingSilenceFrames,
           framesSinceStrongSpeech < 25 {
            lastPreviewAudioFrames = activeSpeechFrames
            events.append(.previewReady(speechSamples))
        }

        let endpointSilenceFrames = activeSpeechFrames <= Self.shortSpeechCutoffFrames
            ? Self.shortSilenceEndpointFrames
            : Self.longSilenceEndpointFrames

        if endpointCandidateOpen && trailingSilenceFrames == 0 {
            endpointCandidateOpen = false
            events.append(.endpointCandidateRevoked)
        } else if triggered, !endpointCandidateOpen,
                  trailingSilenceFrames == Self.endpointCandidateSilenceFrames,
                  trailingSilenceFrames < endpointSilenceFrames,
                  framesSinceStrongSpeech + framesUntilSilenceEndpoint() <= Self.maxNoStrongVoiceFrames,
                  speechSamples.count < Self.maxUtteranceSamples {
            endpointCandidateOpen = true
            let end = min(speechSamples.count, lastVoiceSampleCount + Self.maxTrailingSilenceSamples)
            events.append(.endpointCandidate(Array(speechSamples.prefix(end))))
        }

        // End speech cleanly on natural silence OR if 750 ms pass without genuine strong speech
        // (breaks elevated room/fan/chatter deadlocks without cutting real mid-sentence pauses).
        let reachedSilenceEndpoint = triggered && trailingSilenceFrames >= endpointSilenceFrames
        let reachedNoiseDeadlockBreaker = triggered && framesSinceStrongSpeech >= Self.maxNoStrongVoiceFrames

        if reachedSilenceEndpoint || reachedNoiseDeadlockBreaker || speechSamples.count >= Self.maxUtteranceSamples {
            let preferStrongTrim = reachedNoiseDeadlockBreaker && !reachedSilenceEndpoint
            if let completed = finishUtterance(extraSamples: [], preferStrongTrim: preferStrongTrim) {
                events.append(completed)
            }
        }

        return (normalizedLevel, events)
    }

    /// Frames of continued silence until the silence endpoint fires. The short endpoint applies
    /// only if it is reached before the utterance crosses the short-speech cutoff.
    private func framesUntilSilenceEndpoint() -> Int {
        let toShort = Self.shortSilenceEndpointFrames - trailingSilenceFrames
        if activeSpeechFrames + toShort <= Self.shortSpeechCutoffFrames {
            return max(0, toShort)
        }
        return max(0, Self.longSilenceEndpointFrames - trailingSilenceFrames)
    }

    public mutating func finishUtterance(extraSamples: [Float] = [], preferStrongTrim: Bool = false) -> Event? {
        guard inSpeech else { return nil }
        if !extraSamples.isEmpty, speechSamples.count < Self.maxUtteranceSamples {
            let remaining = Self.maxUtteranceSamples - speechSamples.count
            speechSamples.append(contentsOf: extraSamples.prefix(remaining))
        }

        let wasTriggered = triggered
        let voiceEndMs = preferStrongTrim ? lastStrongVoiceAtMs : lastVoiceAtMs
        let trimAnchor = preferStrongTrim ? lastStrongVoiceSampleCount : lastVoiceSampleCount
        let captured: [Float]
        if wasTriggered {
            let cappedCount = min(speechSamples.count, Self.maxUtteranceSamples)
            let trimEnd = min(cappedCount, trimAnchor + Self.maxTrailingSilenceSamples)
            if trimEnd > 0, trimEnd < speechSamples.count {
                captured = Array(speechSamples.prefix(trimEnd))
            } else if cappedCount < speechSamples.count {
                captured = Array(speechSamples.prefix(cappedCount))
            } else {
                captured = speechSamples
            }
        } else {
            captured = []
        }

        resetUtterance()
        guard wasTriggered, !captured.isEmpty else { return nil }
        return .utteranceCompleted(samples: captured, voiceEndMs: voiceEndMs)
    }

    // MARK: - Lightweight DSP Feature Extraction

    private struct FrameFeatures {
        let bandEnergy: Float
        let bandRatio: Float
        let zcr: Float
        let periodicity: Float
    }

    private mutating func extractFeatures(_ frame: ArraySlice<Float>) -> FrameFeatures {
        let count = frame.count
        guard count > 0 else {
            return FrameFeatures(bandEnergy: 0, bandRatio: 0, zcr: 0, periodicity: 0)
        }

        var rawSumSq: Float = 0
        var bandSumSq: Float = 0
        var zeroCrossings = 0
        var prevX = hpfPrevX
        var prevHPF = hpfPrevY
        var prevLPF = lpfPrevY
        var prevSign: Float = prevLPF

        for raw in frame {
            let x = raw.isFinite ? raw : 0
            rawSumSq += x * x
            let hp = Self.hpfAlpha * (prevHPF + x - prevX)
            let bp = prevLPF + Self.lpfAlpha * (hp - prevLPF)
            prevX = x
            prevHPF = hp
            prevLPF = bp

            bandSumSq += bp * bp
            if (bp >= 0 && prevSign < 0) || (bp < 0 && prevSign >= 0) {
                zeroCrossings += 1
            }
            prevSign = bp
            bandHistory.append(bp)
        }

        hpfPrevX = prevX
        hpfPrevY = prevHPF
        lpfPrevY = prevLPF

        if bandHistory.count > Self.pitchHistorySize {
            bandHistory.removeFirst(bandHistory.count - Self.pitchHistorySize)
        }

        let bandEnergy = sqrt(bandSumSq / Float(count))
        let rawEnergy = sqrt(rawSumSq / Float(count))
        let bandRatio = rawEnergy > 1e-6 ? min(1.0, bandEnergy / rawEnergy) : 0
        let zcr = Float(zeroCrossings) / Float(count)

        // Normalized lag autocorrelation across human pitch range (85-320 Hz), strided by 2 for speed (~12 us/frame)
        let periodicity = computePitchPeriodicity(bandEnergy: bandEnergy)
        return FrameFeatures(bandEnergy: bandEnergy, bandRatio: bandRatio, zcr: zcr, periodicity: periodicity)
    }

    private func computePitchPeriodicity(bandEnergy: Float) -> Float {
        guard bandEnergy > 0.0055, bandHistory.count >= Self.pitchMaxLag + Self.frameSamples else {
            return 0
        }
        let n = bandHistory.count
        let win = Self.frameSamples
        let baseStart = n - win

        var refEnergy: Float = 0
        var i = 0
        while i < win {
            let s = bandHistory[baseStart + i]
            refEnergy += s * s
            i += 2
        }
        guard refEnergy > 1e-7 else { return 0 }

        var bestCorr: Float = 0
        var lag = Self.pitchMinLag
        while lag <= Self.pitchMaxLag {
            let shiftedStart = baseStart - lag
            var dot: Float = 0
            var lagEnergy: Float = 0
            var j = 0
            while j < win {
                let a = bandHistory[baseStart + j]
                let b = bandHistory[shiftedStart + j]
                dot += a * b
                lagEnergy += b * b
                j += 2
            }
            let denom = sqrt(refEnergy * lagEnergy)
            if denom > 1e-7 {
                let corr = dot / denom
                if corr > bestCorr { bestCorr = corr }
            }
            lag += 3
        }
        return max(0, min(1, bestCorr))
    }

    private mutating func updateIdleNoiseFloor(energy: Float, isSpeechLike: Bool) {
        if isSpeechLike { return }
        // Track room noise cleanly upward and downward while idle
        let rate: Float = energy < noiseFloor ? 0.08 : 0.035
        let updated = noiseFloor + (energy - noiseFloor) * rate
        noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
    }

    private mutating func updateInSpeechNoiseFloor(energy: Float, isPitchPeriodic: Bool) {
        // NEVER let voiced/periodic human speech raise the room noise floor (otherwise a fast
        // continuous sentence with no breathing gap inflates noiseFloor and cuts the speaker off!).
        if !isPitchPeriodic {
            if energy < windowMinEnergy {
                windowMinEnergy = energy
            }
            windowFrameCount += 1
        }
        guard windowFrameCount >= Self.noiseWindowFrames else { return }
        if windowMinEnergy.isFinite && windowMinEnergy > noiseFloor * 1.20 {
            let updated = noiseFloor + (windowMinEnergy - noiseFloor) * 0.45
            noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
        }
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    private mutating func abortCandidateSpeech() {
        let keepCount = min(Self.leadInSamples, speechSamples.count)
        if keepCount > 0 {
            leadIn = Array(speechSamples.suffix(keepCount))
        }
        resetUtterance()
    }
}
