import Foundation

// MARK: - Decoupled Service Protocols

public enum StreamingDecisionChunk: Sendable {
    case action(DesktopAction, index: Int)
    case annotation(ScreenAnnotation, index: Int)
    case statusLabel(String)
}

/// Only locally authored, credential-free messages may bypass the generic model error.
public protocol UserFacingProviderError: LocalizedError {}

public protocol ModelProvider: Sendable {
    var capabilities: ProviderCapabilities { get }
    func healthCheck() async -> ProviderHealth
    func decide(context: TurnContext) async throws -> ModelDecision
    func decideStreaming(
        context: TurnContext,
        onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
    ) async throws -> ModelDecision
    func warmUp() async
    func shutdown() async
}

public extension ModelProvider {
    func decideStreaming(
        context: TurnContext,
        onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
    ) async throws -> ModelDecision {
        try await decide(context: context)
    }
    func warmUp() async {}
    func shutdown() async {}
}

public protocol ScreenCaptureProvider: Sendable {
    func latestFrame() async throws -> ScreenFrame
    func captureFreshFrame() async throws -> ScreenFrame
    func currentDisplayTopology() async -> [DisplayDescriptor]
}

public protocol DesktopToolExecutor: Sendable {
    func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome
    func releaseAllHeldInputs() async
    /// Moves the real pointer to where `action` will act and returns once it has arrived there.
    /// Returns `false` when the executor does not move a pointer for this action; the engine then
    /// falls back to a fixed dwell before revalidating the frame.
    func preparePointer(for action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> Bool
}

extension DesktopToolExecutor {
    public func preparePointer(for action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> Bool {
        false
    }
}

public protocol SpeechOutputSink: Sendable {
    func speak(_ text: String) async
    func stopImmediately() async
}

public protocol TurnEventListener: Sendable {
    func onEvent(_ event: TurnEvent) async
}

public struct NoopSpeechOutput: SpeechOutputSink {
    public init() {}
    public func speak(_ text: String) async {}
    public func stopImmediately() async {}
}

public struct TurnEngineConfig: Sendable {
    /// Maximum age of a frame before pointer/keyboard actions require strict revalidation.
    public let maxFrameAgeMs: Double
    /// Maximum perceptual hash Hamming distance allowed between decision frame and pre-action frame.
    public let maxPreActionHashDelta: Int
    /// Maximum autonomous observe-decide-act-verify cycles per user instruction.
    public let maxStepsPerTurn: Int
    /// Post-action settle wait before capturing the verification frame.
    public let verificationSettleMs: UInt64
    /// Minimum quiet period (ms) after physical user mouse/keyboard input before resuming autonomous clicks.
    public let userInterventionQuietMs: Double
    /// Hard upper age limit (ms) for strict revalidation of an expired frame when the screen is unchanged.
    public let maxRevalidatedFrameAgeMs: Double
    /// Maximum age (ms) for reusing `latestFrame()` at turn start before capturing a fresh frame.
    public let initialLatestFrameMaxAgeMs: Double
    /// Poll interval (ms) for checking `latestFrame()` during background live observation.
    public let liveObservationPollIntervalMs: UInt64
    /// Minimum interval (ms) between background observation model requests.
    public let liveObservationMinIntervalMs: Double
    /// Maximum age (ms) for reusing an ephemeral background observation in the next foreground decide.
    public let liveObservationMaxContextAgeMs: Double
    /// Delay (ms) applied to background observation after `pauseLiveObservationForSpeech()`.
    public let liveObservationSpeechPauseMs: Double
    /// Minimum perceptual hash Hamming distance for a visual-only change to trigger background observation.
    public let liveObservationMinHashDelta: Int
    /// Initial backoff (ms) after a failed background observation request.
    public let liveObservationBaseBackoffMs: Double
    /// Maximum backoff (ms) after repeated failed background observation requests.
    public let liveObservationMaxBackoffMs: Double
    /// Wall-clock budget (ms) per turn for steps that only wait on a long-running operation (export, render, download).
    /// Waiting steps do not consume `maxStepsPerTurn`; once this budget is spent the turn ends with a resumable reply.
    public let maxWaitPerTurnMs: Double
    /// Delay (ms) between re-observations while the screen shows an operation still progressing.
    public let progressPollMs: UInt64

    public init(
        maxFrameAgeMs: Double = 8_000,
        maxPreActionHashDelta: Int = 10,
        maxStepsPerTurn: Int = 14,
        verificationSettleMs: UInt64 = 220,
        userInterventionQuietMs: Double = 1_200,
        maxRevalidatedFrameAgeMs: Double = 25_000,
        initialLatestFrameMaxAgeMs: Double = 250,
        liveObservationPollIntervalMs: UInt64 = 1_000,
        liveObservationMinIntervalMs: Double = 6_000,
        liveObservationMaxContextAgeMs: Double = 30_000,
        liveObservationSpeechPauseMs: Double = 4_000,
        liveObservationMinHashDelta: Int = 6,
        liveObservationBaseBackoffMs: Double = 12_000,
        liveObservationMaxBackoffMs: Double = 60_000,
        maxWaitPerTurnMs: Double = 300_000,
        progressPollMs: UInt64 = 1_000
    ) {
        self.maxFrameAgeMs = maxFrameAgeMs
        self.maxPreActionHashDelta = maxPreActionHashDelta
        self.maxStepsPerTurn = maxStepsPerTurn
        self.verificationSettleMs = verificationSettleMs
        self.userInterventionQuietMs = userInterventionQuietMs
        self.maxRevalidatedFrameAgeMs = maxRevalidatedFrameAgeMs
        self.initialLatestFrameMaxAgeMs = initialLatestFrameMaxAgeMs
        self.liveObservationPollIntervalMs = liveObservationPollIntervalMs
        self.liveObservationMinIntervalMs = liveObservationMinIntervalMs
        self.liveObservationMaxContextAgeMs = liveObservationMaxContextAgeMs
        self.liveObservationSpeechPauseMs = liveObservationSpeechPauseMs
        self.liveObservationMinHashDelta = liveObservationMinHashDelta
        self.liveObservationBaseBackoffMs = liveObservationBaseBackoffMs
        self.liveObservationMaxBackoffMs = liveObservationMaxBackoffMs
        self.maxWaitPerTurnMs = maxWaitPerTurnMs
        self.progressPollMs = progressPollMs
    }
}

public struct TurnResult: Sendable {
    public let turnID: String
    public let taskID: Int64
    public let succeeded: Bool
    public let cancelled: Bool
    public let finalReply: String
    public let outcomes: [ActionOutcome]
    public let stepsExecuted: Int

    public init(
        turnID: String,
        taskID: Int64,
        succeeded: Bool,
        cancelled: Bool,
        finalReply: String,
        outcomes: [ActionOutcome],
        stepsExecuted: Int
    ) {
        self.turnID = turnID
        self.taskID = taskID
        self.succeeded = succeeded
        self.cancelled = cancelled
        self.finalReply = finalReply
        self.outcomes = outcomes
        self.stepsExecuted = stepsExecuted
    }
}

/// Real-time turn and task coordinator.
///
/// Guarantees:
/// - Strict turn epochs: an interruption or new instruction immediately invalidates stale work.
/// - FrameFence: never executes coordinate actions against an expired or visually mutated screen.
/// - Safe cancellation: cancels in-flight provider call, halts pending actions, releases held keys/buttons,
///   stops speech output immediately, and checkpoints task continuity to SQLite memory.
/// - Consequential action gating: pauses for explicit user approval when SafetyPolicy flags risk.
public actor TurnEngine {
    private var provider: any ModelProvider
    private let screen: any ScreenCaptureProvider
    private let desktop: any DesktopToolExecutor
    private let memory: MemoryStore
    private let safety: SafetyPolicy
    private let speech: any SpeechOutputSink
    private let config: TurnEngineConfig

    private var listeners: [UUID: any TurnEventListener] = [:]
    private var state: AssistantState = .idle
    private var currentTask: TaskRecord?
    private var activeEpoch: UInt64 = 0
    private var activeTurnTask: Task<TurnResult, Never>?
    private var paused: Bool = false
    private var lastUserPhysicalInputMs: Double = 0
    private var providerGeneration: UInt64 = 0
    private var foregroundTurnDepth: Int = 0

    // Background live observation state (ephemeral in-memory only, never persisted to SQLite)
    private var liveObservationActive: Bool = false
    private var liveObservationSessionGeneration: UInt64 = 0
    private var liveObservationRequestGeneration: UInt64 = 0
    private var liveObservationPollTask: Task<Void, Never>?
    private var liveObservationInFlightTask: Task<Void, Never>?
    private var liveObservationSuspendedUntilMs: Double = 0
    private var liveObservationLastAttemptMs: Double = 0
    private var liveObservationConsecutiveFailures: Int = 0
    private var liveObservationBackoffUntilMs: Double = 0
    private var liveObservationLastObservedFrame: LiveObservedFrameSignature?
    private var latestLiveObservation: LiveObservationSnapshot?
    private var liveObservationSentCount: Int = 0
    private var liveObservationCompletedCount: Int = 0

    // Confirmation state
    private var pendingConfirmation: PendingConfirmation?
    private var pendingConfirmationEpoch: UInt64?
    private var confirmationDecision: (id: String, approved: Bool)?
    private var confirmationContinuation: (id: String, continuation: CheckedContinuation<Bool, Never>)?

    // Latency & outcome metrics
    private var voiceToIntentSamples: [Double] = []
    private var intentToFirstActionSamples: [Double] = []
    private var actionToVerificationSamples: [Double] = []
    private var cancellationSamples: [Double] = []
    private var totalTurns: Int = 0
    private var succeededTurns: Int = 0
    private var cancelledTurns: Int = 0
    private var staleFrameRejections: Int = 0
    private var totalInputTokens: Int = 0
    private var totalOutputTokens: Int = 0

    public init(
        provider: any ModelProvider,
        screen: any ScreenCaptureProvider,
        desktop: any DesktopToolExecutor,
        memory: MemoryStore,
        safety: SafetyPolicy = SafetyPolicy(),
        speech: any SpeechOutputSink = NoopSpeechOutput(),
        config: TurnEngineConfig = TurnEngineConfig()
    ) {
        self.provider = provider
        self.screen = screen
        self.desktop = desktop
        self.memory = memory
        self.safety = safety
        self.speech = speech
        self.config = config
    }

    deinit {
        liveObservationPollTask?.cancel()
        liveObservationInFlightTask?.cancel()
    }

    public func addListener(_ listener: any TurnEventListener) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    public func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    public func setProvider(_ newProvider: any ModelProvider) {
        self.provider = newProvider
        self.providerGeneration &+= 1
        stopLiveObservation()
    }

    /// Starts cancellable background visual observation for eligible subscriptionCLI image-capable providers.
    public func startLiveObservation() {
        guard LiveObservationPolicy.isEligibleProvider(provider.capabilities) else {
            stopLiveObservation()
            return
        }
        guard !(liveObservationActive && liveObservationPollTask != nil) else {
            return
        }

        liveObservationActive = true
        liveObservationSentCount = 0
        liveObservationCompletedCount = 0
        liveObservationSessionGeneration &+= 1
        liveObservationConsecutiveFailures = 0
        liveObservationBackoffUntilMs = 0
        liveObservationLastObservedFrame = nil
        let sessionGeneration = liveObservationSessionGeneration

        liveObservationPollTask?.cancel()
        liveObservationPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let keepRunning = await self.liveObservationPollTick(sessionGeneration: sessionGeneration)
                if !keepRunning || Task.isCancelled { return }
                let sleepMs = await self.liveObservationPollSleepMs()
                do {
                    try await Task.sleep(nanoseconds: sleepMs * 1_000_000)
                } catch {
                    return
                }
            }
        }
    }

