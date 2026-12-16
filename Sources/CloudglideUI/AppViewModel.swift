import Foundation
import AppKit
import SwiftUI
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS

public enum CloudglideTab: String, CaseIterable, Identifiable {
    case access = "Permissions"
    case live = "Live"
    case models = "Agent"
    case general = "General"
    case memory = "Memory"

    public var id: String { rawValue }
    public var systemImage: String {
        switch self {
        case .access: return "lock"
        case .live: return "waveform"
        case .models: return "sparkles"
        case .general: return "gearshape"
        case .memory: return "brain"
        }
    }
}

public enum IslandPositionPreset: String, CaseIterable, Identifiable, Sendable {
    case bottomCenter = "Bottom Center"
    case bottomLeft = "Bottom Left"
    case bottomRight = "Bottom Right"
    case topCenter = "Top Center"
    case custom = "Custom"

    public var id: String { rawValue }

    public static var selectablePresets: [IslandPositionPreset] {
        [.bottomCenter, .bottomLeft, .bottomRight, .topCenter]
    }
}

public struct ActivityEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let role: String // "user", "assistant", "action", "system"
    public let text: String
    public let detail: String?

    public init(timestamp: Date = Date(), role: String, text: String, detail: String? = nil) {
        self.timestamp = timestamp
        self.role = role
        self.text = text
        self.detail = detail
    }
}

@MainActor
public final class CloudglideViewModel: ObservableObject {
    @Published public var state: AssistantState = .idle {
        didSet {
            guard state != oldValue else { return }
            switch state {
            case .thinking, .acting, .verifying:
                audioCapture.assistantBusy = true
            default:
                audioCapture.assistantBusy = false
            }
            if case .acting(let label) = state {
                holdActivityLabel(label)
            }
        }
    }
    @Published public private(set) var recentActivityLabel: String?
    private var activityLabelTask: Task<Void, Never>?