    /// Stops background visual observation immediately, canceling any in-flight request and discarding cached context.
    public func stopLiveObservation() {
        liveObservationActive = false
        liveObservationSessionGeneration &+= 1
        liveObservationRequestGeneration &+= 1
        liveObservationPollTask?.cancel()
        liveObservationPollTask = nil
        liveObservationInFlightTask?.cancel()
        liveObservationInFlightTask = nil
        latestLiveObservation = nil
        liveObservationLastObservedFrame = nil
        liveObservationConsecutiveFailures = 0
        liveObservationBackoffUntilMs = 0
        liveObservationSuspendedUntilMs = 0
        liveObservationLastAttemptMs = 0
    }

    /// Cancels only the active background observation request and delays background observation for a few seconds on speech start.
    public func pauseLiveObservationForSpeech() {
        cancelInFlightLiveObservation()
        let resumeAt = MonotonicClock.nowMs() + config.liveObservationSpeechPauseMs
        liveObservationSuspendedUntilMs = max(liveObservationSuspendedUntilMs, resumeAt)
    }

    /// Returns per-session background observation send and completion counts.
    public func liveObservationStats() -> (sent: Int, completed: Int) {
        (sent: liveObservationSentCount, completed: liveObservationCompletedCount)
    }

    public func currentProviderCapabilities() -> ProviderCapabilities {
        provider.capabilities
    }

    public func currentState() -> AssistantState {
        state
    }

    public func currentTaskRecord() -> TaskRecord? {
        currentTask
    }

    public func resumeLastTaskIfAvailable() async -> TaskRecord? {
        if let existing = currentTask { return existing }
        if let resumable = try? await memory.latestResumableTask() {
            currentTask = resumable
            return resumable
        }
        return nil
    }

    public func startNewTask(title: String) async throws -> TaskRecord {
        if let prev = currentTask {
            try? await memory.updateTask(id: prev.id, state: "paused")
        }
        let record = try await memory.createTask(title: title, state: "active")
        currentTask = record
        return record
    }

    public func recordVoiceToIntent(ms: Double, transcript: String) async {
        voiceToIntentSamples.append(ms)
        await emit(.finalTranscript(transcript, voiceToIntentMs: ms))
    }

    public func notifyPhysicalUserInput(isEscape: Bool = false) async {
        lastUserPhysicalInputMs = MonotonicClock.nowMs()
        if activeTurnTask != nil {
            await interrupt(reason: isEscape ? "Escape" : "Manual control")
        }
    }

    public func pause() async {
        paused = true
        cancelInFlightLiveObservation()
        await interrupt(reason: "Paused by user")
        await setState(.paused)
    }

    public func resumeFromPause() async {
        paused = false
        await setState(.idle)
    }

    public func respondToConfirmation(approved: Bool, id: String? = nil) async {
        guard let current = pendingConfirmation else { return }
        if let id, id != current.id { return }
        guard pendingConfirmationEpoch == activeEpoch, !paused else {
            cancelConfirmation(id: current.id)
            return
        }

        pendingConfirmation = nil
        pendingConfirmationEpoch = nil

        if let active = confirmationContinuation, active.id == current.id {
            confirmationContinuation = nil
            confirmationDecision = nil
            active.continuation.resume(returning: approved)
        } else {
            confirmationDecision = (id: current.id, approved: approved)
        }
    }

    private func cancelConfirmation(id: String) {
        if pendingConfirmation?.id == id {
            pendingConfirmation = nil
            pendingConfirmationEpoch = nil
        }
        if confirmationDecision?.id == id {
            confirmationDecision = nil
        }
        if let active = confirmationContinuation, active.id == id {
            confirmationContinuation = nil
            active.continuation.resume(returning: false)
        }
    }