    // A fast local action can finish before the island finishes expanding.
    // Keep its label readable without delaying execution or the next utterance.
    private func holdActivityLabel(_ label: String?) {
        activityLabelTask?.cancel()
        recentActivityLabel = isListening ? label : nil
        guard recentActivityLabel != nil else { return }
        activityLabelTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(760)) } catch { return }
            self?.recentActivityLabel = nil
        }
    }

    @Published public var isExpanded: Bool = false
    @Published public var updateButtonTitle = "Check for Updates…"
    @Published public var checkingForUpdates = false
    public var onCheckForUpdates: (() -> Void)?
    public var onAutomaticUpdatesChanged: ((Bool) -> Void)?
    @Published public var selectedTab: CloudglideTab = .live
    @Published public var isListening: Bool = false
    @Published public var audioLevel: Float = 0
    @Published public var partialTranscript: String = ""
    @Published public var composerText: String = ""
    @Published public var hovered = false
    @Published public var islandPosition: IslandPositionPreset = {
        if let raw = UserDefaults.standard.string(forKey: "islandPositionPreset"),
           let preset = IslandPositionPreset(rawValue: raw) {
            return preset
        }
        return .bottomCenter
    }()
    @Published public var isDraggingIsland: Bool = false
    @Published public var isSnappedToCenter: Bool = false
    @Published public var islandNearTopEdge: Bool = false
    @Published public var islandExpandedAnchorTop: Bool = false
    @Published public var activeTaskTitle: String = "Cloudglide"
    @Published public var ambientToast: String?
    @Published public var pendingConfirmation: PendingConfirmation?
    @Published public var confirmationNeedsClarification: Bool = false
    @Published public var prefersSpanishUI: Bool = Locale.preferredLanguages.first?.lowercased().hasPrefix("es") == true
    @Published public var activity: [ActivityEntry] = []

    public var confirmationVoiceHint: String {
        ConfirmationIntentClassifier.confirmationPromptHint(
            spanish: prefersSpanishUI,
            needsClarification: confirmationNeedsClarification
        )
    }

    // Providers & Subscriptions
    @Published public var providerHealths: [ProviderHealth] = []
    @Published public var selectedProviderID: String = "codex-subscription"
    @Published public var selectedModel: String = "gpt-6.2-sol"
    @Published public var sttAvailable: Bool = false
    @Published public var selectedVoiceModelID: String = {
        let saved = UserDefaults.standard.string(forKey: "selectedVoiceModelID")
        return LocalVoiceModelOption.option(id: saved).id
    }()
    @Published public var installedVoiceModelIDs: Set<String> = []
    @Published public var downloadingVoiceModelID: String? = nil
    @Published public var customACPCommand: String = UserDefaults.standard.string(forKey: "customACPCommand") ?? ""
    @Published public var customACPName: String = "ACP Agent"
    @Published public var openAIAPIKeyInput: String = ""
    @Published public var directKeyDrafts: [String: String] = [:]
    @Published public private(set) var storedDirectKeys = Set(DirectAPI.allCases.compactMap { provider in
        APIKeyKeychainStore.load(account: provider.rawValue) == nil ? nil : provider.rawValue
    })
    @Published public var goKeyInput = ""
    @Published public private(set) var hasGoKey = APIKeyKeychainStore.load(account: OpenCodeGoProvider.id) != nil
    @Published public var hasOpenAIAPIKey: Bool = APIKeyKeychainStore.resolveOpenAIKey() != nil
    @Published public var permissions: PermissionStatus = PermissionsManager.currentStatus()

    // First-Run Welcome Assistant & Voice Model Downloader
    @Published public var hasCompletedOnboarding: Bool = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
    @Published public var showingWelcome: Bool = false
    @Published public var onboardingStep: OnboardingStep = .agent
    @Published public var onboardingPreferManual: Bool = false
    @Published public var hasCheckedDiagnostics: Bool = false
    @Published public var modelDownloadProgress: Double? = nil
    @Published public var modelDownloadError: String? = nil
    private var modelDownloadTask: Task<Void, Never>?
    private var modelDownloadAttempt: UUID?
    private var retiringModelDownloadTask: Task<Void, Never>?

    // Memory
    @Published public var preferenceNotes: [MemoryRecord] = []
    @Published public var globalNotes: [MemoryRecord] = []
    @Published public var taskNotes: [MemoryRecord] = []
    @Published public var recentTasks: [TaskRecord] = []
    @Published public var newMemoryKey: String = ""
    @Published public var newMemoryValue: String = ""
    @Published public var newMemoryScope: String = "preference"

    // Metrics
    @Published public var metrics: SessionMetricsSnapshot?

    public let memoryStore: MemoryStore
    public let screenService: ScreenCaptureService
    public let inputController: MacOSInputController
    public let audioCapture: AudioCaptureService
    public let physicalMonitor: PhysicalInputMonitor
    public let engine: TurnEngine
    public var onAnnotationsChanged: (([ScreenAnnotation], DisplayDescriptor, (Int, Int)) -> Void)?
    public var onCursorMoveRequested: ((Point2D, String?, Bool) -> Void)?
    public var onCursorChatBubble: ((String) -> Void)?
    public var onExpandStateChanged: ((Bool) -> Void)?
    public var onIslandPositionPresetChanged: ((IslandPositionPreset) -> Void)?
    public var onCenterIslandRequested: (() -> Void)?
    public var onHideIslandRequested: (() -> Void)?

    private var toastDismissTask: Task<Void, Never>?

    private let sttProvider: CohereSTTProvider
    /// Prepares likely targets while the user speaks. Nil when `speculativePrewarm` is turned off.
    private let speculation: SpeculationController?
    private var activeProvider: any ModelProvider
    private var eventBridge: BridgeListener?
    private var permissionPollTask: Task<Void, Never>?

    static let latencyTraceKey = "latencyTrace"

    /// Where traces go when `defaults write dev.cloudglide.desktop latencyTrace -bool true` or
    /// `CLOUDGLIDE_LATENCY_TRACE=1` turns tracing on: one JSON object per voice command in
    /// ~/Library/Logs/Cloudglide/latency-trace.jsonl. Records include the transcript.
    public static func defaultLatencySink() -> (any LatencyTraceSink)? {
        let environment = ProcessInfo.processInfo.environment["CLOUDGLIDE_LATENCY_TRACE"]
        guard environment == "1" || UserDefaults.standard.bool(forKey: latencyTraceKey) else { return nil }
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Cloudglide/latency-trace.jsonl")
        return JSONLinesLatencyTraceSink(url: logs)
    }

    public init(
        memoryStore: MemoryStore,
        initialProvider: any ModelProvider,
        audioCapture: AudioCaptureService = AudioCaptureService(),
        latencySink: (any LatencyTraceSink)? = CloudglideViewModel.defaultLatencySink()
    ) {
        self.memoryStore = memoryStore
        self.screenService = ScreenCaptureService()
        self.inputController = MacOSInputController()
        self.audioCapture = audioCapture
        self.latencySink = latencySink
        self.physicalMonitor = PhysicalInputMonitor()
        let savedVoiceOption = LocalVoiceModelOption.option(id: UserDefaults.standard.string(forKey: "selectedVoiceModelID"))
        self.sttProvider = CohereSTTProvider(option: savedVoiceOption)
        self.speculation = Self.makeSpeculationController()
        self.selectedVoiceModelID = savedVoiceOption.id
        self.selectedProviderID = initialProvider.capabilities.providerID
        self.selectedModel = initialProvider.capabilities.defaultModel
        self.activeProvider = initialProvider

        self.engine = TurnEngine(
            provider: initialProvider,
            screen: screenService,
            desktop: inputController,
            memory: memoryStore,
            safety: SafetyPolicy(),
            config: TurnEngineConfig()
        )

        Task(priority: .utility) { await InstalledApplicationIndex.shared.warmUp() }
        Task(priority: .utility) { await initialProvider.warmUp() }
        Task {
            guard (try? await sttProvider.prepare()) != nil else { return }
            _ = try? await sttProvider.transcribe(samples: Array(repeating: 0, count: 16000), languageHint: nil)
        }
        let bridge = BridgeListener(owner: self)
        self.eventBridge = bridge

        Task {
            _ = await engine.addListener(bridge)

            await refreshDiagnostics()
            await refreshMemory()
            if let resumed = await engine.resumeLastTaskIfAvailable() {
                self.activeTaskTitle = resumed.title
            }
        }

        installMonitor()
        // Refresh TCC permissions automatically whenever app activates or while any core permission is still pending
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAccess()
            }
        }
        startPermissionWatcher()
    }

    private func startPermissionWatcher() {
        permissionPollTask?.cancel()
        permissionPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshAccess()
                let allGranted = self.permissions.screenRecording
                    && self.permissions.accessibility
                    && self.permissions.microphone == "authorized"
                // Poll briskly only while onboarding/missing permissions; once all permissions
                // are granted, rely on NSApplication.didBecomeActiveNotification + a quiet 30s check.
                let intervalNs: UInt64 = allGranted ? 30_000_000_000 : 1_500_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    public func toggleExpanded() {
        if isExpanded {
            collapseComposer()
        } else {
            openComposer(tab: .live)
        }
    }

    public func openComposer(tab: CloudglideTab = .live) {
        if showingWelcome && onboardingStep == .permissions {
            restorePermissionsStep()
            return
        }
        if showingWelcome && !canCompleteWelcome {
            onboardingStep = .voice
            return
        }
        showingWelcome = false
        selectedTab = tab
        isExpanded = true
        onExpandStateChanged?(true)
        Task {
            if tab == .models { await refreshDiagnostics() }
            if tab == .memory { await refreshMemory() }
        }
    }

    public func collapseComposer() {
        if showingWelcome && !canCompleteWelcome {
            onboardingStep = .voice
            return
        }
        clearConsentState()
        showingWelcome = false
        isExpanded = false
        onExpandStateChanged?(false)
    }

    public func openSettings(tab: CloudglideTab = .models) {
        openComposer(tab: tab)
    }

    public var onboardingAgentFlow: OnboardingAgentFlow {
        let catalog = Self.allSubscriptionProviders.map {
            OnboardingEvaluator.CatalogEntry(
                id: $0.id,
                title: $0.title,
                defaultModel: $0.defaultModel,
                fallbackModels: $0.fallbackModels
            )
        }
        return OnboardingEvaluator.evaluate(
            healths: providerHealths,
            hasCheckedDiagnostics: hasCheckedDiagnostics,
            catalog: catalog,
            preferManual: onboardingPreferManual
        )
    }

    public var allCorePermissionsGranted: Bool {
        permissions.screenRecording && permissions.accessibility && permissions.microphone == "authorized"
    }

    public func openWelcome(step: OnboardingStep = .agent, preferManual: Bool = false) {
        pendingPermissionPane = nil
        onboardingStep = step
        onboardingPreferManual = preferManual
        showingWelcome = true
        selectedTab = .live
        isExpanded = true
        onExpandStateChanged?(true)
        Task { await refreshDiagnostics() }
    }

    public func switchOnboardingToManual() {
        onboardingPreferManual = true
    }

    public func switchOnboardingToDetected() {
        onboardingPreferManual = false
    }

    public func confirmDetectedSubscription(_ candidate: DetectedSubscriptionCandidate) {
        selectProvider(id: candidate.id, model: candidate.defaultModel)
        advanceAfterAgentSelection()
    }

    public func confirmManualCustomACP() {
        let trimmed = customACPCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return }
        customACPCommand = trimmed
        selectProvider(id: "acp-custom", model: "default")
        advanceAfterAgentSelection()
    }

    public static let openAIAPIModels: [String] = ["gpt-4.1", "gpt-4.1-mini", "gpt-4o", "gpt-4o-mini"]

    public func saveOpenAIAPIKey(advanceOnboarding: Bool = false) {
        let trimmed = openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("sk-"), trimmed.count >= 16 else {
            loginMessage = "Enter a valid OpenAI API key starting with sk-."
            return
        }
        guard APIKeyKeychainStore.save(trimmed, account: "openai-api") else {
            loginMessage = "Could not store the OpenAI API key in Keychain."
            return
        }
        openAIAPIKeyInput = ""
        hasOpenAIAPIKey = true
        let targetModel = Self.openAIAPIModels.contains(selectedModel) ? selectedModel : "gpt-4.1"
        selectProvider(id: "openai-api", model: targetModel)
        loginMessage = "OpenAI API saved in Keychain."
        Task { await refreshDiagnostics() }
        if advanceOnboarding && showingWelcome {
            advanceAfterAgentSelection()
        }
    }

    public func removeOpenAIAPIKey() {
        guard APIKeyKeychainStore.delete(account: "openai-api") else {
            loginMessage = "Could not remove the OpenAI key from Keychain."
            return
        }
        openAIAPIKeyInput = ""
        hasOpenAIAPIKey = APIKeyKeychainStore.resolveOpenAIKey() != nil
        if selectedProviderID == "openai-api" {
            stopOrPause()
            selectProvider(id: "openai-api", model: selectedModel)
        }
        loginMessage = hasOpenAIAPIKey ? "Keychain entry removed. OPENAI_API_KEY is still set."
                                     : "Removed OpenAI API key from Keychain."
    }

    public func connectDirectAPI(_ provider: DirectAPI, onboarding: Bool) {
        let id = provider.rawValue
        let key = directKeyDrafts[id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard signingIn == nil, !key.isEmpty, let model = provider.models.first else { return }
        signingIn = id
        loginMessage = "Checking " + provider.title + " access…"
        let epoch = providerEpoch
        loginTask = Task { [weak self] in
            do {
                try await provider.verify(key: key)
                guard let self, !Task.isCancelled, signingIn == id else { return }
                signingIn = nil
                guard providerEpoch == epoch else { loginMessage = nil; return }
                guard APIKeyKeychainStore.save(key, account: id) else {
                    loginMessage = "Could not save the key in Keychain."
                    return
                }
                storedDirectKeys.insert(id)
                directKeyDrafts.removeValue(forKey: id)
                selectProvider(id: id, model: model)
                if onboarding && showingWelcome { advanceAfterAgentSelection() }
                await refreshDiagnostics()
            } catch {
                guard let self, !Task.isCancelled, signingIn == id else { return }
                signingIn = nil
                loginMessage = (error as? LocalizedError)?.errorDescription ?? "Could not verify access. Check the key and connection."
            }
        }
    }

    public func removeDirectKey(_ provider: DirectAPI) {
        let id = provider.rawValue
        if signingIn == id { cancelLogin() }
        guard APIKeyKeychainStore.delete(account: id) else {
            loginMessage = "Could not remove the key from Keychain."
            return
        }
        storedDirectKeys.remove(id)
        directKeyDrafts.removeValue(forKey: id)
        if selectedProviderID == id {
            stopOrPause()
            selectProvider(id: id, model: selectedModel)
        }
        loginMessage = "Removed " + provider.title + " key from Keychain."
    }

    public func usesEnvironmentKey(_ provider: DirectAPI) -> Bool {
        provider == .gemini && !storedDirectKeys.contains(provider.rawValue) &&
            ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public func connectGo(onboarding: Bool) {
        let key = goKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signingIn == nil, !key.isEmpty else { return }
        signingIn = OpenCodeGoProvider.id
        loginMessage = "Checking your Go subscription…"
        let epoch = providerEpoch
        loginTask = Task { [weak self] in
            do {
                try await OpenCodeGoProvider(key: key).verifySubscription()
                guard let self, !Task.isCancelled else { return }
                signingIn = nil
                guard providerEpoch == epoch else { loginMessage = nil; return }
                guard APIKeyKeychainStore.save(key, account: OpenCodeGoProvider.id) else {
                    loginMessage = "Could not save the Go key in Keychain."
                    return
                }
                goKeyInput = ""
                hasGoKey = true
                selectProvider(id: OpenCodeGoProvider.id, model: OpenCodeGoProvider.defaultModel)
                if onboarding && showingWelcome { advanceAfterAgentSelection() }
                await refreshDiagnostics()
            } catch {
                guard let self, !Task.isCancelled else { return }
                signingIn = nil
                loginMessage = error.localizedDescription
            }
        }
    }

    public func removeGoKey() {
        guard APIKeyKeychainStore.delete(account: OpenCodeGoProvider.id) else {
            loginMessage = "Could not remove the Go key from Keychain."
            return
        }
        hasGoKey = APIKeyKeychainStore.load(account: OpenCodeGoProvider.id) != nil
        guard !hasGoKey else { loginMessage = "Could not remove the Go key."; return }
        goKeyInput = ""
        if selectedProviderID == OpenCodeGoProvider.id {
            stopOrPause()
            selectProvider(id: OpenCodeGoProvider.id, model: selectedModel)
        }
        loginMessage = "Go key removed. Choose another agent or reconnect."
    }

    private func advanceAfterAgentSelection() {
        refreshAccess()
        if !allCorePermissionsGranted {
            onboardingStep = .permissions
        } else if !sttAvailable {
            onboardingStep = .voice
        } else {
            completeOnboarding()
        }
    }

    public var canCompleteWelcome: Bool {
        OnboardingEvaluator.canCompleteOnboarding(sttAvailable: sttAvailable)
    }

    public func advanceOnboardingStep() {
        switch onboardingStep {
        case .agent:
            advanceAfterAgentSelection()
        case .permissions:
            if !sttAvailable {
                onboardingStep = .voice
            } else {
                completeOnboarding()
            }
        case .voice:
            if canCompleteWelcome {
                completeOnboarding()
            } else if modelDownloadTask == nil {
                downloadVoiceModel()
            }
        }
    }

    public func completeOnboarding() {
        guard canCompleteWelcome else {
            onboardingStep = .voice
            return
        }
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        showingWelcome = false
        collapseComposer()
    }

    public var voiceModels: [LocalVoiceModelOption] {
        LocalVoiceModelOption.catalog
    }

    public var activeVoiceModel: LocalVoiceModelOption {
        LocalVoiceModelOption.option(id: selectedVoiceModelID)
    }

    public func isVoiceModelInstalled(_ model: LocalVoiceModelOption) -> Bool {
        installedVoiceModelIDs.contains(model.id) || model.isInstalled
    }

    public func refreshVoiceModels() {
        let installed = Set(LocalVoiceModelOption.catalog.filter(\.isInstalled).map(\.id))
        installedVoiceModelIDs = installed
        sttAvailable = installed.contains(activeVoiceModel.id)
    }

    public func selectVoiceModel(_ model: LocalVoiceModelOption) {
        selectedVoiceModelID = model.id
        UserDefaults.standard.set(model.id, forKey: "selectedVoiceModelID")
        refreshVoiceModels()
        if model.isInstalled {
            Task { [sttProvider] in
                await sttProvider.setModel(model)
                _ = try? await sttProvider.prepare()
            }
            sttAvailable = true
        } else {
            sttAvailable = false
            Task { [sttProvider] in
                await sttProvider.setModel(model)
            }
        }
    }

    public func cancelVoiceModelDownload() {
        modelDownloadTask?.cancel()
        if let modelDownloadTask { retiringModelDownloadTask = modelDownloadTask }
        endModelDownload()
    }

    public func downloadVoiceModel() {
        downloadVoiceModel(activeVoiceModel)
    }

    public func downloadVoiceModel(_ model: LocalVoiceModelOption) {
        guard modelDownloadTask == nil else { return }
        selectedVoiceModelID = model.id
        UserDefaults.standard.set(model.id, forKey: "selectedVoiceModelID")
        downloadingVoiceModelID = model.id
        modelDownloadError = nil
        modelDownloadProgress = 0.0

        let attempt = UUID()
        modelDownloadAttempt = attempt
        let previous = retiringModelDownloadTask
        retiringModelDownloadTask = nil

        modelDownloadTask = Task { [weak self, sttProvider] in
            await previous?.value
            do {
                if !model.isInstalled {
                    try await VoiceModelDownloader.download(model) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.modelDownloadAttempt == attempt else { return }
                            self.modelDownloadProgress = fraction
                        }
                    }
                }
                guard let self else { return }
                if self.selectedVoiceModelID == model.id {
                    await sttProvider.setModel(model)
                    _ = try? await sttProvider.prepare()
                }
                guard self.modelDownloadAttempt == attempt || self.modelDownloadAttempt == nil else { return }
                self.refreshVoiceModels()
                if self.modelDownloadAttempt == attempt { self.endModelDownload() }
            } catch is CancellationError {
                if self?.modelDownloadAttempt == attempt { self?.endModelDownload() }
            } catch {
                guard let self, self.modelDownloadAttempt == attempt else { return }
                self.endModelDownload(error: error.localizedDescription)
            }
        }
    }

    private func endModelDownload(error: String? = nil) {
        modelDownloadAttempt = nil
        modelDownloadTask = nil
        downloadingVoiceModelID = nil
        modelDownloadProgress = nil
        modelDownloadError = error
    }

    public func setIslandPosition(_ preset: IslandPositionPreset) {
        islandPosition = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "islandPositionPreset")
        if preset != .custom {
            UserDefaults.standard.removeObject(forKey: "islandCustomXRatio")
            UserDefaults.standard.removeObject(forKey: "islandCustomYRatio")
        }
        onIslandPositionPresetChanged?(preset)
    }

    public func centerIsland() {
        setIslandPosition(.bottomCenter)
        onCenterIslandRequested?()
    }

    public func hideToBackground() {
        pendingPermissionPane = nil
        stopOrPause()
        clearConsentState()
        hovered = false
        isExpanded = false
        onHideIslandRequested?()
    }

    public var activeAgentDisplayName: String {
        if let item = Self.allSubscriptionProviders.first(where: { $0.id == selectedProviderID }) {
            return item.title
        }
        if let api = DirectAPI(rawValue: selectedProviderID) { return api.title }
        if selectedProviderID == "openai-api" { return "OpenAI API" }
        if selectedProviderID == OpenCodeGoProvider.id { return "OpenCode Go" }
        return selectedProviderID == "acp-custom" ? (customACPName.isEmpty ? "Custom ACP" : customACPName) : "Agent"
    }

    public func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        ambientToast = nil
    }

    @Published public var voiceShortcut: String?
    @Published public var composerRegistered = false
    @Published public var hasAudio = false
    @Published public var needsConsent = false
    @Published public var consentNotice: String?
    @Published public private(set) var pendingVisionInstruction: String?
    @Published public var accessNotice: String?
    @Published public private(set) var sharing = false
    @Published private var subscriptionVision: Bool = {
        if UserDefaults.standard.object(forKey: "liveSubscriptionVision") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "liveSubscriptionVision")
    }()
    @Published public private(set) var observationCount = 0
    @Published public private(set) var observationAttempts = 0
    private var liveVisionTask: Task<Void, Never>?
    private var visionEpoch = 0
    private var providerEpoch = 0
    private var changingProvider = false

    public var supportsRememberedVision: Bool { true }
    public var remembersVision: Bool { supportsRememberedVision && subscriptionVision }

    public func rememberVision(_ enabled: Bool) {
        guard supportsRememberedVision, signingIn == nil else { return }
        subscriptionVision = enabled
        UserDefaults.standard.set(enabled, forKey: "liveSubscriptionVision")
        if enabled {
            if isListening || needsConsent { allowScreenForSession(fromVoice: isListening) }
        } else {
            revokeScreenInternal(silent: true)
        }
    }

    private static var pointerDisplayID: UInt32? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?
            .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    }

    // Keep local ScreenCaptureKit frames hot in RAM (zero cloud tokens) at 5 FPS (200 ms,
    // staying strictly within the 250 ms fresh-frame window while halving WindowServer/GPU work).
    private func startLiveVision() {
        guard live, isListening, sharing, !changingProvider, signingIn == nil, liveVisionTask == nil else { return }
        visionEpoch &+= 1
        let epoch = visionEpoch
        liveVisionTask = Task { [weak self, screenService] in
            await screenService.selectDisplay(Self.pointerDisplayID)
            guard !Task.isCancelled, self?.visionEpoch == epoch else { return }
            await screenService.startContinuousCapture(intervalMs: 200)
            guard !Task.isCancelled, self?.visionEpoch == epoch else { return }
            while !Task.isCancelled, self?.visionEpoch == epoch {
                let multiDisplay = NSScreen.screens.count > 1
                do { try await Task.sleep(for: .milliseconds(multiDisplay ? 500 : 3_000)) } catch { return }
                if multiDisplay, self?.turn == nil, let current = Self.pointerDisplayID {
                    await screenService.selectDisplay(current)
                }
            }
        }
    }

    private func stopLiveVision() {
        visionEpoch &+= 1
        liveVisionTask?.cancel()
        liveVisionTask = nil
        observationCount = 0
        observationAttempts = 0
        Task { [engine, screenService] in
            await engine.stopLiveObservation()
            await screenService.stopContinuousCapture()
        }
    }

    @Published public var microphoneStarting = false
    public var onClearOverlay: (() -> Void)?
    public var onClickCompleted: (() -> Void)?
    private var turn: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var micStart: Task<Void, Never>?
    private var consentDismissTask: Task<Void, Never>?
    private var pendingVisionVoiceMs: Double?
    // Bound to the exact consent request. Resuming it must not repeat a completed local step.
    private var pendingLocalProgress: String?
    private var pendingConfirmationGeneration: Int?
    private var activeEngineTurnGeneration: Int?
    private var lastOverlayReply: String?
    private var localExecutionActive = false
    private var lastTurnWasVoice = false
    private var generation = 0

    public func refreshAccess() {
        let status = PermissionsManager.currentStatus()
        if let pane = pendingPermissionPane,
           (pane == "Privacy_Accessibility" && status.accessibility) ||
           (pane == "Privacy_ScreenCapture" && status.screenRecording) ||
           (pane == "Privacy_Microphone" && status.microphone == "authorized") {
            restorePermissionsStep()
        }
        guard status != permissions else { return }
        let changedAX = permissions.accessibility != status.accessibility
        permissions = status
        if changedAX { installMonitor() }
        if status.microphone != "authorized" && isListening { stopOrPause() }
        if status.screenRecording && status.accessibility { accessNotice = nil }
        else if sharing { revokeScreenInternal(silent: false) }
    }

    private func installMonitor() {
        physicalMonitor.start { [weak self] escape in
            guard let self else { return }
            if escape {
                if self.turn != nil || self.decodeTask != nil || self.sharing || self.isListening || self.microphoneStarting || self.pendingConfirmation != nil || self.needsConsent || self.pendingVisionInstruction != nil || self.consentNotice != nil || self.state != .idle {
                    SoundFeedback.shared.playCancel()
                    self.stopOrPause()
                    if self.isExpanded { self.collapseComposer() }
                } else {
                    self.dismissToast()
                    self.onClearOverlay?()
                    if self.isExpanded { self.collapseComposer() }
                }
            } else {
                if self.localExecutionActive || self.turn != nil || self.pendingConfirmation != nil || self.activeEngineTurnGeneration != nil {
                    self.cancelExecutionKeepMic()
                }
                Task {
                    await self.engine.notifyPhysicalUserInput()
                    await self.inputController.releaseAllHeldInputs()
                }
            }
        }
    }

    public func showModelFolder() {
        let models = CohereSTTProvider.defaultURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
            collapseComposer()
            NSWorkspace.shared.open(models)
        } catch {
            accessNotice = "Could not open the local Models folder."
        }
    }

    private var pendingPermissionPane: String?

    private func restorePermissionsStep() {
        pendingPermissionPane = nil
        guard showingWelcome, onboardingStep == .permissions, !isExpanded else { return }
        isExpanded = true
        onExpandStateChanged?(true)
    }

    public func requestAccess(_ pane: String) {
        // Yield space to TCC without treating Allow as completion or dismissal.
        if showingWelcome && onboardingStep == .permissions {
            pendingPermissionPane = pane
            isExpanded = false
            onExpandStateChanged?(false)
        } else if isExpanded {
            collapseComposer()
        }
        refreshAccess()
        if pane == "Privacy_ScreenCapture", !permissions.screenRecording {
            PermissionsManager.requestScreenRecording()
        } else if pane == "Privacy_Accessibility", !permissions.accessibility {
            PermissionsManager.requestAccessibilityPrompt()
        } else if pane == "Privacy_Microphone", permissions.microphone == "notDetermined" {
            Task {
                _ = await PermissionsManager.requestMicrophone()
                refreshAccess()
                if pendingPermissionPane == pane { restorePermissionsStep() }
            }
            return
        }
        PermissionsManager.openPrivacyPane(pane)
    }

    public func shutdown() async {
        await engine.stopLiveObservation()
        cancelLogin()
        stopOrPause()
        if await engine.currentState() != .idle { await engine.interrupt(reason: "Cloudglide quit") }
        await activeProvider.shutdown()
        await sttProvider.close()
    }

    public func restart() {
        stopOrPause()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["gui", "--after-restart", String(ProcessInfo.processInfo.processIdentifier)]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in
            if app != nil { terminateAfterRelaunch() }
        }
    }

    @Published public private(set) var live = false
    private var partialJob: Task<Void, Never>?
    private var speechID = 0
    /// Receives one record per voice command while latency tracing is on; nil otherwise.
    private let latencySink: (any LatencyTraceSink)?
    private var latencyTrace: LatencyTrace?
    private var latencyTraceCount: UInt64 = 0
    /// Lets diagnostics switch to another signed-in subscription when the selected one is unavailable.
    /// The latency benchmark turns it off so its provider stays fixed and no preference is saved.
    public var allowsProviderAutoSwitch = true
    private var speculationUtterance: UInt64 = 0
    private var endpointCandidate: EndpointCandidate?

    private var endpointCandidateToken = 0

    /// A transcription of the audio the voice detector expects to finalize, started at the
    /// first 200 ms of trailing silence instead of the 420-560 ms endpoint.
    private struct EndpointCandidate {
        let token: Int
        let speechID: Int
        let samples: [Float]
        let job: Task<STTResult?, Never>
    }

    static let speculativePrewarmKey = "speculativePrewarm"

    private static func makeSpeculationController() -> SpeculationController? {
        guard UserDefaults.standard.object(forKey: speculativePrewarmKey) as? Bool ?? true else { return nil }
        return SpeculationController(effects: SpeculativePrewarmer())
    }

    private func beginSpeculation() {
        guard let speculation else { return }
        speculationUtterance &+= 1
        let id = speculationUtterance
        Task { await speculation.beginUtterance(id) }
    }

    private func observeSpeculative(_ text: String) {
        guard let speculation, pendingConfirmation == nil else { return }
        let id = speculationUtterance
        let trace = latencyTrace
        Task {
            let dispatched = await speculation.observePartial(text, utterance: id)
            if !dispatched.isEmpty { trace?.mark(.prewarmStarted) }
        }
    }

    private func finalizeSpeculation(_ text: String, trace: LatencyTrace?) {
        guard let speculation else {
            trace?.annotate("prewarm", "disabled")
            return
        }
        let id = speculationUtterance
        Task {
            let verdict = await speculation.finalize(text, utterance: id)
            trace?.annotate("prewarm", verdict.traceLabel)
        }
    }

    private func beginLatencyTrace() {
        abandonCapturedLatencyTrace(outcome: "superseded")
        latencyTrace = nil
        guard latencySink != nil else { return }
        latencyTraceCount &+= 1
        let trace = LatencyTrace(id: latencyTraceCount)
        let onset = audioCapture.currentSpeechOnsetMs
        if onset > 0 { trace.mark(.speechOnset, at: onset) }
        trace.mark(.speechDetected)
        latencyTrace = trace
    }

    /// Closes the current trace if its utterance never reached the endpoint. Once it has, the decode
    /// task or the turn owns it and closes it, including across a spoken confirmation.
    private func abandonCapturedLatencyTrace(outcome: String) {
        guard let trace = latencyTrace, trace.timestamp(of: .endpointDetected) == nil else { return }
        finishLatencyTrace(trace, outcome: outcome)
    }

    private func finishLatencyTrace(_ trace: LatencyTrace?, outcome: String) {
        guard let trace, let record = trace.finish(outcome: outcome) else { return }
        latencySink?.record(record)
    }

    private func cancelSpeculation() {
        discardEndpointCandidate()
        guard let speculation else { return }
        let id = speculationUtterance
        Task { await speculation.cancel(utterance: id) }
    }

    private func startEndpointCandidate(_ samples: [Float]) {
        discardEndpointCandidate()
        endpointCandidateToken &+= 1
        let token = endpointCandidateToken
        latencyTrace?.mark(.endpointCandidate)
        let job = Task<STTResult?, Never> { [sttProvider] in
            try? await sttProvider.transcribe(samples: samples, languageHint: nil)
        }
        endpointCandidate = EndpointCandidate(token: token, speechID: speechID, samples: samples, job: job)
        Task { [weak self] in
            guard let text = await job.value?.text, !text.isEmpty,
                  let self, self.endpointCandidate?.token == token else { return }
            self.observeSpeculative(text)
        }
    }

    /// Cancelling before the recognizer picks the job up skips the decode entirely.
    private func discardEndpointCandidate() {
        endpointCandidate?.job.cancel()
        endpointCandidate = nil
    }

    /// The candidate's transcript when the final clip is exactly the audio it already decoded.
    private func takeEndpointCandidate(matching samples: [Float]) -> Task<STTResult?, Never>? {
        guard let candidate = endpointCandidate,
              candidate.speechID == speechID,
              candidate.samples.count == samples.count,
              candidate.samples == samples else {
            discardEndpointCandidate()
            return nil
        }
        endpointCandidate = nil
        return candidate.job
    }

    public func startLive() {
        refreshAccess()
        guard permissions.screenRecording, permissions.accessibility else { return }
        clearConsentState()
        cancelWork()
        live = true
        sharing = true
        beginMic()
    }

    public func toggleVoiceListening() {
        // If user presses Ctrl+Space right as they finish speaking, immediately flush & send their utterance
        // instead of discarding it; pressing again while idle stops listening cleanly.
        if isListening, audioCapture.finishUtterance() {
            return
        }
        if live || microphoneStarting || isListening { stopOrPause(); return }
        refreshAccess()
        clearConsentState()
        cancelWork()
        live = true
        if remembersVision && permissions.screenRecording && permissions.accessibility && signingIn == nil {
            sharing = true
        }
        beginMic()
    }

    private func beginMic() {
        let token = generation
        if isExpanded { collapseComposer() }
        microphoneStarting = true
        state = .thinking(label: "Starting microphone")
        micStart = Task { [weak self] in
            guard let self else { return }
            if await engine.currentState() != .idle { await engine.interrupt(reason: "New instruction") }
            guard token == generation else { return }
            defer { if token == generation { microphoneStarting = false } }
            guard await sttProvider.isAvailable(), generation == token else {
                if generation == token {
                    endLive()
                    fail("Voice model missing. Press ⌘⇧J to type.")
                }
                return
            }
            refreshAccess()
            if audioCapture.capturesMicrophone, permissions.microphone == "notDetermined" {
                _ = await PermissionsManager.requestMicrophone()
                refreshAccess()
            }
            guard token == generation else { return }
            guard permissions.microphone == "authorized" || !audioCapture.capturesMicrophone else {
                endLive()
                fail("Allow microphone access in System Settings.")
                PermissionsManager.openPrivacyPane("Privacy_Microphone")
                return
            }
            do {
                try audioCapture.start(callbacks: .init(
                    onAudioLevel: { [weak self] level in
                        guard let self else { return }
                        if !self.hasAudio { self.hasAudio = true }
                        let effective: Float = level < 0.03 ? 0 : level
                        if abs(self.audioLevel - effective) >= 0.012 || (effective == 0 && self.audioLevel != 0) {
                            self.audioLevel = effective
                        }
                    },
                    onSpeechStart: { [weak self] in self?.userBeganSpeaking() },
                    onPreview: { [weak self] samples in self?.preview(samples) },
                    onEndpointCandidate: { [weak self] samples in self?.startEndpointCandidate(samples) },
                    onEndpointCandidateRevoked: { [weak self] in self?.discardEndpointCandidate() },
                    onUtteranceAudioReady: { [weak self] samples, end in self?.decode(samples, end: end) }
                ))
                isListening = true
                SoundFeedback.shared.playVoiceStart()
                state = .listening(partialTranscript: "")
                startLiveVision()
            } catch {
                endLive()
                fail("Microphone unavailable. Check your audio input.")
            }
        }
    }

    private func userBeganSpeaking() {
        holdActivityLabel(nil)
        speechID &+= 1
        discardEndpointCandidate()
        beginLatencyTrace()
        beginSpeculation()
        if sharing { Task { [engine] in await engine.pauseLiveObservationForSpeech() } }
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        partialTranscript = ""
        if pendingConfirmation != nil {
            return
        }
        if needsConsent || pendingVisionInstruction != nil {
            dismissToast()
            state = .listening(partialTranscript: "")
            return
        }
        generation &+= 1
        turn?.cancel()
        turn = nil
        localExecutionActive = false
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        dismissToast()
        onClearOverlay?()
        state = .listening(partialTranscript: "")
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "New speech") }
            await inputController.releaseAllHeldInputs()
        }
    }

    private func preview(_ samples: [Float]) {
        guard partialJob == nil else { return }
        let id = speechID
        let trace = latencyTrace
        partialJob = Task {
            let partial = try? await sttProvider.transcribe(samples: samples, languageHint: nil)
            guard !Task.isCancelled, id == speechID else { return }
            partialJob = nil
            if let text = partial?.text, !text.isEmpty {
                trace?.mark(.firstPartial)
                observeSpeculative(text)
                partialTranscript = text
                if pendingConfirmation == nil {
                    state = .listening(partialTranscript: text)
                }
            }
        }
    }

    private static let shareScreenCommands: Set<String> = [
        "compartir pantalla", "comparte pantalla",
        "comparte mi pantalla", "comparte la pantalla",
        "compartir mi pantalla", "compartir la pantalla",
        "activar compartir pantalla", "activa compartir pantalla",
        "empezar a compartir pantalla", "empieza a compartir pantalla",
        "share screen", "share my screen", "start sharing"
    ]

    private static let stopSharingCommands: Set<String> = [
        "dejar de compartir", "deja de compartir",
        "dejar de compartir pantalla", "deja de compartir pantalla",
        "deja de ver mi pantalla", "deja de ver la pantalla",
        "no compartas pantalla", "no compartas mi pantalla",
        "no compartir pantalla", "no compartir", "no compartas",
        "para de compartir", "para de compartir pantalla",
        "stop sharing", "stop sharing screen"
    ]

    private static let cancelCommands: Set<String> = [
        "cancel", "cancel action", "cancelar", "cancela",
        "cancelar accion", "cancelar la accion", "cancela la accion",
        "stop", "para", "detente",
        "no", "no confirmo", "no permitir", "no permitas",
        "denegar", "deniega", "rechazar", "rechaza",
        "abortar", "aborta", "no gracias"
    ]

    private static func normalizeVoiceCommand(_ text: String) -> String {
        let trimSet = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        var normalized = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .trimmingCharacters(in: trimSet)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        normalized = normalized.replacingOccurrences(
            of: #"(?i)^(?:(?:hey|ey|oye|eh|cloudglide|please|por favor|porfa)[,\s]+)+"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"(?i)[,\s]+(?:please|por favor|porfa)$"#,
            with: "",
            options: .regularExpression
        )
        return normalized
            .trimmingCharacters(in: trimSet)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private func decode(_ samples: [Float], end: Double) {
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        let currentSpeechID = speechID
        let confirmSnapshot = pendingConfirmation
        let confirmGenSnapshot = pendingConfirmationGeneration
        let token = generation
        let candidateJob = takeEndpointCandidate(matching: samples)
        let trace = latencyTrace
        trace?.mark(.voiceEnd, at: end)
        trace?.mark(.endpointDetected)
        trace?.annotate("earlyTranscript", candidateJob == nil ? "no" : "reused")
        trace?.annotate("captureChunkMs", String(format: "%.1f", audioCapture.lastCaptureChunkMs))
        if confirmSnapshot == nil {
            state = .thinking(label: "Transcribing")
        }
        decodeTask = Task { [weak self] in
            guard let self else { return }
            var handedToTurn = false
            defer {
                if currentSpeechID == self.speechID { self.decodeTask = nil }
                if !handedToTurn { self.finishLatencyTrace(trace, outcome: "no-turn") }
            }
            do {
                let early = await withTaskCancellationHandler {
                    await candidateJob?.value
                } onCancel: {
                    candidateJob?.cancel()
                }
                let result: STTResult
                if let early {
                    result = early
                } else {
                    result = try await self.sttProvider.transcribe(samples: samples, languageHint: nil)
                }
                guard !Task.isCancelled, currentSpeechID == self.speechID, self.generation == token else { return }
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                trace?.mark(.transcriptFinal)
                trace?.annotate("transcript", text)
                self.finalizeSpeculation(text, trace: trace)
                self.partialTranscript = ""
                guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
                    if self.pendingConfirmation == nil {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                let command = Self.normalizeVoiceCommand(text)
                if VoiceSleepClassifier.shouldStopVoiceSession(text) {
                    self.stopOrPause()
                    return
                }
                if let activePending = self.pendingConfirmation, let activeGen = self.pendingConfirmationGeneration {
                    let matchesPending = confirmSnapshot?.id == activePending.id
                        && confirmGenSnapshot == activeGen
                        && activeGen == self.generation
                    if Self.stopSharingCommands.contains(command) {
                        self.revokeScreen()
                        return
                    }
                    switch ConfirmationIntentClassifier.classify(text, pending: activePending) {
                    case .approve:
                        self.confirmationNeedsClarification = false
                        if matchesPending {
                            self.respondToConfirmation(approved: true, expectedID: activePending.id, expectedGeneration: activeGen)
                        }
                        return
                    case .deny:
                        self.confirmationNeedsClarification = false
                        if matchesPending {
                            self.respondToConfirmation(approved: false, expectedID: activePending.id, expectedGeneration: activeGen)
                        } else {
                            self.pendingConfirmation = nil
                            self.pendingConfirmationGeneration = nil
                            self.cancelExecutionKeepMic()
                            Task { await self.engine.interrupt(reason: "Action canceled") }
                        }
                        return
                    case .ambiguous:
                        // Ask for clarification without executing or cancelling the pending action.
                        self.prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
                        self.confirmationNeedsClarification = true
                        return
                    case .newInstruction:
                        if Self.shareScreenCommands.contains(command) {
                            return
                        }
                        self.confirmationNeedsClarification = false
                        self.pendingConfirmation = nil
                        self.pendingConfirmationGeneration = nil
                        handedToTurn = true
                        self.send(text, voiceMs: MonotonicClock.nowMs() - end, fromVoice: true, trace: trace)
                        return
                    }
                }
                if Self.shareScreenCommands.contains(command) {
                    self.allowScreenForSession(fromVoice: true)
                    return
                }
                if Self.stopSharingCommands.contains(command) {
                    if self.sharing {
                        self.revokeScreen()
                    } else if self.needsConsent || self.pendingVisionInstruction != nil {
                        self.clearConsentState()
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                        self.showAmbientToast("Canceled. Still listening.")
                    } else {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                if Self.cancelCommands.contains(command) {
                    if self.needsConsent || self.pendingVisionInstruction != nil {
                        self.clearConsentState()
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                        self.showAmbientToast("Canceled. Still listening.")
                    } else if self.localExecutionActive || self.turn != nil || self.activeEngineTurnGeneration != nil {
                        self.cancelExecutionKeepMic()
                        Task {
                            await self.engine.interrupt(reason: "Canceled by voice")
                            await self.inputController.releaseAllHeldInputs()
                        }
                    } else {
                        self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    }
                    return
                }
                if (self.needsConsent || self.pendingVisionInstruction != nil),
                   ConfirmationIntentClassifier.classify(text) == .approve {
                    self.showConsentNotice("Screen off")
                    self.state = self.isListening ? .listening(partialTranscript: "") : .idle
                    return
                }
                if ["open keyboard", "text mode", "start typing", "escribir", "abre el teclado", "modo texto"].contains(command) {
                    self.clearConsentState()
                    self.stopOrPause()
                    self.openComposer()
                    return
                }
                handedToTurn = true
                self.send(text, voiceMs: MonotonicClock.nowMs() - end, fromVoice: true, trace: trace)
            } catch {
                guard !Task.isCancelled, currentSpeechID == self.speechID, self.generation == token else { return }
                self.cancelSpeculation()
                if self.pendingConfirmation == nil {
                    self.fail("I couldn't hear that clearly. Try again.")
                }
            }
        }
    }

    private func endLive() {
        sharing = false
        live = false
        stopLiveVision()
    }

    public func stopListening() {
        let wasListening = isListening
        partialJob?.cancel()
        partialJob = nil
        decodeTask?.cancel()
        decodeTask = nil
        audioCapture.stop()
        cancelSpeculation()
        abandonCapturedLatencyTrace(outcome: "stopped")
        isListening = false
        hasAudio = false
        audioLevel = 0
        partialTranscript = ""
        if wasListening { SoundFeedback.shared.playVoiceStop() }
        if case .listening = state { state = .idle }
    }

    private func cancelExecutionKeepMic() {
        holdActivityLabel(nil)
        generation &+= 1
        turn?.cancel()
        turn = nil
        localExecutionActive = false
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        onClearOverlay?()
        state = isListening ? .listening(partialTranscript: "") : .idle
    }

    private func cancelWork(keepMic: Bool = false) {
        holdActivityLabel(nil)
        generation &+= 1
        micStart?.cancel()
        micStart = nil
        microphoneStarting = false
        turn?.cancel()
        turn = nil
        localExecutionActive = false
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        if !keepMic {
            stopListening()
        } else {
            partialJob?.cancel()
            partialJob = nil
            decodeTask?.cancel()
            decodeTask = nil
            cancelSpeculation()
            partialTranscript = ""
        }
        dismissToast()
        onClearOverlay?()
    }

    public func clearConsentState() {
        consentDismissTask?.cancel()
        consentDismissTask = nil
        needsConsent = false
        consentNotice = nil
        pendingVisionInstruction = nil
        pendingVisionVoiceMs = nil
        pendingLocalProgress = nil
    }

    private func showConsentNotice(_ text: String, expireAfterSeconds: UInt64 = 15) {
        consentDismissTask?.cancel()
        consentNotice = text
        let expectedOrder = pendingVisionInstruction
        consentDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: expireAfterSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.isExpanded && self.needsConsent { return }
            if self.pendingVisionInstruction == expectedOrder {
                self.clearConsentState()
            } else {
                self.consentNotice = nil
            }
        }
    }

    public func submitComposerText() {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let activePending = pendingConfirmation, let activeGen = pendingConfirmationGeneration, activeGen == generation {
            switch ConfirmationIntentClassifier.classify(text, pending: activePending) {
            case .approve:
                composerText = ""
                confirmationNeedsClarification = false
                respondToConfirmation(approved: true, expectedID: activePending.id, expectedGeneration: activeGen)
                return
            case .deny:
                composerText = ""
                confirmationNeedsClarification = false
                respondToConfirmation(approved: false, expectedID: activePending.id, expectedGeneration: activeGen)
                return
            case .ambiguous:
                composerText = ""
                prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
                confirmationNeedsClarification = true
                return
            case .newInstruction:
                confirmationNeedsClarification = false
                pendingConfirmation = nil
                pendingConfirmationGeneration = nil
            }
        }
        send(text, voiceMs: nil, fromVoice: false)
    }

    public func allowScreenForSession() {
        allowScreenForSession(fromVoice: false)
    }

    private func allowScreenForSession(fromVoice: Bool) {
        refreshAccess()
        guard permissions.screenRecording && permissions.accessibility else {
            let missing = [permissions.screenRecording ? nil : "Screen Recording", permissions.accessibility ? nil : "Accessibility"]
                .compactMap { $0 }.joined(separator: " and ")
            accessNotice = "Allow \(missing) in System Settings."
            if fromVoice {
                showConsentNotice("Check permissions")
                state = isListening ? .listening(partialTranscript: "") : .idle
            } else {
                openComposer(tab: .access)
            }
            return
        }
        let queuedOrder: String?
        let queuedVoiceMs: Double?
        if fromVoice {
            queuedOrder = pendingVisionInstruction
            queuedVoiceMs = pendingVisionVoiceMs
        } else {
            let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            queuedOrder = typed.isEmpty ? pendingVisionInstruction : typed
            queuedVoiceMs = typed.isEmpty ? pendingVisionVoiceMs : nil
        }
        let progress = queuedOrder == pendingVisionInstruction ? pendingLocalProgress : nil
        sharing = true
        clearConsentState()
        startLiveVision()
        if let order = queuedOrder, !order.isEmpty {
            send(order, voiceMs: queuedVoiceMs, fromVoice: fromVoice, resuming: progress)
        } else {
            if isExpanded { collapseComposer() }
            state = isListening ? .listening(partialTranscript: "") : .idle
        }
    }

    public func revokeScreen() {
        if remembersVision {
            subscriptionVision = false
            UserDefaults.standard.set(false, forKey: "liveSubscriptionVision")
        }
        revokeScreenInternal(silent: false)
    }

    private func revokeScreenInternal(silent: Bool) {
        sharing = false
        clearConsentState()
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        if activeEngineTurnGeneration != nil {
            generation &+= 1
            turn?.cancel()
            turn = nil
            activeEngineTurnGeneration = nil
            onClearOverlay?()
        }
        stopLiveVision()
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "Screen sharing stopped") }
            await inputController.releaseAllHeldInputs()
        }
        if !localExecutionActive {
            state = isListening ? .listening(partialTranscript: "") : .idle
        }
        if !silent {
            showAmbientToast(isListening ? "Sharing stopped. Still listening." : "Screen sharing stopped.")
        }
    }

    private func musicActionLabel(for request: MusicRequest) -> String {
        switch request {
        case .pause: return "Pausing Spotify"
        case .resume: return "Resuming Spotify"
        case .search(let query, _): return "Finding “\(query)”"
        }
    }

    private func send(_ text: String, voiceMs: Double? = nil, fromVoice: Bool = false, resuming: String? = nil, trace: LatencyTrace? = nil) {
        prefersSpanishUI = ConfirmationIntentClassifier.looksSpanish(text)
        confirmationNeedsClarification = false
        cancelWork(keepMic: live)
        clearConsentState()
        let token = generation
        lastTurnWasVoice = fromVoice
        refreshAccess()
        if !fromVoice { composerText = "" }
        accessNotice = nil
        let restoringFocus = isExpanded
        if restoringFocus { collapseComposer() }
        state = .thinking(label: "Understanding")
        turn = Task { [self] in
            defer {
                if token == generation {
                    turn = nil
                    localExecutionActive = false
                    activeEngineTurnGeneration = nil
                }
                finishLatencyTrace(trace, outcome: "ended")
            }
            if await engine.currentState() != .idle { await engine.interrupt(reason: "New instruction") }
            if restoringFocus { try? await Task.sleep(for: .milliseconds(95)) }
            guard token == generation, !Task.isCancelled else { return }

            // Zero-latency native keyboard fast-path (Cmd+F find-in-page & reliable OS shortcuts).
            // Executes locally with AX verification and zero LLM tokens; falls through seamlessly
            // to the visual model whenever a shortcut is not applicable or unverifiable.
            if permissions.accessibility,
               let parsedDirect = DesktopRequest.parse(text) {
                switch parsedDirect {
                case .findInPage, .shortcut:
                    localExecutionActive = true
                    trace?.mark(.routed)
                    trace?.annotate("route", "local")
                    trace?.mark(.actionStarted)
                    state = .acting(label: Self.desktopStatus(parsedDirect))
                    let directReply: String? = await LatencyTrace.$current.withValue(trace) {
                        (try? await AccessibleDesktop.performIfRecognized(
                            text,
                            input: inputController,
                            onMove: { _, _ in },
                            onClick: {}
                        )) ?? nil
                    }
                    localExecutionActive = false
                    guard token == generation, !Task.isCancelled else { return }
                    if let directReply {
                        trace?.mark(.actionConfirmed)
                        finishLatencyTrace(trace, outcome: "succeeded")
                        appendActivity(role: "user", text: text)
                        appendActivity(role: "action", text: directReply)
                        SoundFeedback.shared.playComplete()
                        state = isListening ? .listening(partialTranscript: "") : .idle
                        return
                    }
                    trace?.annotate("route", "local-then-model")
                    state = .thinking(label: "Understanding")
                default:
                    break
                }
            }

            guard !changingProvider, signingIn == nil else {
                fail("Finish connecting your model first.")
                return
            }
            if !sharing && remembersVision && signingIn == nil && permissions.screenRecording && permissions.accessibility {
                sharing = true
                startLiveVision()
                guard token == generation, !Task.isCancelled else { return }
            }
            guard permissions.screenRecording && permissions.accessibility && sharing else {
                pendingVisionInstruction = text
                pendingLocalProgress = resuming
                pendingVisionVoiceMs = voiceMs
                needsConsent = true
                state = isListening ? .listening(partialTranscript: "") : .idle
                if !fromVoice { composerText = text }
                let ready = permissions.screenRecording && permissions.accessibility
                showConsentNotice(ready ? "Screen off" : "Check permissions")
                finishLatencyTrace(trace, outcome: "needs-screen-consent")
                return
            }
            appendActivity(role: "user", text: text)
            await screenService.selectDisplay(Self.pointerDisplayID)
            guard token == generation, !Task.isCancelled else { return }
            activeEngineTurnGeneration = token
            trace?.mark(.routed)
            if let trace, trace.attribute("route") == nil {
                trace.annotate("route", "model")
            }
            let result = await LatencyTrace.$current.withValue(trace) {
                await engine.submitInstruction(text, voiceToIntentMs: voiceMs)
            }
            finishLatencyTrace(trace, outcome: result.cancelled ? "cancelled" : (result.succeeded ? "succeeded" : "failed"))
            guard token == generation else { return }
            activeEngineTurnGeneration = nil
            if !result.cancelled && !result.succeeded {
                let reason = result.finalReply.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reason.isEmpty && reason == lastOverlayReply {
                    // The reply is already shown in the floating on-screen card; do not duplicate it in the island.
                    holdActivityLabel(nil)
                    turn = nil
                    localExecutionActive = false
                    activeEngineTurnGeneration = nil
                    state = isListening ? .listening(partialTranscript: "") : .idle
                } else {
                    if !fromVoice { composerText = text }
                    if reason.contains("Model error") {
                        fail("Couldn't connect to " + selectedModel + ". Check Settings → Agent.")
                    } else if reason.contains("Screen capture") {
                        fail("Screen unavailable. Check Permissions.")
                    } else { fail(reason) }
                }
            } else {
                if result.succeeded && !result.cancelled {
                    SoundFeedback.shared.playComplete()
                }
                if isListening {
                    state = .listening(partialTranscript: "")
                }
            }
            metrics = await engine.metricsSnapshot()
            await refreshMemory()
        }
    }

    private func performDirectedDesktop(
        _ directed: DirectedDesktopRequest,
        token: Int
    ) async throws -> DirectedDesktopExecutionOutcome {
        actor ResolvedApplicationBox {
            private var stored: InstalledApplicationIndex.Application?
            func store(_ app: InstalledApplicationIndex.Application) { stored = app }
            func get() -> InstalledApplicationIndex.Application? { stored }
        }
        let resolvedBox = ResolvedApplicationBox()

        let environment = DirectedDesktopEnvironment(
            isStillActive: { [weak self] in
                await MainActor.run {
                    guard let self else { return false }
                    return self.generation == token && !Task.isCancelled
                }
            },
            resolveApp: { name in
                guard let application = try await InstalledApplicationIndex.shared.resolve(name) else {
                    return nil
                }
                await resolvedBox.store(application)
                let displayName = application.url.deletingPathExtension().lastPathComponent
                return DirectedDesktopResolvedApp(
                    displayName: displayName,
                    bundleID: application.bundleID,
                    bundlePath: application.url.path
                )
            },
            launchApp: { [inputController] resolved in
                guard let application = await resolvedBox.get() else {
                    throw InputControlError.appLaunchFailed(resolved.displayName)
                }
                let running = try await inputController.launchVerifiedApplication(application)
                return await MainActor.run {
                    DirectedDesktopRunningApp(
                        pid: running.processIdentifier,
                        displayName: running.localizedName ?? resolved.displayName,
                        bundleID: running.bundleIdentifier ?? "",
                        isActive: running.isActive,
                        isTerminated: running.isTerminated
                    )
                }
            },
            frontmostApp: {
                await MainActor.run {
                    guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
                    return DirectedDesktopRunningApp(
                        pid: front.processIdentifier,
                        displayName: front.localizedName ?? "",
                        bundleID: front.bundleIdentifier ?? "",
                        isActive: front.isActive,
                        isTerminated: front.isTerminated
                    )
                }
            },
            isAccessibilityTrusted: {
                AXIsProcessTrusted()
            },
            onStatusChange: { [weak self] label in
                await MainActor.run {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.state = .acting(label: label)
                }
            },
            performAction: { [weak self] request, expectedApp in
                guard let self else { throw CancellationError() }
                return try await self.performDirectedAccessibleAction(
                    request,
                    expectedApp: expectedApp,
                    token: token
                )
            }
        )

        return try await DirectedDesktopExecutor.execute(
            directed,
            environment: environment
        )
    }

    private func performDirectedAccessibleAction(
        _ request: DirectedDesktopRequest,
        expectedApp: DirectedDesktopRunningApp,
        token: Int
    ) async throws -> DirectedDesktopActionAttempt {
        guard generation == token, !Task.isCancelled else {
            throw CancellationError()
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == expectedApp.pid,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !front.isTerminated,
              front.bundleIdentifier == expectedApp.bundleID else {
            return .notDispatched(emittedVisualPreview: false)
        }

        @MainActor
        final class PreviewFlag {
            var shown = false
        }
        let previewFlag = PreviewFlag()
        let action = request.action
        let reply = try await AccessibleDesktop.performIfRecognized(
            request.actionCommand,
            input: inputController,
            onMove: { [weak self] point, label in
                previewFlag.shown = true
                guard let self, self.generation == token, !Task.isCancelled else { return }
                switch action {
                case .point(_, _, false):
                    self.showTargetRing(at: point, label: label)
                case .point(_, _, true), .click:
                    self.onCursorMoveRequested?(point, label, true)
                default:
                    break
                }
            },
            onClick: { [weak self] in
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.onClickCompleted?()
            }
        )

        guard generation == token, !Task.isCancelled else {
            throw CancellationError()
        }
        if let reply {
            return .completed(reply)
        }
        return .notDispatched(emittedVisualPreview: previewFlag.shown)
    }

    private func performLocal(_ intent: LocalIntent, fromVoice: Bool) async throws -> String? {
        switch intent {
        case .inspectDesktop:
            guard permissions.screenRecording, permissions.accessibility else {
                accessNotice = "Allow access to " + [permissions.screenRecording ? nil : "Screen Recording", permissions.accessibility ? nil : "Accessibility"].compactMap { $0 }.joined(separator: " and ")
                if !fromVoice { openComposer(tab: .access) }
                return accessNotice
            }
            let frame = try await screenService.captureFreshFrame()
            let access = PermissionsManager.currentStatus()
            let ax = access.accessibility ? "Accessibility allowed" : "Accessibility off"
            let mic = access.microphone == "authorized" ? "Microphone allowed" : "Microphone off"
            return "Local capture \(frame.imageWidth) × \(frame.imageHeight) · \(ax) · \(mic)"
        case .locatePointer:
            guard let point = CGEvent(source: nil)?.location else { return nil }
            let p = Point2D(x: point.x, y: point.y)
            guard showTargetRing(at: p, label: "Your cursor", ttlSeconds: 3) else { return nil }
            return "Your cursor"
        case .youtube(let query):
            state = .acting(label: query.isEmpty ? "Opening YouTube" : "YouTube · \(query)")
            try Task.checkCancellation()
            return try await BrowserLauncher.openYouTube(query: query)
        case .launch(let name):
            guard let application = try await InstalledApplicationIndex.shared.resolve(name) else { return nil }
            let app = application.url.deletingPathExtension().lastPathComponent
            state = .acting(label: "Opening \(app)")
            try Task.checkCancellation()
            let running = try await inputController.launchVerifiedApplication(application)
            try Task.checkCancellation()
            return "\(running.localizedName ?? app) is active"
        }
    }

    private static func desktopStatus(_ request: DesktopRequest) -> String {
        switch request {
        case .click(let name, _): return "Clicking \(name)"
        case .point(let name, _, let move): return move ? "Moving to \(name)" : "Pointing to \(name)"
        case .typeText: return NSWorkspace.shared.frontmostApplication?.localizedName.map { "Typing in \($0)" } ?? "Typing"
        case .scroll(let direction, _):
            switch direction {
            case .up: return "Scrolling up"
            case .down: return "Scrolling down"
            case .left: return "Scrolling left"
            case .right: return "Scrolling right"
            }
        case .shortcut(let shortcut):
            switch shortcut {
            case .copy: return "Copying selection"
            case .selectAll: return "Selecting all"
            case .nextTab, .previousTab: return "Switching tabs"
            case .newTab: return "Opening new tab"
            case .closeTab: return "Closing tab"
            case .reload: return "Reloading page"
            case .addressBar: return "Focusing address bar"
            case .goBack: return "Going back"
            case .goForward: return "Going forward"
            case .save: return "Saving"
            case .zoomIn: return "Zooming in"
            case .zoomOut: return "Zooming out"
            case .tabKey, .shiftTabKey: return "Moving focus"
            case .escape: return "Pressing Escape"
            case .undo: return "Undoing"
            case .redo: return "Redoing"
            case .find: return "Opening Find"
            }
        case .findInPage(let query):
            return "Finding \"\(query)\""
        }
    }

    @discardableResult
    private func showTargetRing(at point: Point2D, label: String?, ttlSeconds: Double = 4.0) -> Bool {
        let displays = ScreenCaptureService.enumerateDisplays()
        guard let screen = displays.first(where: {
            point.x >= $0.cgBounds.minX && point.x < $0.cgBounds.maxX &&
            point.y >= $0.cgBounds.minY && point.y < $0.cgBounds.maxY
        }) ?? displays.first(where: {
            point.x >= $0.cgBounds.minX && point.x <= $0.cgBounds.maxX &&
            point.y >= $0.cgBounds.minY && point.y <= $0.cgBounds.maxY
        }) else { return false }
        let local = Point2D(x: point.x - screen.cgBounds.minX, y: point.y - screen.cgBounds.minY)
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = (trimmed?.isEmpty == false) ? trimmed : nil
        let annotation = ScreenAnnotation(
            kind: .targetRing,
            point: local,
            label: cleanLabel,
            colorHex: "#F7E4AC",
            ttlSeconds: ttlSeconds
        )
        onAnnotationsChanged?([annotation], screen, (Int(screen.cgBounds.width), Int(screen.cgBounds.height)))
        return true
    }

    private func fail(_ message: String) {
        holdActivityLabel(nil)
        turn = nil
        localExecutionActive = false
        activeEngineTurnGeneration = nil
        state = isListening ? .listening(partialTranscript: "") : .idle
        appendActivity(role: "system", text: message)
        showAmbientToast(String(message.prefix(180)))
    }

    public func stopOrPause() {
        endLive()
        cancelWork()
        clearConsentState()
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        activeEngineTurnGeneration = nil
        lastOverlayReply = nil
        localExecutionActive = false
        state = .idle
        Task {
            if await engine.currentState() != .idle { await engine.interrupt(reason: "Stopped") }
            await inputController.releaseAllHeldInputs()
        }
    }

    public func respondToConfirmation(approved: Bool) {
        guard let pending = pendingConfirmation, let expectedGen = pendingConfirmationGeneration else { return }
        respondToConfirmation(approved: approved, expectedID: pending.id, expectedGeneration: expectedGen)
    }

    private func respondToConfirmation(approved: Bool, expectedID: String, expectedGeneration: Int) {
        guard let current = pendingConfirmation,
              current.id == expectedID,
              pendingConfirmationGeneration == expectedGeneration,
              generation == expectedGeneration else { return }
        pendingConfirmation = nil
        pendingConfirmationGeneration = nil
        let wasExpanded = isExpanded
        if wasExpanded { collapseComposer() }
        Task { [weak self] in
            if approved && wasExpanded { try? await Task.sleep(for: .milliseconds(120)) }
            guard let self, self.generation == expectedGeneration else { return }
            await self.engine.respondToConfirmation(approved: approved, id: expectedID)
        }
    }

    // MARK: - Providers & In-App Subscription Connect (T3 Code Compatible)

    public struct SubscriptionProviderItem: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let subtitle: String
        public let defaultModel: String
        public let fallbackModels: [String]
        public let cliName: String
        public let loginArgs: [String]
        public let usesTerminalLogin: Bool
    }

    public static let allSubscriptionProviders: [SubscriptionProviderItem] = [
        SubscriptionProviderItem(
            id: "claude-subscription",
            title: "Claude",
            subtitle: "Claude Code CLI",
            defaultModel: "sonnet",
            fallbackModels: ["sonnet", "haiku", "opus"],
            cliName: "claude",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "codex-subscription",
            title: "ChatGPT",
            subtitle: "Codex app-server",
            defaultModel: "gpt-6.2-sol",
            fallbackModels: ["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6-luna"],
            cliName: "codex",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-opencode",
            title: "OpenCode",
            subtitle: "OpenCode ACP",
            defaultModel: "opencode/nemotron-3.5-super-vl-free",
            fallbackModels: [
                "opencode/nemotron-3.5-super-vl-free",
                "opencode/big-pickle",
                "opencode/deepseek-v4.1-flash-free",
                "opencode/mimo-v2.6-flash-free"
            ],
            cliName: "opencode",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: true
        ),
        SubscriptionProviderItem(
            id: "acp-antigravity",
            title: "Antigravity",
            subtitle: "Gemini 4 & Claude ACP",
            defaultModel: "gemini-4-neon-low",
            fallbackModels: [
                "gemini-4-neon-low",
                "gemini-4-neon-medium",
                "gemini-4-neon-high",
                "gemini-4-carbon-medium",
                "claude-sonnet-5-5-low",
                "claude-sonnet-5-5-medium"
            ],
            cliName: "agy",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-cursor",
            title: "Cursor",
            subtitle: "Cursor Agent ACP",
            defaultModel: "default",
            fallbackModels: ["default", "auto", "sonnet-4.5", "gpt-5"],
            cliName: "cursor-agent",
            loginArgs: ["login"],
            usesTerminalLogin: false
        ),
        SubscriptionProviderItem(
            id: "acp-devin",
            title: "Devin",
            subtitle: "Devin ACP",
            defaultModel: "default",
            fallbackModels: ["default"],
            cliName: "devin",
            loginArgs: ["auth", "login"],
            usesTerminalLogin: false
        )
    ]

    public var subscriptionProviders: [SubscriptionProviderItem] {
        Self.allSubscriptionProviders
    }

    public func providerHealth(for id: String) -> ProviderHealth? {
        providerHealths.first { $0.providerID == id }
    }

    public func modelsForProvider(_ item: SubscriptionProviderItem) -> [String] {
        if let discovered = providerHealth(for: item.id)?.capabilities.availableModels, !discovered.isEmpty {
            return discovered
        }
        return item.fallbackModels
    }

    public func refreshDiagnostics() async {
        refreshAccess()
        let epoch = providerEpoch
        let (best, healths) = await ProviderRegistry.selectBestProvider(
            preferredID: selectedProviderID,
            preferredModel: selectedModel
        )
        guard epoch == providerEpoch else { return }
        self.providerHealths = healths
        self.hasCheckedDiagnostics = true
        self.hasOpenAIAPIKey = APIKeyKeychainStore.resolveOpenAIKey() != nil
        self.refreshVoiceModels()
        self.sttAvailable = await sttProvider.isAvailable()
        self.metrics = await engine.metricsSnapshot()

        // Zero-setup auto-detection: outside the Welcome Assistant (where the user explicitly confirms
        // detected subscriptions), switch automatically to the first signed-in subscription.
        let currentAvailable = healths.first(where: { $0.providerID == selectedProviderID })?.available ?? false
        let bestHealth = healths.first(where: { $0.providerID == best.capabilities.providerID })
        if allowsProviderAutoSwitch,
           !showingWelcome,
           epoch == providerEpoch,
           selectedProviderID != OpenCodeGoProvider.id,
           DirectAPI(rawValue: selectedProviderID) == nil,
           best.capabilities.authMode == .subscriptionCLI,
           !currentAvailable,
           !changingProvider,
           signingIn == nil,
           bestHealth?.available == true,
           best.capabilities.providerID != selectedProviderID {
            selectProvider(
                id: best.capabilities.providerID,
                model: bestHealth?.capabilities.defaultModel ?? best.capabilities.defaultModel
            )
        }
    }

    public func selectProvider(id: String, model: String) {
        if sharing || needsConsent || pendingVisionInstruction != nil {
            revokeScreenInternal(silent: true)
        }
        UserDefaults.standard.set(id, forKey: "provider")
        UserDefaults.standard.set(model, forKey: "model")
        if id == "acp-custom" {
            UserDefaults.standard.set(customACPCommand, forKey: "customACPCommand")
        }
        providerEpoch &+= 1
        let epoch = providerEpoch
        changingProvider = true
        selectedProviderID = id
        selectedModel = model
        let newProvider = ProviderRegistry.makeProvider(
            id: id,
            model: model,
            customACPCommand: customACPCommand,
            customACPName: customACPName
        )
        let previousProvider = activeProvider
        activeProvider = newProvider
        Task {
            await previousProvider.shutdown()
            guard epoch == providerEpoch else { return }
            await engine.setProvider(newProvider)
            Task(priority: .utility) { await newProvider.warmUp() }
            guard epoch == providerEpoch else { return }
            changingProvider = false
            if remembersVision, live, isListening, permissions.screenRecording, permissions.accessibility {
                sharing = true
                startLiveVision()
            }
            if let api = DirectAPI(rawValue: id), !storedDirectKeys.contains(id), !usesEnvironmentKey(api) {
                loginMessage = api.title + " disconnected. Choose another agent or reconnect."
            } else if id == "openai-api" && !hasOpenAIAPIKey {
                loginMessage = "OpenAI disconnected. Choose another agent or reconnect."
            } else if id == "openai-api" && ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.isEmpty == false {
                loginMessage = "OpenAI is using OPENAI_API_KEY from the environment."
            } else if id == OpenCodeGoProvider.id && !hasGoKey {
                loginMessage = "Go key removed. Choose another agent or reconnect."
            } else {
                loginMessage = "Now using " + model
            }
        }
    }

    @Published public private(set) var signingIn: String?
    @Published public private(set) var loginMessage: String?
    private var loginTask: Task<Void, Never>?

    public func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        signingIn = nil
        loginMessage = nil
    }

    /// Let each provider own the OAuth exchange and its credential store.
    public func launchSubscriptionLogin(for providerID: String) {
        guard let item = Self.allSubscriptionProviders.first(where: { $0.id == providerID }) else { return }
        guard let path = CancellableProcess.findExecutable(item.cliName) else {
            loginMessage = "Install \(item.cliName) CLI to connect \(item.title)."
            return
        }
        cancelLogin()
        if sharing || needsConsent || pendingVisionInstruction != nil {
            revokeScreenInternal(silent: true)
        }

        if item.usesTerminalLogin {
            let escapedCmd = ([path] + item.loginArgs)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            let script = """
            tell application "Terminal"
                activate
                do script "\(escapedCmd)"
            end tell
            """
            let appleScript = NSAppleScript(source: script)
            var errorDict: NSDictionary?
            appleScript?.executeAndReturnError(&errorDict)
            loginMessage = "Complete \(item.title) sign-in in Terminal, then switch back to refresh models."
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await refreshDiagnostics()
            }
            return
        }

        signingIn = providerID
        loginMessage = "Finish signing in through your browser. \(item.title) CLI keeps your credentials."
        loginTask = Task {
            defer { if !Task.isCancelled { signingIn = nil } }
            do {
                let result = try await CancellableProcess.run(executablePath: path, arguments: item.loginArgs, timeoutSeconds: 240)
                guard !Task.isCancelled else { return }
                await refreshDiagnostics()
                guard !Task.isCancelled else { return }
                let ok = result.exitCode == 0 && providerHealths.contains { $0.providerID == providerID && $0.available }
                loginMessage = ok ? "Connected \(item.title)." : "Account not verified. Try reconnecting."
                if ok {
                    let chosenModel = modelsForProvider(item).first ?? item.defaultModel
                    selectProvider(id: providerID, model: chosenModel)
                    if showingWelcome {
                        advanceAfterAgentSelection()
                    }
                }
            } catch {
                if !Task.isCancelled { loginMessage = "Couldn't start \(item.title) sign-in." }
            }
        }
    }

    // MARK: - Memory Inspection, Edit & Forget

    public func refreshMemory() async {
        do {
            preferenceNotes = try await memoryStore.listNotes(scope: .preference)
            globalNotes = try await memoryStore.listNotes(scope: .global)
            recentTasks = try await memoryStore.listTasks(limit: 12)
            if let task = await engine.currentTaskRecord() {
                activeTaskTitle = task.title
                taskNotes = try await memoryStore.listNotes(scope: .task(task.id))
            } else if let latest = recentTasks.first {
                taskNotes = try await memoryStore.listNotes(scope: .task(latest.id))
            }
        } catch {
            appendActivity(role: "system", text: "Memory load error: \(error.localizedDescription)")
        }
    }

    public func addMemoryEntry() {
        let k = newMemoryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = newMemoryValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !v.isEmpty else { return }
        newMemoryKey = ""
        newMemoryValue = ""

        Task {
            do {
                let scope: MemoryScope
                switch newMemoryScope {
                case "global": scope = .global
                case "task":
                    let taskID = (await engine.currentTaskRecord())?.id ?? recentTasks.first?.id ?? 1
                    scope = .task(taskID)
                default: scope = .preference
                }
                _ = try await memoryStore.upsertNote(scope: scope, key: k, content: v)
                await refreshMemory()
            } catch {
                appendActivity(role: "system", text: error.localizedDescription)
            }
        }
    }

    public func forgetMemory(_ record: MemoryRecord) {
        Task {
            try? await memoryStore.forgetNote(id: record.id)
            await refreshMemory()
        }
    }

    public func clearMemoryScope(_ scope: MemoryScope) {
        Task {
            try? await memoryStore.clearScope(scope)
            await refreshMemory()
        }
    }

    // MARK: - Event Handling

    fileprivate func handleEngineEvent(_ event: TurnEvent) {
        let isCurrentTurn = activeEngineTurnGeneration == generation
        switch event {
        case .stateChanged(let newState):
            guard isCurrentTurn else { return }
            if case .idle = newState, isListening {
                self.state = .listening(partialTranscript: "")
            } else {
                self.state = newState
            }
            if case .awaitingConfirmation(let c) = newState {
                if self.pendingConfirmation?.id != c.id {
                    self.pendingConfirmation = c
                    self.pendingConfirmationGeneration = self.generation
                    self.confirmationNeedsClarification = false
                }
            } else {
                self.pendingConfirmation = nil
                self.pendingConfirmationGeneration = nil
                self.confirmationNeedsClarification = false
            }
        case .partialTranscript(let text):
            self.partialTranscript = text
        case .finalTranscript:
            break
        case .modelDecision(let decision, let latencyMs):
            guard isCurrentTurn else { return }
            if let title = decision.taskTitle, !title.isEmpty {
                self.activeTaskTitle = title
            }
            let reply = decision.spokenReply.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                appendActivity(role: "assistant", text: reply, detail: "\(Int(latencyMs)) ms")
            }
        case .actionStarted(let action, let screenPoint):
            guard isCurrentTurn else { return }
            if let pt = screenPoint {
                let chip = action.reason.isEmpty ? action.kind.rawValue : String(action.reason.prefix(34))
                let hasExplicitCoords = action.x != nil && action.y != nil
                let moves = hasExplicitCoords && [.click, .doubleClick, .rightClick, .drag, .move].contains(action.kind)
                onCursorMoveRequested?(pt, chip, moves)
            }
            appendActivity(role: "action", text: action.reason.isEmpty ? action.kind.rawValue : action.reason)
        case .actionCompleted(let outcome):
            guard isCurrentTurn else { return }
            if outcome.succeeded, [.click, .rightClick, .doubleClick].contains(outcome.kind) { onClickCompleted?() }
            if !outcome.succeeded { onClearOverlay?() }
        case .annotationsUpdated(let annotations, let display, let imageSize):
            guard isCurrentTurn else { return }
            onAnnotationsChanged?(annotations, display, imageSize)
        case .staleFrameDetected:
            onClearOverlay?()
        case .spokenOutput(let text):
            guard isCurrentTurn else { return }
            let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reply.isEmpty, reply != lastOverlayReply else { return }
            lastOverlayReply = reply
            dismissToast()
            onCursorChatBubble?(reply)
        case .interrupted:
            onClearOverlay?()
        case .confirmationRequired(let pending):
            guard isCurrentTurn else { return }
            self.pendingConfirmation = pending
            self.pendingConfirmationGeneration = self.generation
            self.state = .awaitingConfirmation(pending)
            if !self.live && !self.lastTurnWasVoice {
                openComposer()
            }
        case .log: break
        }
    }

    private func showAmbientToast(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastOverlayReply else { return }
        toastDismissTask?.cancel()
        ambientToast = trimmed
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 5_500_000_000)
            if !Task.isCancelled {
                self.ambientToast = nil
            }
        }
    }

    private func appendActivity(role: String, text: String, detail: String? = nil) {
        activity.append(ActivityEntry(role: role, text: text, detail: detail))
        if activity.count > 40 {
            activity.removeFirst(activity.count - 40)
        }
    }
}

private final class BridgeListener: TurnEventListener, @unchecked Sendable {
    weak var owner: CloudglideViewModel?
    init(owner: CloudglideViewModel) { self.owner = owner }
    func onEvent(_ event: TurnEvent) async {
        await MainActor.run { [weak owner] in
            owner?.handleEngineEvent(event)
        }
    }
}