    private func waitForConfirmation(pending: PendingConfirmation, epoch: UInt64) async -> Bool {
        if isCancelled(epoch: epoch) {
            cancelConfirmation(id: pending.id)
            return false
        }
        if let decision = confirmationDecision, decision.id == pending.id {
            confirmationDecision = nil
            return decision.approved
        }
        guard pendingConfirmation?.id == pending.id, pendingConfirmationEpoch == epoch else {
            return false
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if isCancelled(epoch: epoch) {
                    cancelConfirmation(id: pending.id)
                    cont.resume(returning: false)
                } else if let decision = confirmationDecision, decision.id == pending.id {
                    confirmationDecision = nil
                    cont.resume(returning: decision.approved)
                } else if pendingConfirmation?.id != pending.id || pendingConfirmationEpoch != epoch {
                    cont.resume(returning: false)
                } else {
                    self.confirmationContinuation = (id: pending.id, continuation: cont)
                }
            }
        } onCancel: {
            Task { await self.cancelConfirmation(id: pending.id) }
        }
    }

    /// Immediately cancels any running turn, releases held keys/mouse buttons, stops speech, and checkpoints state.
    @discardableResult
    public func interrupt(reason: String) async -> Double {
        let t0 = MonotonicClock.nowMs()
        activeEpoch &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        if let streamState = activeStreamState {
            activeStreamState = nil
            await streamState.cancelRunningAction()
        }
        cancelInFlightLiveObservation()

        pendingConfirmation = nil
        pendingConfirmationEpoch = nil
        confirmationDecision = nil
        if let active = confirmationContinuation {
            confirmationContinuation = nil
            active.continuation.resume(returning: false)
        }

        await speech.stopImmediately()
        await desktop.releaseAllHeldInputs()

        if let task = currentTask {
            try? await memory.updateTask(id: task.id, state: "interrupted", summary: "Interrupted: \(reason)")
            _ = try? await memory.upsertNote(
                scope: .task(task.id),
                key: "last_interruption",
                content: "Interrupted (\(reason)) at \(ISO8601DateFormatter().string(from: Date()))"
            )
        }

        let elapsed = MonotonicClock.nowMs() - t0
        cancellationSamples.append(elapsed)
        await emit(.interrupted(reason: reason, cancelLatencyMs: elapsed))
        if !paused {
            await setState(.idle)
        }
        return elapsed
    }

    /// Starts a new instruction turn, preempting (barge-in) any obsolete in-flight turn immediately.
    public func submitInstruction(
        _ instruction: String,
        voiceToIntentMs: Double? = nil
    ) async -> TurnResult {
        LatencyTrace.current?.mark(.turnStarted)
        paused = false
        cancelInFlightLiveObservation()
        foregroundTurnDepth += 1
        defer { foregroundTurnDepth = max(0, foregroundTurnDepth - 1) }
        if activeTurnTask != nil {
            _ = await interrupt(reason: "Preempted by new user instruction")
        }

        if let vMs = voiceToIntentMs {
            voiceToIntentSamples.append(vMs)
            await emit(.finalTranscript(instruction, voiceToIntentMs: vMs))
        }

        activeEpoch &+= 1
        let myEpoch = activeEpoch
        totalTurns += 1

        if Task.isCancelled {
            return TurnResult(turnID: UUID().uuidString, taskID: currentTask?.id ?? 0, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: [], stepsExecuted: 0)
        }
        let task = Task<TurnResult, Never> {
            await self.runTurnLoop(instruction: instruction, epoch: myEpoch)
        }
        activeTurnTask = task
        let result = await task.value
        if activeEpoch == myEpoch {
            activeTurnTask = nil
        }
        return result
    }

    public func metricsSnapshot() -> SessionMetricsSnapshot {
        SessionMetricsSnapshot(
            voiceToIntent: LatencySummary.compute(from: voiceToIntentSamples),
            intentToFirstAction: LatencySummary.compute(from: intentToFirstActionSamples),
            actionToVerification: LatencySummary.compute(from: actionToVerificationSamples),
            cancellation: LatencySummary.compute(from: cancellationSamples),
            totalTurns: totalTurns,
            succeededTurns: succeededTurns,
            cancelledTurns: cancelledTurns,
            staleFrameRejections: staleFrameRejections,
            totalInputTokens: totalInputTokens,
            totalOutputTokens: totalOutputTokens
        )
    }

    // MARK: - Core Observe -> Decide -> Fence -> Act -> Verify Loop

    private func isCancelled(epoch: UInt64) -> Bool {
        Task.isCancelled || paused || activeEpoch != epoch
    }

    private func runTurnLoop(instruction: String, epoch: UInt64) async -> TurnResult {
        let turnID = UUID().uuidString
        let turnStartMs = MonotonicClock.nowMs()
        let trace = LatencyTrace.current

        // Ensure an active task exists (resume or create)
        let taskRecord: TaskRecord
        if let existing = currentTask {
            taskRecord = existing
            try? await memory.updateTask(id: existing.id, state: "active")
        } else if let resumable = try? await memory.latestResumableTask(),
                  instruction.lowercased().contains("continu") || instruction.lowercased().contains("resum") || instruction.lowercased().contains("retom") {
            currentTask = resumable
            taskRecord = resumable
            try? await memory.updateTask(id: resumable.id, state: "active")
        } else {
            let shortTitle = String(instruction.prefix(64))
            taskRecord = (try? await memory.createTask(title: shortTitle, state: "active"))
                ?? TaskRecord(id: 1, title: shortTitle, state: "active", lastSummary: "", createdAt: Date(), updatedAt: Date())
            currentTask = taskRecord
        }

        try? await memory.appendHistory(taskID: taskRecord.id, role: "user", text: instruction)

        var allOutcomes: [ActionOutcome] = []
        var finalReply = ""
        var stepsExecuted = 0
        var recordedFirstAction = false
        var previousDisplayBounds: Rect2D?
        var completedMutations: Set<ActionFingerprint> = []
        var completedAppActivations: Set<String> = []
        var lastCompletedAppActivation: (appName: String, priorAppKey: String)?
        var lastRepeatableExecution: (fingerprint: ActionFingerprint, frame: FrameStateSnapshot, consecutiveCount: Int)?
        var consecutiveEmptySteps = 0
        var consecutiveDuplicateSteps = 0
        var totalDuplicateSteps = 0
        var step = -1
        var budgetedSteps = 0
        var waitingMs: Double = 0
        var waitBudgetExhausted = false
        var lastEmptyStepFrame: FrameStateSnapshot?

        while budgetedSteps < config.maxStepsPerTurn {
            step += 1
            let stepStartMs = MonotonicClock.nowMs()
            var stepWasWaiting = false
            defer {
                if stepWasWaiting {
                    waitingMs += MonotonicClock.nowMs() - stepStartMs
                } else {
                    budgetedSteps += 1
                }
            }
            if isCancelled(epoch: epoch) {
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }

            await setState(.thinking(label: step == 0 ? "Observing" : "Checking"))

            // 1. Perceive current screen
            let frame: ScreenFrame
            trace?.mark(.frameRequested)
            do {
                frame = try await acquireDecisionFrame(step: step)
                trace?.mark(.frameAcquired)
            } catch {
                if isCancelled(epoch: epoch) {
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                let msg = "Screen capture failed: \(error.localizedDescription)"
                await setState(.error(msg))
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: msg, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }
            if isCancelled(epoch: epoch) {
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }

            let displayChanged = previousDisplayBounds.map { $0 != frame.display.cgBounds } ?? false
            previousDisplayBounds = frame.display.cgBounds

            let recentHistory = (try? await memory.recentHistory(taskID: taskRecord.id, limit: 10)) ?? []
            let persistentMemoryContext = (try? await memory.renderContextBlock(forTaskID: taskRecord.id, queryHint: instruction)) ?? ""
            let liveContextBlock = (step == 0) ? liveObservationContextBlock(for: frame) : nil
            let memoryContext = LiveObservationPolicy.combineMemoryContext(
                memoryContext: persistentMemoryContext,
                liveObservationBlock: liveContextBlock
            )

            let context = TurnContext(
                turnID: turnID,
                taskID: taskRecord.id,
                taskTitle: taskRecord.title,
                userInstruction: instruction,
                frame: frame,
                recentHistory: recentHistory,
                memoryContext: memoryContext,
                previousOutcomes: allOutcomes,
                stepIndex: step,
                maxSteps: config.maxStepsPerTurn + (step - budgetedSteps),
                displayChangedSinceLastStep: displayChanged
            )

            guard !isCancelled(epoch: epoch) else {
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }
            // 2. Decide next step with active ModelProvider (with real-time incremental action & annotation streaming)
            let displays = await screen.currentDisplayTopology()
            let primaryHeight = displays.first(where: { $0.isPrimary })?.cgBounds.height ?? frame.display.cgBounds.height
            let mapper = CoordinateMapper(primaryDisplayHeight: primaryHeight)
            let currentFrameSnapshot = FrameStateSnapshot(frame: frame)
            let currentAppKey = Self.resolvedAppKey(for: frame)

            let streamState = StreamedStepState()
            if isCancelled(epoch: epoch) {
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }
            activeStreamState = streamState
            let mutationsSnapshot = completedMutations
            let activationsSnapshot = completedAppActivations
            let lastActivationSnapshot = lastCompletedAppActivation
            let lastRepeatableSnapshot = lastRepeatableExecution
            let decideStartMs = MonotonicClock.nowMs()
            trace?.mark(.modelCallStarted, at: decideStartMs)
            let decision: ModelDecision
            do {
                decision = try await provider.decideStreaming(context: context) { [weak self] chunk in
                    guard let self else { return }
                    await self.handleStreamedDecisionChunk(
                        chunk,
                        trace: trace,
                        userInstruction: instruction,
                        streamState: streamState,
                        epoch: epoch,
                        turnStartMs: turnStartMs,
                        frame: frame,
                        mapper: mapper,
                        currentFrameSnapshot: currentFrameSnapshot,
                        currentAppKey: currentAppKey,
                        completedMutations: mutationsSnapshot,
                        completedAppActivations: activationsSnapshot,
                        lastCompletedAppActivation: lastActivationSnapshot,
                        lastRepeatableExecution: lastRepeatableSnapshot
                    )
                }
            } catch {
                await streamState.cancelRunningAction()
                if isCancelled(epoch: epoch) {
                    await desktop.releaseAllHeldInputs()
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                let msg = (error as? UserFacingProviderError)?.errorDescription ?? "Model error: \(error.localizedDescription)"
                await setState(.error(msg))
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: msg, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }
            let decideMs = MonotonicClock.nowMs() - decideStartMs
            trace?.mark(.modelResponseComplete, at: decideStartMs + decideMs)
            if let trace, decision.actions.contains(where: { LatencyStage.tracks($0.kind) }) {
                trace.mark(.actionDecided, at: decideStartMs + decideMs)
            }

            if isCancelled(epoch: epoch) {
                await streamState.cancelRunningAction()
                await desktop.releaseAllHeldInputs()
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }

            if let usage = decision.usage {
                totalInputTokens += usage.inputTokens
                totalOutputTokens += usage.outputTokens
            }

            // A step that only waits on a long-running operation spends the wait budget instead of the step budget.
            let plannedActions = decision.actions.prefix { $0.kind != .finish }
            if !plannedActions.isEmpty && plannedActions.allSatisfy({ $0.kind == .wait }) {
                let remainingWaitMs = config.maxWaitPerTurnMs - waitingMs - (MonotonicClock.nowMs() - stepStartMs)
                if waitBudgetExhausted || remainingWaitMs < Double(Self.minimumWaitMs) {
                    if isCancelled(epoch: epoch) {
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    return await stillWaitingResult(turnID: turnID, taskID: taskRecord.id, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                stepWasWaiting = true
            }

            await emit(.modelDecision(decision, latencyMs: decideMs))
            stepsExecuted += 1

            // Apply task title and memory updates
            if let title = decision.taskTitle, !title.isEmpty {
                try? await memory.updateTask(id: taskRecord.id, title: title)
                if let updated = try? await memory.getTask(id: taskRecord.id) {
                    currentTask = updated
                }
            }
            for update in decision.memoryUpdates {
                let scope: MemoryScope
                switch update.scope.lowercased() {
                case "preference", "preferences": scope = .preference
                case "global", "permanent": scope = .global
                default: scope = .task(taskRecord.id)
                }
                _ = try? await memory.upsertNote(scope: scope, key: update.key, content: update.value)
            }

            // Show visual annotations if any were not already streamed live during token arrival.
            // Preserve the exact IDs of already-streamed annotations so OverlayWindows appends
            // only trailing strokes incrementally instead of wiping and restarting earlier strokes.
            let alreadyStreamedAnnotations = await streamState.emittedAnnotationsSnapshot()
            if !decision.annotations.isEmpty && alreadyStreamedAnnotations.count < decision.annotations.count {
                let merged = alreadyStreamedAnnotations + Array(decision.annotations.dropFirst(alreadyStreamedAnnotations.count))
                await emit(.annotationsUpdated(merged, display: frame.display, imageSize: (frame.imageWidth, frame.imageHeight)))
            }

            // Speak progressive reply immediately while preparing/acting (overlapping voice & action)
            if !decision.spokenReply.isEmpty {
                finalReply = decision.spokenReply
                try? await memory.appendHistory(taskID: taskRecord.id, role: "assistant", text: decision.spokenReply)
                await emit(.spokenOutput(decision.spokenReply))
                await speech.speak(decision.spokenReply)
                if isCancelled(epoch: epoch) {
                    await streamState.cancelRunningAction()
                    await desktop.releaseAllHeldInputs()
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
            }

            // Resolve any action already dispatched during live token streaming
            let streamedExecution = await streamState.awaitCompletedAction()
            if await streamState.didRecordFirstAction() {
                recordedFirstAction = true
            }

            let executableActions = decision.actions.filter { $0.kind != .finish }
            if executableActions.isEmpty {
                if (decision.done && !decision.needsVerification) || !decision.annotations.isEmpty {
                    try? await memory.updateTask(id: taskRecord.id, state: "completed", summary: finalReply)
                    succeededTurns += 1
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: true, cancelled: false, finalReply: finalReply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                if !decision.needsVerification {
                    let inconclusiveReply = !decision.spokenReply.isEmpty
                        ? decision.spokenReply
                        : "Could not verify the task in this turn."
                    try? await memory.updateTask(id: taskRecord.id, state: "active", summary: inconclusiveReply)
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: inconclusiveReply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                let screenProgressed = lastEmptyStepFrame.map {
                    !currentFrameSnapshot.isUnchanged(from: $0, maxHashDelta: config.maxPreActionHashDelta)
                } ?? false
                lastEmptyStepFrame = currentFrameSnapshot
                if screenProgressed {
                    if waitBudgetExhausted || waitingMs >= config.maxWaitPerTurnMs {
                        if isCancelled(epoch: epoch) {
                            cancelledTurns += 1
                            return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                        }
                        return await stillWaitingResult(turnID: turnID, taskID: taskRecord.id, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    stepWasWaiting = true
                    consecutiveEmptySteps = 0
                }
                consecutiveEmptySteps += 1
                let stepBudgetExhausted = !stepWasWaiting && budgetedSteps + 1 >= config.maxStepsPerTurn
                if consecutiveEmptySteps >= Self.maxConsecutiveEmptySteps || stepBudgetExhausted {
                    let fallback = stepBudgetExhausted && consecutiveEmptySteps < Self.maxConsecutiveEmptySteps
                        ? Self.stepLimitReply
                        : "Could not verify the task in this turn."
                    let inconclusiveReply = !decision.spokenReply.isEmpty ? decision.spokenReply : fallback
                    try? await memory.updateTask(id: taskRecord.id, state: "active", summary: inconclusiveReply)
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: inconclusiveReply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                let reobserveDelayMs = stepWasWaiting
                    ? min(max(config.verificationSettleMs, config.progressPollMs), UInt64(max(0, config.maxWaitPerTurnMs - waitingMs - (MonotonicClock.nowMs() - stepStartMs))))
                    : config.verificationSettleMs
                if reobserveDelayMs > 0 {
                    await setState(.verifying)
                    try? await Task.sleep(nanoseconds: reobserveDelayMs * 1_000_000)
                    if isCancelled(epoch: epoch) {
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                }
                continue
            }

            // 3. Execute planned actions with FrameFence + SafetyPolicy + User Quiet Period
            var needsReobserveDueToStale = false
            var needsReplanAfterAction = false
            var blockedDuplicateAction = false
            var executedMutatingAction = false
            var executedAnyStepAction = false
            var lastExecutedKindInStep: DesktopActionKind? = nil
            var waitBudgetSpentInStep = false
            var stepInlineAnnotations: [ScreenAnnotation] = alreadyStreamedAnnotations.isEmpty ? decision.annotations : alreadyStreamedAnnotations

            for (actionIndex, action) in decision.actions.enumerated() {
                if isCancelled(epoch: epoch) {
                    await desktop.releaseAllHeldInputs()
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }

                if action.kind == .finish {
                    break
                }

                // If this action was already dispatched & executed while tokens were streaming, reconcile its outcome cleanly
                if let streamed = streamedExecution, streamed.index == actionIndex {
                    let outcome = streamed.outcome
                    let fingerprint = ActionFingerprint(action: action, frame: frame)
                    allOutcomes.append(outcome)
                    await emit(.actionCompleted(outcome))
                    if outcome.cancelled {
                        await desktop.releaseAllHeldInputs()
                        cancelledTurns += 1
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    if outcome.skippedDueToStaleFrame {
                        needsReobserveDueToStale = true
                        break
                    }
                    if !outcome.succeeded {
                        await desktop.releaseAllHeldInputs()
                        if [.openApp, .focusApp, .move, .scroll].contains(action.kind) || outcome.safeToReplan, budgetedSteps + 1 < config.maxStepsPerTurn {
                            needsReplanAfterAction = true
                            break
                        }
                        try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Action failed: \(outcome.detail)")
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Could not complete the action. Check window focus and permissions.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    executedMutatingAction = true
                    executedAnyStepAction = true
                    lastExecutedKindInStep = action.kind
                    latestLiveObservation = nil
                    liveObservationLastObservedFrame = nil
                    if action.kind == .openApp || action.kind == .focusApp {
                        if let normalizedApp = fingerprint.appName, !normalizedApp.isEmpty {
                            completedAppActivations.insert(normalizedApp)
                            lastCompletedAppActivation = (appName: normalizedApp, priorAppKey: currentAppKey)
                        }
                    } else if action.kind == .wait {
                        // Waiting leaves the repeat bookkeeping of the surrounding actions untouched.
                    } else if Self.isRepeatableAction(action) {
                        if let prev = lastRepeatableExecution, prev.fingerprint == fingerprint {
                            lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: prev.consecutiveCount + 1)
                        } else {
                            lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: 1)
                        }
                    } else {
                        completedMutations.insert(fingerprint)
                    }
                    continue
                }

                var action = action
                if stepWasWaiting && action.kind == .wait {
                    let remainingMs = config.maxWaitPerTurnMs - waitingMs - (MonotonicClock.nowMs() - stepStartMs)
                    if waitBudgetSpentInStep || remainingMs < Double(Self.minimumWaitMs) {
                        waitBudgetSpentInStep = true
                        waitBudgetExhausted = true
                        break
                    }
                    let requestedMs = min(max(action.durationMs ?? 250, Self.minimumWaitMs), Self.maximumWaitMs)
                    if Double(requestedMs) >= remainingMs {
                        action = DesktopAction(id: action.id, kind: .wait, durationMs: Int(remainingMs), reason: action.reason)
                        waitBudgetSpentInStep = true
                        waitBudgetExhausted = true
                    }
                }

                // Prevent replaying already-completed mutations or spinning on unchanged screens
                let fingerprint = ActionFingerprint(action: action, frame: frame)
                if let duplicateDetail = Self.duplicateSkipReason(
                    action: action,
                    fingerprint: fingerprint,
                    frame: frame,
                    currentFrameSnapshot: currentFrameSnapshot,
                    currentAppKey: currentAppKey,
                    completedMutations: completedMutations,
                    completedAppActivations: completedAppActivations,
                    lastCompletedAppActivation: lastCompletedAppActivation,
                    lastRepeatableExecution: lastRepeatableExecution,
                    maxPreActionHashDelta: config.maxPreActionHashDelta
                ) {
                    allOutcomes.append(ActionOutcome(
                        actionID: action.id,
                        kind: action.kind,
                        succeeded: false,
                        detail: duplicateDetail,
                        durationMs: 0
                    ))
                    blockedDuplicateAction = true
                    break
                }

                if action.kind == .annotate, let ann = action.annotation {
                    stepInlineAnnotations.append(ann)
                    await emit(.annotationsUpdated(stepInlineAnnotations, display: frame.display, imageSize: (frame.imageWidth, frame.imageHeight)))
                    allOutcomes.append(ActionOutcome(actionID: action.id, kind: .annotate, succeeded: true, detail: "Displayed annotation", durationMs: 0))
                    executedAnyStepAction = true
                    if let prev = lastRepeatableExecution, prev.fingerprint == fingerprint {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: prev.consecutiveCount + 1)
                    } else {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: 1)
                    }
                    continue
                }

                if action.kind == .clearAnnotations {
                    stepInlineAnnotations.removeAll()
                    await emit(.annotationsUpdated([], display: frame.display, imageSize: (frame.imageWidth, frame.imageHeight)))
                    allOutcomes.append(ActionOutcome(actionID: action.id, kind: .clearAnnotations, succeeded: true, detail: "Cleared annotations", durationMs: 0))
                    executedAnyStepAction = true
                    if let prev = lastRepeatableExecution, prev.fingerprint == fingerprint {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: prev.consecutiveCount + 1)
                    } else {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: 1)
                    }
                    continue
                }

                // Respect user physical input quiet period before pointer/keyboard writes
                let sincePhysicalMs = MonotonicClock.nowMs() - lastUserPhysicalInputMs
                if action.kind != .wait && lastUserPhysicalInputMs > 0 && sincePhysicalMs < config.userInterventionQuietMs {
                    let waitMs = UInt64(max(0, config.userInterventionQuietMs - sincePhysicalMs))
                    try? await Task.sleep(nanoseconds: waitMs * 1_000_000)
                    if isCancelled(epoch: epoch) {
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                }

                // FrameFence check for coordinate-dependent actions.
                // Consecutive canvas strokes (`drawPath` -> `drawPath`) intentionally modify canvas pixels
                // with our own ink, so we still verify app identity and cancellation while skipping the
                // pixel-hash diff check between strokes in the same drawing sequence.
                let isCoordinateAction: Bool = [.click, .doubleClick, .rightClick, .drag, .drawPath, .move, .scroll].contains(action.kind)
                let isConsecutiveCanvasStroke = (action.kind == .drawPath && lastExecutedKindInStep == .drawPath)
                if isConsecutiveCanvasStroke {
                    if let latest = try? await screen.latestFrame(),
                       !frame.frontmostBundleID.isEmpty,
                       !latest.frontmostBundleID.isEmpty,
                       latest.frontmostBundleID != frame.frontmostBundleID {
                        staleFrameRejections += 1
                        await emit(.staleFrameDetected(expectedSeq: frame.sequence, actualSeq: latest.sequence, reason: "Frontmost app changed during drawing"))
                        allOutcomes.append(ActionOutcome(
                            actionID: action.id,
                            kind: action.kind,
                            succeeded: false,
                            detail: "Skipped stale stroke: frontmost app changed",
                            durationMs: 0,
                            skippedDueToStaleFrame: true
                        ))
                        needsReobserveDueToStale = true
                        break
                    }
                } else if isCoordinateAction || [.pressKey, .typeText].contains(action.kind) {
                    let fence = await checkFrameStaleness(decisionFrame: frame)
                    if isCancelled(epoch: epoch) {
                        await desktop.releaseAllHeldInputs()
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    switch fence {
                    case .valid:
                        break
                    case .reobserve(let reason, let actualSeq):
                        staleFrameRejections += 1
                        await emit(.staleFrameDetected(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason))
                        allOutcomes.append(ActionOutcome(
                            actionID: action.id,
                            kind: action.kind,
                            succeeded: false,
                            detail: "Skipped stale action: \(reason)",
                            durationMs: 0,
                            skippedDueToStaleFrame: true
                        ))
                        needsReobserveDueToStale = true
                        break
                    case .reject(let reason, let actualSeq):
                        staleFrameRejections += 1
                        await emit(.staleFrameDetected(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason))
                        allOutcomes.append(ActionOutcome(
                            actionID: action.id,
                            kind: action.kind,
                            succeeded: false,
                            detail: "Rejected expired frame: \(reason)",
                            durationMs: 0,
                            skippedDueToStaleFrame: true
                        ))
                        await desktop.releaseAllHeldInputs()
                        try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Screen capture expired before acting.")
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Screen capture expired before acting.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    if needsReobserveDueToStale {
                        break
                    }
                }

                if isCancelled(epoch: epoch) {
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }

                // SafetyPolicy check
                let assessment = safety.assess(
                    action: action,
                    targetApp: frame.frontmostApp,
                    bundleID: frame.frontmostBundleID,
                    userInstruction: instruction,
                    windowTitle: frame.windowTitle
                )
                if assessment.tier == .forbidden {
                    let outcome = ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Blocked: \(assessment.reason)", durationMs: 0)
                    allOutcomes.append(outcome)
                    await emit(.actionCompleted(outcome))
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Controlling this app is not allowed.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }

                var didWaitForConfirmation = false
                if assessment.tier == .consequential && safety.requireConfirmationForConsequential {
                    didWaitForConfirmation = true
                    let pending = PendingConfirmation(action: action, riskReason: assessment.reason, targetApp: frame.frontmostApp)
                    pendingConfirmation = pending
                    pendingConfirmationEpoch = epoch
                    confirmationDecision = nil
                    await setState(.awaitingConfirmation(pending))
                    await emit(.confirmationRequired(pending))

                    let approved = await waitForConfirmation(pending: pending, epoch: epoch)
                    cancelConfirmation(id: pending.id)
                    if isCancelled(epoch: epoch) {
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    if !approved {
                        let outcome = ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Denied by user", durationMs: 0)
                        allOutcomes.append(outcome)
                        await emit(.actionCompleted(outcome))
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Action denied.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                }

                // Compute screen point for virtual cursor preview (always provide a sensible anchor for visibility)
                var screenPoint: Point2D?
                if let anchor = action.primaryPoint {
                    screenPoint = mapper.imagePixelToCGScreenPoint(
                        pixel: anchor,
                        imageWidth: frame.imageWidth,
                        imageHeight: frame.imageHeight,
                        display: frame.display
                    )
                } else if [.openApp, .focusApp, .scroll, .typeText, .pressKey].contains(action.kind) {
                    screenPoint = Point2D(
                        x: frame.display.cgBounds.x + frame.display.cgBounds.width * 0.5,
                        y: frame.display.cgBounds.y + frame.display.cgBounds.height * 0.45
                    )
                }

                if !recordedFirstAction {
                    recordedFirstAction = true
                    intentToFirstActionSamples.append(MonotonicClock.nowMs() - turnStartMs)
                }

                if LatencyStage.tracks(action.kind) { trace?.mark(.actionStarted) }
                await setState(.acting(label: action.reason.isEmpty ? decision.statusLabel : action.reason))
                await emit(.actionStarted(action, screenPoint: screenPoint))

                // Allow the non-key overlay to arrive and revalidate frame after animation or approval.
                var preparationFailure: Error?
                var preparationCancelled = false
                if isCoordinateAction, !isConsecutiveCanvasStroke, action.primaryPoint != nil, screenPoint != nil {
                    do {
                        let glided = try await desktop.preparePointer(for: action, frame: frame, mapper: mapper)
                        if !glided {
                            try? await Task.sleep(for: .milliseconds(Self.preDispatchDwellMs))
                        }
                    } catch is CancellationError {
                        preparationCancelled = true
                    } catch {
                        preparationFailure = error
                    }
                }
                if isCancelled(epoch: epoch) {
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                if preparationCancelled {
                    // Cancelled by the executor while this turn is still current: clean up here,
                    // since no interruption will. A superseded turn leaves cleanup to `interrupt`.
                    await desktop.releaseAllHeldInputs()
                    await setState(.idle)
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                if !isConsecutiveCanvasStroke && (isCoordinateAction || didWaitForConfirmation || assessment.tier == .consequential) {
                    let fence = await checkFrameStaleness(decisionFrame: frame)
                    if isCancelled(epoch: epoch) {
                        await desktop.releaseAllHeldInputs()
                        cancelledTurns += 1
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    switch fence {
                    case .valid:
                        break
                    case .reobserve(let reason, let actualSeq):
                        staleFrameRejections += 1
                        await emit(.staleFrameDetected(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason))
                        allOutcomes.append(ActionOutcome(
                            actionID: action.id,
                            kind: action.kind,
                            succeeded: false,
                            detail: "Skipped stale action: \(reason)",
                            durationMs: 0,
                            skippedDueToStaleFrame: true
                        ))
                        needsReobserveDueToStale = true
                        break
                    case .reject(let reason, let actualSeq):
                        staleFrameRejections += 1
                        await emit(.staleFrameDetected(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason))
                        allOutcomes.append(ActionOutcome(
                            actionID: action.id,
                            kind: action.kind,
                            succeeded: false,
                            detail: "Rejected expired frame: \(reason)",
                            durationMs: 0,
                            skippedDueToStaleFrame: true
                        ))
                        await desktop.releaseAllHeldInputs()
                        try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Screen capture expired before acting.")
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Screen capture expired before acting.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    if needsReobserveDueToStale {
                        break
                    }
                }
                if isCancelled(epoch: epoch) {
                    cancelledTurns += 1
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                let actionStartMs = MonotonicClock.nowMs()
                let outcome: ActionOutcome
                do {
                    if let preparationFailure { throw preparationFailure }
                    outcome = try await desktop.execute(action: action, frame: frame, mapper: mapper)
                } catch {
                    outcome = ActionOutcome(
                        actionID: action.id,
                        kind: action.kind,
                        succeeded: false,
                        detail: error.localizedDescription,
                        durationMs: MonotonicClock.nowMs() - actionStartMs
                    )
                }
                if isCancelled(epoch: epoch) { break }
                if outcome.succeeded, LatencyStage.tracks(action.kind) { trace?.mark(.actionConfirmed) }
                allOutcomes.append(outcome)
                await emit(.actionCompleted(outcome))
                if outcome.cancelled {
                    await desktop.releaseAllHeldInputs()
                    cancelledTurns += 1
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                if !outcome.succeeded {
                    await desktop.releaseAllHeldInputs()
                    // For openApp/focusApp and safe non-mutating move/scroll failures, let the model see the exact error and recover
                    // instead of hard-aborting; clicks and mutating inputs still fail-stop immediately to prevent duplicate clicks.
                    // An executor marks other failures safeToReplan only when it knows nothing changed (for example a refused file drop).
                    if [.openApp, .focusApp, .move, .scroll].contains(action.kind) || outcome.safeToReplan, budgetedSteps + 1 < config.maxStepsPerTurn {
                        needsReplanAfterAction = true
                        break
                    }
                    try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Action failed: \(outcome.detail)")
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Could not complete the action. Check window focus and permissions.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                executedMutatingAction = true
                executedAnyStepAction = true
                lastExecutedKindInStep = action.kind
                latestLiveObservation = nil
                liveObservationLastObservedFrame = nil

                if action.kind == .openApp || action.kind == .focusApp {
                    if let normalizedApp = fingerprint.appName, !normalizedApp.isEmpty {
                        completedAppActivations.insert(normalizedApp)
                        lastCompletedAppActivation = (appName: normalizedApp, priorAppKey: currentAppKey)
                    }
                    lastRepeatableExecution = nil
                } else if action.kind == .wait {
                    // Waiting leaves the repeat bookkeeping of the surrounding actions untouched.
                } else if Self.isRepeatableAction(action) {
                    if let prev = lastRepeatableExecution, prev.fingerprint == fingerprint {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: prev.consecutiveCount + 1)
                    } else {
                        lastRepeatableExecution = (fingerprint: fingerprint, frame: currentFrameSnapshot, consecutiveCount: 1)
                    }
                } else {
                    completedMutations.insert(fingerprint)
                    lastRepeatableExecution = nil
                }

                // Any action that can change focus or UI invalidates following dependent input and forces a fresh observation,
                // except consecutive `drawPath` strokes on the same canvas so multi-stroke sketches finish fluidly in one turn.
                let nextIsConsecutiveDraw = (action.kind == .drawPath && actionIndex + 1 < decision.actions.count && decision.actions[actionIndex + 1].kind == .drawPath)
                if Self.changesFocusOrUI(action.kind), !nextIsConsecutiveDraw, actionIndex + 1 < decision.actions.count {
                    let dependentRemaining = decision.actions[(actionIndex + 1)...].filter { Self.isDependentInputAction($0.kind) }
                    if !dependentRemaining.isEmpty {
                        for deferred in dependentRemaining {
                            allOutcomes.append(ActionOutcome(
                                actionID: deferred.id,
                                kind: deferred.kind,
                                succeeded: false,
                                detail: "Deferred pending fresh observation after \(action.kind.rawValue)",
                                durationMs: 0,
                                skippedDueToStaleFrame: true
                            ))
                        }
                        needsReplanAfterAction = true
                        break
                    }
                }
            }

            if isCancelled(epoch: epoch) {
                await desktop.releaseAllHeldInputs()
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }

            // 4. Post-action observation & verification
            if executedMutatingAction {
                await setState(.verifying)
                let verifyStartMs = MonotonicClock.nowMs()
                let settleMs = stepWasWaiting
                    ? min(config.verificationSettleMs, UInt64(max(0, config.maxWaitPerTurnMs - waitingMs - (verifyStartMs - stepStartMs))))
                    : config.verificationSettleMs
                if settleMs > 0 {
                    try? await Task.sleep(nanoseconds: settleMs * 1_000_000)
                }
                if !isCancelled(epoch: epoch) {
                    guard (try? await screen.captureFreshFrame()) != nil else {
                        if isCancelled(epoch: epoch) {
                            cancelledTurns += 1
                            return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                        }
                        try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Could not verify the result.")
                        await setState(.idle)
                        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: "Could not verify the result.", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                    }
                    actionToVerificationSamples.append(MonotonicClock.nowMs() - verifyStartMs)
                }
            }

            if isCancelled(epoch: epoch) {
                cancelledTurns += 1
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: true, finalReply: "Cancelled", outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }

            if blockedDuplicateAction {
                consecutiveDuplicateSteps += 1
                totalDuplicateSteps += 1
                let duplicateBoundReached = consecutiveDuplicateSteps >= Self.maxConsecutiveDuplicateSteps
                    || totalDuplicateSteps >= Self.maxTotalDuplicateSteps
                if duplicateBoundReached || budgetedSteps + 1 >= config.maxStepsPerTurn {
                    let reply = duplicateBoundReached ? "Could not verify the task in this turn." : Self.stepLimitReply
                    try? await memory.updateTask(id: taskRecord.id, state: "active", summary: reply)
                    await setState(.idle)
                    return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: reply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
                }
                continue
            }

            if executedAnyStepAction {
                consecutiveEmptySteps = 0
                consecutiveDuplicateSteps = 0
                lastEmptyStepFrame = nil
            }

            let stepCompletedCleanly = !needsReobserveDueToStale && !needsReplanAfterAction
            if decision.done && !decision.needsVerification && stepCompletedCleanly && !waitBudgetSpentInStep {
                try? await memory.updateTask(id: taskRecord.id, state: "completed", summary: finalReply)
                succeededTurns += 1
                await setState(.idle)
                return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: true, cancelled: false, finalReply: finalReply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
            }
        }

        try? await memory.updateTask(id: taskRecord.id, state: "active", summary: "Reached step limit: \(finalReply)")
        await setState(.idle)
        return TurnResult(turnID: turnID, taskID: taskRecord.id, succeeded: false, cancelled: false, finalReply: Self.stepLimitReply, outcomes: allOutcomes, stepsExecuted: stepsExecuted)
    }

    /// Reply when a long-running operation outlasts `maxWaitPerTurnMs`; the task stays active so the next instruction resumes it.
    public static let stillWaitingReply = "Still waiting for the task to finish. Say \"continue\" to keep checking."
    /// Reply when the task needs more than `maxStepsPerTurn` actions; the task stays active so the next instruction resumes it.
    public static let stepLimitReply = "Reached the step limit before finishing. Say \"continue\" to keep going."

    private func stillWaitingResult(turnID: String, taskID: Int64, outcomes: [ActionOutcome], stepsExecuted: Int) async -> TurnResult {
        try? await memory.updateTask(id: taskID, state: "active", summary: Self.stillWaitingReply)
        await setState(.idle)
        return TurnResult(turnID: turnID, taskID: taskID, succeeded: false, cancelled: false, finalReply: Self.stillWaitingReply, outcomes: outcomes, stepsExecuted: stepsExecuted)
    }

    /// Wait range the desktop executor honours; requests outside it are clamped by `InputController`.
    private static let minimumWaitMs = 10
    private static let maximumWaitMs = 5_000
    private static let maxConsecutiveEmptySteps = 2
    /// Speculative-action slot of the step being decided, cancelled directly on interruption.
    private var activeStreamState: StreamedStepState?
    /// Dwell before revalidating a coordinate action when the executor does not glide the pointer.
    private static let preDispatchDwellMs = 215
    private static let maxConsecutiveDuplicateSteps = 2
    private static let maxTotalDuplicateSteps = 2
    private static let maxConsecutiveRepeatableActions = 3

    private static let repeatableNavigationKeys: Set<String> = [
        "up", "down", "left", "right",
        "uparrow", "downarrow", "leftarrow", "rightarrow",
        "tab", "pageup", "pagedown", "home", "end"
    ]

    private static func changesFocusOrUI(_ kind: DesktopActionKind) -> Bool {
        switch kind {
        case .openApp, .focusApp, .click, .doubleClick, .rightClick, .move, .drag, .drawPath, .scroll, .typeText, .pressKey, .wait:
            return true
        case .annotate, .clearAnnotations, .systemNotify, .finish:
            return false
        }
    }

    private static func isDependentInputAction(_ kind: DesktopActionKind) -> Bool {
        switch kind {
        case .click, .doubleClick, .rightClick, .move, .drag, .drawPath, .scroll, .typeText, .pressKey, .openApp, .focusApp:
            return true
        case .wait, .annotate, .clearAnnotations, .systemNotify, .finish:
            return false
        }
    }

    private static func isRepeatableAction(_ action: DesktopAction) -> Bool {
        switch action.kind {
        case .scroll, .move, .wait, .annotate, .clearAnnotations, .systemNotify:
            return true
        case .pressKey:
            let modifiers = (action.modifiers ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let key = (action.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return modifiers.isEmpty && repeatableNavigationKeys.contains(key)
        case .click, .doubleClick, .rightClick, .drag, .drawPath, .typeText, .openApp, .focusApp, .finish:
            return false
        }
    }

    private static func resolvedAppKey(for frame: ScreenFrame) -> String {
        let bundle = frame.frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bundle.isEmpty {
            return bundle
        }
        return frame.frontmostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func frameMatchesApp(_ frame: ScreenFrame, normalizedAppName: String) -> Bool {
        guard !normalizedAppName.isEmpty else { return false }
        let frontApp = frame.frontmostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !frontApp.isEmpty && (frontApp == normalizedAppName || frontApp.contains(normalizedAppName) || normalizedAppName.contains(frontApp)) {
            return true
        }
        let frontBundle = frame.frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let bundleSuffix = frontBundle.split(separator: ".").last, String(bundleSuffix) == normalizedAppName {
            return true
        }
        return false
    }

    private static func duplicateSkipReason(
        action: DesktopAction,
        fingerprint: ActionFingerprint,
        frame: ScreenFrame,
        currentFrameSnapshot: FrameStateSnapshot,
        currentAppKey: String,
        completedMutations: Set<ActionFingerprint>,
        completedAppActivations: Set<String>,
        lastCompletedAppActivation: (appName: String, priorAppKey: String)?,
        lastRepeatableExecution: (fingerprint: ActionFingerprint, frame: FrameStateSnapshot, consecutiveCount: Int)?,
        maxPreActionHashDelta: Int
    ) -> String? {
        if action.kind == .wait {
            return nil
        }
        if action.kind == .openApp || action.kind == .focusApp {
            let normalizedApp = fingerprint.appName ?? ""
            guard !normalizedApp.isEmpty else { return nil }
            let alreadyFrontmost = frameMatchesApp(frame, normalizedAppName: normalizedApp)
            if completedAppActivations.contains(normalizedApp) && alreadyFrontmost {
                return "Skipped already-completed app switch: \(action.appName ?? normalizedApp)"
            }
            if let lastApp = lastCompletedAppActivation,
               lastApp.appName == normalizedApp,
               alreadyFrontmost || currentAppKey == lastApp.priorAppKey {
                return "Skipped already-completed app switch: \(action.appName ?? normalizedApp)"
            }
            return nil
        }

        if isRepeatableAction(action) {
            guard let prev = lastRepeatableExecution, prev.fingerprint == fingerprint else {
                return nil
            }
            if currentFrameSnapshot.isUnchanged(from: prev.frame, maxHashDelta: maxPreActionHashDelta) {
                return "Skipped repeated \(action.kind.rawValue) on unchanged screen"
            }
            if prev.consecutiveCount >= maxConsecutiveRepeatableActions {
                return "Skipped repeated \(action.kind.rawValue) after reaching repeat bound"
            }
            return nil
        }

        if completedMutations.contains(fingerprint) {
            return "Skipped already-completed action: \(action.kind.rawValue)"
        }
        return nil
    }

    private struct ActionFingerprint: Hashable {
        let kind: DesktopActionKind
        let targetAppKey: String
        let x: Int?
        let y: Int?
        let toX: Int?
        let toY: Int?
        let deltaX: Int?
        let deltaY: Int?
        let text: String?
        let key: String?
        let modifiers: [String]
        let appName: String?
        let durationMs: Int?
        let annotationSummary: String?

        init(action: DesktopAction, frame: ScreenFrame) {
            let appKey = TurnEngine.resolvedAppKey(for: frame)

            switch action.kind {
            case .openApp, .focusApp:
                self.kind = .openApp
                self.targetAppKey = ""
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = action.appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                self.durationMs = nil
                self.annotationSummary = nil

            case .click, .doubleClick, .rightClick, .move:
                self.kind = action.kind
                self.targetAppKey = appKey
                self.x = action.x.map { Int($0.rounded()) }
                self.y = action.y.map { Int($0.rounded()) }
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .drag, .drawPath:
                self.kind = action.kind
                self.targetAppKey = appKey
                let strokes = action.resolvedStrokes
                let firstPt = strokes.first?.first
                let lastPt = strokes.last?.last
                self.x = (action.x ?? firstPt?.x).map { Int($0.rounded()) }
                self.y = (action.y ?? firstPt?.y).map { Int($0.rounded()) }
                self.toX = (action.toX ?? lastPt?.x).map { Int($0.rounded()) }
                self.toY = (action.toY ?? lastPt?.y).map { Int($0.rounded()) }
                self.deltaX = strokes.isEmpty ? nil : strokes.count
                self.deltaY = strokes.isEmpty ? nil : strokes.reduce(0) { $0 + $1.count }
                if action.isFileDrop {
                    self.text = "files:" + FileDrop.canonicalPaths(action.filePaths ?? []).joined(separator: "\n")
                } else if strokes.count > 1 || (strokes.first?.count ?? 0) > 2 {
                    self.text = strokes.map { stroke in
                        let mid = stroke[stroke.count / 2]
                        return "\(stroke.count):\(Int(mid.x.rounded())),\(Int(mid.y.rounded()))"
                    }.joined(separator: ";")
                } else {
                    self.text = nil
                }
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .scroll:
                self.kind = .scroll
                self.targetAppKey = appKey
                self.x = action.x.map { Int($0.rounded()) }
                self.y = action.y.map { Int($0.rounded()) }
                self.toX = nil
                self.toY = nil
                self.deltaX = action.deltaX.map { Int($0.rounded()) }
                self.deltaY = action.deltaY.map { Int($0.rounded()) }
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .typeText:
                self.kind = .typeText
                self.targetAppKey = appKey
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = action.text
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .pressKey:
                self.kind = .pressKey
                self.targetAppKey = appKey
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = action.key?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                self.modifiers = (action.modifiers ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
                    .sorted()
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .wait:
                self.kind = .wait
                self.targetAppKey = appKey
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = action.durationMs
                self.annotationSummary = nil

            case .annotate:
                self.kind = .annotate
                self.targetAppKey = appKey
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                if let ann = action.annotation {
                    let pt = ann.point.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" } ?? ""
                    let toPt = ann.toPoint.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" } ?? ""
                    let rect = ann.rect.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded())),\(Int($0.width.rounded())),\(Int($0.height.rounded()))" } ?? ""
                    let pts: String = {
                        let lists: [[Point2D]] = ann.strokes ?? (ann.points.map { [$0] } ?? [])
                        guard !lists.isEmpty else { return "" }
                        return lists.map { stroke in
                            let first = stroke.first.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" } ?? ""
                            let mid = stroke.isEmpty ? "" : "\(Int(stroke[stroke.count / 2].x.rounded())),\(Int(stroke[stroke.count / 2].y.rounded()))"
                            let last = stroke.last.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" } ?? ""
                            return "\(stroke.count):\(first)-\(mid)-\(last)"
                        }.joined(separator: ";")
                    }()
                    self.annotationSummary = "\(ann.kind.rawValue)|\(ann.label ?? "")|\(pt)|\(toPt)|\(rect)|\(pts)"
                } else {
                    self.annotationSummary = nil
                }

            case .clearAnnotations, .finish:
                self.kind = action.kind
                self.targetAppKey = ""
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = nil
                self.key = nil
                self.modifiers = []
                self.appName = nil
                self.durationMs = nil
                self.annotationSummary = nil

            case .systemNotify:
                self.kind = .systemNotify
                self.targetAppKey = ""
                self.x = nil
                self.y = nil
                self.toX = nil
                self.toY = nil
                self.deltaX = nil
                self.deltaY = nil
                self.text = action.text ?? action.reason
                self.key = nil
                self.modifiers = []
                self.appName = action.appName
                self.durationMs = nil
                self.annotationSummary = nil
            }
        }
    }

    private struct FrameStateSnapshot: Equatable {
        let display: DisplayDescriptor
        let imageWidth: Int
        let imageHeight: Int
        let frontmostApp: String
        let frontmostBundleID: String
        let windowTitle: String
        let axSummary: String
        let perceptualHash: UInt64

        init(frame: ScreenFrame) {
            self.display = frame.display
            self.imageWidth = frame.imageWidth
            self.imageHeight = frame.imageHeight
            self.frontmostApp = frame.frontmostApp
            self.frontmostBundleID = frame.frontmostBundleID
            self.windowTitle = frame.windowTitle
            self.axSummary = frame.axSummary
            self.perceptualHash = frame.perceptualHash
        }

        func isUnchanged(from other: FrameStateSnapshot, maxHashDelta: Int) -> Bool {
            display == other.display
                && imageWidth == other.imageWidth
                && imageHeight == other.imageHeight
                && frontmostApp == other.frontmostApp
                && frontmostBundleID == other.frontmostBundleID
                && windowTitle == other.windowTitle
                && axSummary == other.axSummary
                && FrameHash.hammingDistance(perceptualHash, other.perceptualHash) <= maxHashDelta
        }
    }

    private enum FrameFenceDecision {
        case valid
        case reobserve(reason: String, actualSeq: UInt64)
        case reject(reason: String, actualSeq: UInt64)
    }

    private func acquireDecisionFrame(step: Int) async throws -> ScreenFrame {
        if step == 0,
           let candidate = try? await screen.latestFrame() {
            let ageMs = MonotonicClock.nowMs() - candidate.monotonicMs
            if ageMs >= 0 && ageMs < config.initialLatestFrameMaxAgeMs {
                return candidate
            }
        }
        try Task.checkCancellation()
        return try await screen.captureFreshFrame()
    }

    private func checkFrameStaleness(decisionFrame: ScreenFrame) async -> FrameFenceDecision {
        let nowMs = MonotonicClock.nowMs()
        let ageMs = nowMs - decisionFrame.monotonicMs
        let revalidationLimitMs = max(config.maxFrameAgeMs, config.maxRevalidatedFrameAgeMs)

        if ageMs > revalidationLimitMs {
            return .reject(
                reason: "Frame #\(decisionFrame.sequence) expired (\(Int(ageMs)) ms > \(Int(revalidationLimitMs)) ms limit)",
                actualSeq: decisionFrame.sequence
            )
        }

        guard let latest = try? await screen.captureFreshFrame() else {
            return .reobserve(reason: "No recent screen capture available", actualSeq: decisionFrame.sequence)
        }

        if ageMs > config.maxFrameAgeMs {
            let latestAgeMs = MonotonicClock.nowMs() - latest.monotonicMs
            guard latest.sequence > decisionFrame.sequence else {
                return .reobserve(
                    reason: "Frame #\(decisionFrame.sequence) expired (\(Int(ageMs)) ms) without a newer sequence capture (#\(latest.sequence))",
                    actualSeq: latest.sequence
                )
            }
            guard latest.monotonicMs > decisionFrame.monotonicMs, latestAgeMs <= config.maxFrameAgeMs else {
                return .reobserve(
                    reason: "Frame #\(decisionFrame.sequence) expired (\(Int(ageMs)) ms) without a fresh capture (#\(latest.sequence))",
                    actualSeq: latest.sequence
                )
            }

            let decisionApp = decisionFrame.frontmostApp.trimmingCharacters(in: .whitespacesAndNewlines)
            let decisionBundle = decisionFrame.frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let decisionWindow = decisionFrame.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decisionApp.isEmpty, !decisionBundle.isEmpty, !decisionWindow.isEmpty else {
                return .reobserve(
                    reason: "Frame #\(decisionFrame.sequence) expired without app or window identity",
                    actualSeq: latest.sequence
                )
            }
            guard latest.frontmostApp == decisionFrame.frontmostApp,
                  latest.frontmostBundleID == decisionFrame.frontmostBundleID,
                  latest.windowTitle == decisionFrame.windowTitle else {
                return .reobserve(reason: "Active window changed", actualSeq: latest.sequence)
            }

            guard decisionFrame.imageWidth > 0,
                  decisionFrame.imageHeight > 0,
                  latest.imageWidth == decisionFrame.imageWidth,
                  latest.imageHeight == decisionFrame.imageHeight,
                  latest.display == decisionFrame.display else {
                return .reobserve(
                    reason: "Display or image geometry changed since frame #\(decisionFrame.sequence)",
                    actualSeq: latest.sequence
                )
            }

            guard latest.perceptualHash == decisionFrame.perceptualHash else {
                let delta = FrameHash.hammingDistance(latest.perceptualHash, decisionFrame.perceptualHash)
                return .reobserve(
                    reason: "Screen visual content changed during expired-frame revalidation (dHash delta \(delta)) between frame #\(decisionFrame.sequence) and #\(latest.sequence)",
                    actualSeq: latest.sequence
                )
            }

            let decisionAX = decisionFrame.axSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decisionAX.isEmpty, latest.axSummary == decisionFrame.axSummary else {
                return .reobserve(
                    reason: "Accessibility summary missing or changed since frame #\(decisionFrame.sequence)",
                    actualSeq: latest.sequence
                )
            }

            return .valid
        }

        if latest.frontmostApp != decisionFrame.frontmostApp
            || latest.frontmostBundleID != decisionFrame.frontmostBundleID
            || latest.windowTitle != decisionFrame.windowTitle {
            return .reobserve(reason: "Active window changed", actualSeq: latest.sequence)
        }
        if latest.display != decisionFrame.display
            || latest.imageWidth != decisionFrame.imageWidth
            || latest.imageHeight != decisionFrame.imageHeight {
            return .reobserve(
                reason: "Display topology or active screen changed since frame #\(decisionFrame.sequence)",
                actualSeq: latest.sequence
            )
        }
        let delta = FrameHash.hammingDistance(latest.perceptualHash, decisionFrame.perceptualHash)
        if delta > config.maxPreActionHashDelta {
            return .reobserve(
                reason: "Screen visual content changed (dHash delta \(delta) > \(config.maxPreActionHashDelta)) between frame #\(decisionFrame.sequence) and #\(latest.sequence)",
                actualSeq: latest.sequence
            )
        }
        return .valid
    }

    private func setState(_ newState: AssistantState) async {
        self.state = newState
        await emit(.stateChanged(newState))
    }

    private func emit(_ event: TurnEvent) async {
        for listener in listeners.values {
            await listener.onEvent(event)
        }
    }

    // MARK: - Background Live Observation

    private func cancelInFlightLiveObservation() {
        liveObservationRequestGeneration &+= 1
        liveObservationInFlightTask?.cancel()
        liveObservationInFlightTask = nil
    }

    private func liveObservationPollSleepMs() -> UInt64 {
        max(10, config.liveObservationPollIntervalMs)
    }

    private func liveObservationPollTick(sessionGeneration: UInt64) async -> Bool {
        guard liveObservationActive, liveObservationSessionGeneration == sessionGeneration else {
            return false
        }
        guard LiveObservationPolicy.isEligibleProvider(provider.capabilities) else {
            stopLiveObservation()
            return false
        }

        // Never compete with foreground inference, paused state, or active confirmation prompts.
        guard foregroundTurnDepth == 0,
              activeTurnTask == nil,
              !paused,
              pendingConfirmation == nil else {
            return true
        }

        // At most one background observation in flight at a time.
        guard liveObservationInFlightTask == nil else {
            return true
        }

        let nowMs = MonotonicClock.nowMs()
        if nowMs < liveObservationSuspendedUntilMs || nowMs < liveObservationBackoffUntilMs {
            return true
        }
        if liveObservationLastAttemptMs > 0 && (nowMs - liveObservationLastAttemptMs) < config.liveObservationMinIntervalMs {
            return true
        }

        // Poll the already-running local stream via latestFrame() without triggering captureFreshFrame().
        guard let frame = try? await screen.latestFrame() else {
            return true
        }

        // Re-check all invariants after the suspension point to guard against actor reentrancy.
        guard liveObservationActive,
              liveObservationSessionGeneration == sessionGeneration,
              LiveObservationPolicy.isEligibleProvider(provider.capabilities) else {
            return false
        }
        guard foregroundTurnDepth == 0,
              activeTurnTask == nil,
              !paused,
              pendingConfirmation == nil,
              liveObservationInFlightTask == nil else {
            return true
        }

        let postPollNowMs = MonotonicClock.nowMs()
        if postPollNowMs < liveObservationSuspendedUntilMs || postPollNowMs < liveObservationBackoffUntilMs {
            return true
        }
        if liveObservationLastAttemptMs > 0 && (postPollNowMs - liveObservationLastAttemptMs) < config.liveObservationMinIntervalMs {
            return true
        }

        guard !frame.jpegData.isEmpty, frame.imageWidth > 0, frame.imageHeight > 0 else {
            return true
        }

        if LiveObservationPrivacyFilter.isSensitive(frame: frame, safety: safety) {
            return true
        }

        let signature = LiveObservedFrameSignature(frame: frame)
        if let last = liveObservationLastObservedFrame,
           !signature.isMeaningfulChange(from: last, minHashDelta: config.liveObservationMinHashDelta) {
            return true
        }

        startLiveObservationRequest(
            frame: frame,
            signature: signature,
            sessionGeneration: sessionGeneration,
            nowMs: postPollNowMs
        )
        return true
    }

    private func startLiveObservationRequest(
        frame: ScreenFrame,
        signature: LiveObservedFrameSignature,
        sessionGeneration: UInt64,
        nowMs: Double
    ) {
        liveObservationRequestGeneration &+= 1
        let requestGeneration = liveObservationRequestGeneration
        let activeProvider = self.provider
        let activeProviderGeneration = self.providerGeneration
        let activeProviderID = activeProvider.capabilities.providerID
        let displayChanged = liveObservationLastObservedFrame.map { $0.display != frame.display } ?? false

        liveObservationLastAttemptMs = nowMs
        liveObservationSentCount += 1

        let context = LiveObservationPolicy.makeObservationContext(
            frame: frame,
            displayChanged: displayChanged
        )

        liveObservationInFlightTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let decision = try await activeProvider.decide(context: context)
                guard !Task.isCancelled else {
                    await self?.finishCancelledLiveObservation(
                        sessionGeneration: sessionGeneration,
                        requestGeneration: requestGeneration
                    )
                    return
                }
                await self?.finishCompletedLiveObservation(
                    decision: decision,
                    frame: frame,
                    signature: signature,
                    providerID: activeProviderID,
                    providerGeneration: activeProviderGeneration,
                    sessionGeneration: sessionGeneration,
                    requestGeneration: requestGeneration
                )
            } catch is CancellationError {
                await self?.finishCancelledLiveObservation(
                    sessionGeneration: sessionGeneration,
                    requestGeneration: requestGeneration
                )
            } catch {
                if Task.isCancelled {
                    await self?.finishCancelledLiveObservation(
                        sessionGeneration: sessionGeneration,
                        requestGeneration: requestGeneration
                    )
                } else {
                    await self?.finishFailedLiveObservation(
                        sessionGeneration: sessionGeneration,
                        requestGeneration: requestGeneration
                    )
                }
            }
        }
    }

    private func finishCompletedLiveObservation(
        decision: ModelDecision,
        frame: ScreenFrame,
        signature: LiveObservedFrameSignature,
        providerID: String,
        providerGeneration: UInt64,
        sessionGeneration: UInt64,
        requestGeneration: UInt64
    ) {
        guard liveObservationActive,
              liveObservationSessionGeneration == sessionGeneration,
              liveObservationRequestGeneration == requestGeneration,
              self.providerGeneration == providerGeneration,
              foregroundTurnDepth == 0 else {
            return
        }

        liveObservationInFlightTask = nil
        liveObservationConsecutiveFailures = 0
        liveObservationBackoffUntilMs = 0
        liveObservationCompletedCount += 1
        liveObservationLastObservedFrame = signature

        if let usage = decision.usage {
            totalInputTokens += usage.inputTokens
            totalOutputTokens += usage.outputTokens
        }

        if let summary = LiveObservationPolicy.extractSafeSummary(from: decision) {
            latestLiveObservation = LiveObservationSnapshot(
                summary: summary,
                frontmostApp: frame.frontmostApp,
                windowTitle: frame.windowTitle,
                display: frame.display,
                providerID: providerID,
                providerGeneration: providerGeneration,
                frameSequence: frame.sequence,
                frameMonotonicMs: frame.monotonicMs,
                completedAtMonotonicMs: MonotonicClock.nowMs()
            )
        }
    }

    private func finishCancelledLiveObservation(
        sessionGeneration: UInt64,
        requestGeneration: UInt64
    ) {
        guard liveObservationSessionGeneration == sessionGeneration,
              liveObservationRequestGeneration == requestGeneration else {
            return
        }
        liveObservationInFlightTask = nil
    }

    private func finishFailedLiveObservation(
        sessionGeneration: UInt64,
        requestGeneration: UInt64
    ) {
        guard liveObservationActive,
              liveObservationSessionGeneration == sessionGeneration,
              liveObservationRequestGeneration == requestGeneration else {
            return
        }

        liveObservationInFlightTask = nil
        liveObservationConsecutiveFailures += 1
        let exponent = min(liveObservationConsecutiveFailures - 1, 4)
        let factor = Double(1 << exponent)
        let delayMs = min(config.liveObservationMaxBackoffMs, config.liveObservationBaseBackoffMs * factor)
        liveObservationBackoffUntilMs = MonotonicClock.nowMs() + delayMs
    }

    private func liveObservationContextBlock(for frame: ScreenFrame) -> String? {
        guard let snapshot = latestLiveObservation else { return nil }
        guard snapshot.providerGeneration == providerGeneration,
              snapshot.providerID == provider.capabilities.providerID else {
            latestLiveObservation = nil
            return nil
        }

        let nowMs = MonotonicClock.nowMs()
        let frameAgeMs = max(0, nowMs - snapshot.frameMonotonicMs)
        let completedAgeMs = max(0, nowMs - snapshot.completedAtMonotonicMs)
        guard frameAgeMs < config.liveObservationMaxContextAgeMs,
              completedAgeMs < config.liveObservationMaxContextAgeMs else {
            latestLiveObservation = nil
            return nil
        }

        guard snapshot.display.displayID == frame.display.displayID,
              snapshot.display.cgBounds == frame.display.cgBounds else {
            return nil
        }

        guard !LiveObservationPrivacyFilter.isSensitive(frame: frame, safety: safety) else {
            return nil
        }

        return LiveObservationPolicy.renderUntrustedPriorContext(snapshot: snapshot, ageMs: frameAgeMs)
    }

    // MARK: - Incremental Streaming Action & Annotation Dispatch

    private struct StreamedActionExecution: Sendable {
        let index: Int
        let outcome: ActionOutcome
    }

    private actor StreamedStepState {
        private var streamedAnnotations: [ScreenAnnotation] = []
        private var dispatchedActionIndex: Int?
        private var actionTask: Task<StreamedActionExecution, Never>?
        private var recordedFirstActionFlag: Bool = false

        func appendAnnotation(_ ann: ScreenAnnotation) -> [ScreenAnnotation] {
            streamedAnnotations.append(ann)
            return streamedAnnotations
        }

        func emittedAnnotationCount() -> Int {
            streamedAnnotations.count
        }

        func emittedAnnotationsSnapshot() -> [ScreenAnnotation] {
            streamedAnnotations
        }

        func hasDispatchedAction() -> Bool {
            dispatchedActionIndex != nil
        }

        func markFirstActionRecorded() {
            recordedFirstActionFlag = true
        }

        func didRecordFirstAction() -> Bool {
            recordedFirstActionFlag
        }

        /// Claims the speculative slot. Fails once the slot is taken, the decision loop has taken
        /// over, or the step was cancelled.
        func reserve(index: Int) -> Bool {
            guard !closed, dispatchedActionIndex == nil else { return false }
            dispatchedActionIndex = index
            return true
        }

        func registerActionTask(index: Int, task: Task<StreamedActionExecution, Never>) -> Bool {
            defer { resumeWaiters() }
            guard !cancelled, dispatchedActionIndex == index, actionTask == nil else {
                task.cancel()
                return false
            }
            actionTask = task
            return true
        }

        func cancelRunningAction() {
            closed = true
            cancelled = true
            actionTask?.cancel()
            actionTask = nil
            resumeWaiters()
        }

        /// Closes the slot and returns the speculative execution, waiting for a reserved one that
        /// is still being set up so the decision loop never runs the same action a second time.
        func awaitCompletedAction() async -> StreamedActionExecution? {
            closed = true
            while dispatchedActionIndex != nil, actionTask == nil, !cancelled {
                await withCheckedContinuation { reservationWaiters.append($0) }
            }
            guard let task = actionTask else { return nil }
            let result = await task.value
            actionTask = nil
            return result
        }

        private var closed = false
        private var cancelled = false
        private var reservationWaiters: [CheckedContinuation<Void, Never>] = []

        private func resumeWaiters() {
            let waiters = reservationWaiters
            reservationWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private func handleStreamedDecisionChunk(
        _ chunk: StreamingDecisionChunk,
        trace: LatencyTrace?,
        userInstruction: String,
        streamState: StreamedStepState,
        epoch: UInt64,
        turnStartMs: Double,
        frame: ScreenFrame,
        mapper: CoordinateMapper,
        currentFrameSnapshot: FrameStateSnapshot,
        currentAppKey: String,
        completedMutations: Set<ActionFingerprint>,
        completedAppActivations: Set<String>,
        lastCompletedAppActivation: (appName: String, priorAppKey: String)?,
        lastRepeatableExecution: (fingerprint: ActionFingerprint, frame: FrameStateSnapshot, consecutiveCount: Int)?
    ) async {
        guard !isCancelled(epoch: epoch) else { return }

        switch chunk {
        case .statusLabel(let label):
            if !(await streamState.hasDispatchedAction()), !label.isEmpty {
                await setState(.thinking(label: label))
            }

        case .annotation(let ann, _):
            let allSoFar = await streamState.appendAnnotation(ann)
            await emit(.annotationsUpdated(allSoFar, display: frame.display, imageSize: (frame.imageWidth, frame.imageHeight)))

        case .action(let action, let index):
            // Only speculatively dispatch the first reversible non-finish action while tokens stream.
            guard index == 0,
                  action.kind != .finish,
                  action.kind != .wait,
                  action.kind != .annotate,
                  action.kind != .clearAnnotations,
                  !(await streamState.hasDispatchedAction()) else {
                return
            }
            if LatencyStage.tracks(action.kind) { trace?.mark(.actionDecided) }

            let fingerprint = ActionFingerprint(action: action, frame: frame)
            if Self.duplicateSkipReason(
                action: action,
                fingerprint: fingerprint,
                frame: frame,
                currentFrameSnapshot: currentFrameSnapshot,
                currentAppKey: currentAppKey,
                completedMutations: completedMutations,
                completedAppActivations: completedAppActivations,
                lastCompletedAppActivation: lastCompletedAppActivation,
                lastRepeatableExecution: lastRepeatableExecution,
                maxPreActionHashDelta: config.maxPreActionHashDelta
            ) != nil {
                return
            }

            // Safety first: NEVER speculatively execute consequential or forbidden actions while streaming.
            let assessment = safety.assess(
                action: action,
                targetApp: frame.frontmostApp,
                bundleID: frame.frontmostBundleID,
                userInstruction: userInstruction,
                windowTitle: frame.windowTitle
            )
            guard assessment.tier == .safe || assessment.tier == .reversible else {
                return
            }

            // Respect user physical input quiet period; defer if user just touched mouse/keyboard.
            let sincePhysicalMs = MonotonicClock.nowMs() - lastUserPhysicalInputMs
            if lastUserPhysicalInputMs > 0 && sincePhysicalMs < config.userInterventionQuietMs {
                return
            }

            var screenPoint: Point2D?
            if let anchor = action.primaryPoint {
                screenPoint = mapper.imagePixelToCGScreenPoint(
                    pixel: anchor,
                    imageWidth: frame.imageWidth,
                    imageHeight: frame.imageHeight,
                    display: frame.display
                )
            } else if [.openApp, .focusApp, .scroll, .typeText, .pressKey].contains(action.kind) {
                screenPoint = Point2D(
                    x: frame.display.cgBounds.x + frame.display.cgBounds.width * 0.5,
                    y: frame.display.cgBounds.y + frame.display.cgBounds.height * 0.45
                )
            }

            // Claim the single speculative slot before any suspension, so the decision loop either
            // waits for this execution or runs the action itself, never both.
            guard await streamState.reserve(index: index) else { return }

            // Record true TTFA the instant the streamed action launches cursor/execution!
            intentToFirstActionSamples.append(MonotonicClock.nowMs() - turnStartMs)
            if LatencyStage.tracks(action.kind) { trace?.mark(.actionStarted) }
            await streamState.markFirstActionRecorded()

            let label = action.reason.isEmpty ? action.kind.rawValue : action.reason
            await setState(.acting(label: label))
            await emit(.actionStarted(action, screenPoint: screenPoint))

            let isCoordinateAction = [.click, .doubleClick, .rightClick, .drag, .drawPath, .move, .scroll].contains(action.kind)
            let hasExplicitPoint = isCoordinateAction && action.primaryPoint != nil && screenPoint != nil
            let desktopExec = self.desktop
            let task = Task<StreamedActionExecution, Never> { [weak self] in
                guard let self else {
                    return StreamedActionExecution(
                        index: index,
                        outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Engine released", durationMs: 0, cancelled: true)
                    )
                }
                let cancelledBeforePreparation = await self.isCancelled(epoch: epoch)
                if Task.isCancelled || cancelledBeforePreparation {
                    return StreamedActionExecution(
                        index: index,
                        outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Cancelled", durationMs: 0, cancelled: true)
                    )
                }
                if hasExplicitPoint {
                    do {
                        let glided = try await LatencyTrace.$current.withValue(trace) {
                            try await desktopExec.preparePointer(for: action, frame: frame, mapper: mapper)
                        }
                        if !glided {
                            try await Task.sleep(for: .milliseconds(Self.preDispatchDwellMs))
                        }
                    } catch is CancellationError {
                        return StreamedActionExecution(
                            index: index,
                            outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Cancelled", durationMs: 0, cancelled: true)
                        )
                    } catch {
                        return StreamedActionExecution(
                            index: index,
                            outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: error.localizedDescription, durationMs: 0)
                        )
                    }
                }
                let cancelledBeforeFence = await self.isCancelled(epoch: epoch)
                if Task.isCancelled || cancelledBeforeFence {
                    return StreamedActionExecution(
                        index: index,
                        outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Cancelled", durationMs: 0, cancelled: true)
                    )
                }
                if isCoordinateAction || [.pressKey, .typeText].contains(action.kind) {
                    let fence = await self.checkFrameStaleness(decisionFrame: frame)
                    let cancelledAfterFence = await self.isCancelled(epoch: epoch)
                    if Task.isCancelled || cancelledAfterFence {
                        return StreamedActionExecution(
                            index: index,
                            outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Cancelled", durationMs: 0, cancelled: true)
                        )
                    }
                    switch fence {
                    case .valid:
                        break
                    case .reobserve(let reason, let actualSeq):
                        await self.recordStaleFrameRejection(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason)
                        return StreamedActionExecution(
                            index: index,
                            outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Skipped stale action: \(reason)", durationMs: 0, skippedDueToStaleFrame: true)
                        )
                    case .reject(let reason, let actualSeq):
                        await self.recordStaleFrameRejection(expectedSeq: frame.sequence, actualSeq: actualSeq, reason: reason)
                        return StreamedActionExecution(
                            index: index,
                            outcome: ActionOutcome(actionID: action.id, kind: action.kind, succeeded: false, detail: "Rejected expired frame: \(reason)", durationMs: 0, skippedDueToStaleFrame: true)
                        )
                    }
                }
                let startMs = MonotonicClock.nowMs()
                let outcome: ActionOutcome
                do {
                    outcome = try await LatencyTrace.$current.withValue(trace) {
                        try await desktopExec.execute(action: action, frame: frame, mapper: mapper)
                    }
                    if outcome.succeeded, LatencyStage.tracks(action.kind) { trace?.mark(.actionConfirmed) }
                } catch {
                    outcome = ActionOutcome(
                        actionID: action.id,
                        kind: action.kind,
                        succeeded: false,
                        detail: error.localizedDescription,
                        durationMs: MonotonicClock.nowMs() - startMs
                    )
                }
                return StreamedActionExecution(index: index, outcome: outcome)
            }
            _ = await streamState.registerActionTask(index: index, task: task)
        }
    }

    private func recordStaleFrameRejection(expectedSeq: UInt64, actualSeq: UInt64, reason: String) async {
        staleFrameRejections += 1
        await emit(.staleFrameDetected(expectedSeq: expectedSeq, actualSeq: actualSeq, reason: reason))
    }
}
