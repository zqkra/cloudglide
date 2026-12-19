import SwiftUI
import AppKit
import CloudglideCore
import CloudglideProviders
import CloudglideMacOS

/// A single source of truth for the Settings switch and both AppKit menus.
@MainActor public final class DockVisibility: ObservableObject {
    public static let shared = DockVisibility()
    private static let key = "hideDockIcon"
    @Published public private(set) var isHidden = false

    private init() {}

    public func restore(in app: NSApplication) {
        let hidden = UserDefaults.standard.bool(forKey: Self.key)
        app.setActivationPolicy(hidden ? .accessory : .regular)
        isHidden = app.activationPolicy() == .accessory
    }

    public func setHidden(_ hidden: Bool) {
        guard NSApp.setActivationPolicy(hidden ? .accessory : .regular) else {
            NSSound.beep()
            return
        }
        isHidden = hidden
        UserDefaults.standard.set(hidden, forKey: Self.key)
    }
}

@MainActor private final class WelcomeEffects: ObservableObject {
    @Published var arriving = false
    @Published var shimmering = false
}

public struct FloatingIslandView: View {
    @ObservedObject public var vm: CloudglideViewModel
    @AppStorage(ReleaseUpdate.automaticPreference) private var installUpdatesAutomatically = false
    @ObservedObject private var dockVisibility = DockVisibility.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Namespace private var welcomeSelection
    @StateObject private var welcome = WelcomeEffects()

    public init(vm: CloudglideViewModel) { self.vm = vm }

    private var busy: Bool {
        switch vm.state {
        case .thinking, .acting, .verifying, .awaitingConfirmation: true
        default: false
        }
    }
    private var active: Bool { busy || vm.isListening || vm.microphoneStarting }
    private var compactConfirmation: PendingConfirmation? { vm.isExpanded ? nil : vm.pendingConfirmation }
    private var compactConsent: String? { (vm.isExpanded || compactConfirmation != nil) ? nil : vm.consentNotice }
    private var reply: String? { (vm.isExpanded || compactConfirmation != nil || compactConsent != nil) ? nil : vm.ambientToast }
    private var simpleDock: Bool {
        !vm.isExpanded && compactConfirmation == nil && reply == nil && compactConsent == nil
    }

    private var launcher: Bool { simpleDock && !active && !vm.sharing }
    private var hovering: Bool { launcher && vm.hovered && !vm.isDraggingIsland }
    private var working: Bool { simpleDock && busy }

    private var voiceStage: Bool {
        vm.isExpanded && vm.showingWelcome && vm.onboardingStep == .voice
    }

    private var pearl: LinearGradient {
        LinearGradient(colors: [.white, Color(red: 0.78, green: 0.92, blue: 1),
                                Color(red: 0.87, green: 0.98, blue: 0.95), .white],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var label: String {
        if let compactConsent { return compactConsent }
        switch vm.state {
        case .idle: return vm.recentActivityLabel ?? (vm.isListening ? "Listening" : "Ready")
        case .listening: return vm.recentActivityLabel ?? (vm.hasAudio ? "Listening" : "Getting ready")
        case .thinking(let s): return s
        case .acting(let s): return s
        case .verifying: return "Checking"
        case .awaitingConfirmation: return "Review action"
        case .paused: return "Paused"
        case .error: return "Needs attention"
        }
    }

    // Keep the stop target still as recognition, actions and verification alternate.
    private var width: CGFloat {
        if vm.isExpanded { return 544 }
        if compactConfirmation != nil { return 524 }
        if reply != nil { return 414 }
        if compactConsent != nil { return 344 }
        if launcher { return 240 }
        return 146
    }
    private var height: CGFloat {
        if !vm.isExpanded {
            if compactConfirmation != nil { return 124 }
            if reply != nil || compactConsent != nil { return 76 }
            if launcher { return 40 }
            return 44
        }
        if vm.showingWelcome { return 348 }
        if vm.pendingConfirmation != nil { return 212 }
        if vm.selectedTab != .live { return 328 }
        let base: CGFloat = vm.needsConsent ? 212 : (vm.activity.isEmpty ? 128 : 176)
        return base + ComposerField.height(vm.composerText) - 30
    }

    private var cornerRadius: CGFloat {
        if vm.isExpanded { return 30 }
        if compactConfirmation != nil || reply != nil { return 26 }
        return height / 2
    }

    public var body: some View {
        GeometryReader { panel in
            // AppKit keeps the expanded host during the collapse animation.
            dock(panelHeight: panel.size.height)
        }
    }

    private func dock(panelHeight: CGFloat) -> some View {
        let nearTop = vm.islandNearTopEdge
        let expandedAnchor: Alignment = vm.islandExpandedAnchorTop ? .top : .bottom
        let anchor: Alignment = (vm.isExpanded || panelHeight > 216) ? expandedAnchor : (nearTop ? .top : .bottom)
        // Keep the 44 pt active dock centered on the 40 pt launcher.
        let extra = simpleDock ? (height - 40) / 2 : 0
        let inset: CGFloat = vm.isExpanded || panelHeight > 216 ? 6 : (nearTop ? 90 : 86)
        let animation: Animation? = reduceMotion ? nil : .smooth(duration: 0.32)
        let snapped = vm.isDraggingIsland && vm.isSnappedToCenter
        return ZStack(alignment: anchor) {
            Group {
                if vm.isExpanded {
                    editor
                        .frame(width: 544, height: height, alignment: anchor)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: anchor == .top ? -8 : 8)))
                } else {
                    compact.frame(width: width, height: height).transition(.opacity)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .background {
                IslandSurface(radius: cornerRadius, awake: launcher || active || vm.isDraggingIsland)
                    .shadow(color: .black.opacity(simpleDock ? 0.18 : 0), radius: 7, y: 3)
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(.white.opacity(snapped ? 0.42 : hovering ? 0.15 : 0), lineWidth: 1)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
                            .allowsHitTesting(false)
                    }
            }
            .overlay(alignment: .center) {
                if simpleDock || voiceStage {
                    // This layer never changes parent as the dock contracts.
                    IslandMark(active: active || vm.sharing || hovering, listening: vm.isListening,
                               level: vm.audioLevel, floating: true, working: working || (voiceStage && welcome.arriving))
                        .scaleEffect(launcher ? 0.72 : voiceStage ? (welcome.arriving ? 1.65 : 1.28) : 1)
                        .background {
                            if voiceStage && !welcome.arriving { voiceHalo }
                        }
                        .offset(x: launcher ? 24 - width / 2 : 0,
                                y: voiceStage ? (welcome.arriving ? 0 : -32) : working ? (nearTop ? 56 : -56) : 0)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.34), value: welcome.arriving)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.48), value: working)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
        }
        .animation(animation, value: launcher)
        .animation(animation, value: width)
        .animation(animation, value: height)
        .animation(animation, value: vm.selectedTab)
        .animation(animation, value: active)
        .animation(animation, value: working)
        .animation(animation, value: vm.sharing)
        .animation(animation, value: compactConfirmation?.id)
        .animation(animation, value: compactConsent)
        .frame(minWidth: 240, minHeight: 50, alignment: anchor)
        .overlay(alignment: nearTop ? .bottomLeading : .topLeading) {
            if launcher && (hovering || (voiceOver && !vm.isDraggingIsland)) {
                Button { vm.hideToBackground() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.85))
                        .frame(width: 18, height: 18)
                        .background(Color(white: 0.16).opacity(reduceTransparency ? 1 : 0.96), in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(contrast == .increased ? 0.75 : 0.25)) }
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(IslandControlStyle())
                .help("Hide to menu bar · ⌘G")
                .accessibilityLabel("Hide to background")
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
        .contentShape(Rectangle())
        .contextMenu {
            if !vm.isExpanded && compactConfirmation == nil {
                if vm.isListening || vm.microphoneStarting {
                    Button("Stop Listening", systemImage: "mic.slash") { vm.stopOrPause() }
                } else {
                    Button("Talk", systemImage: "mic") { vm.toggleVoiceListening() }
                }
                Button("Type", systemImage: "keyboard") { vm.openComposer() }
                Divider()
                Button("Settings…", systemImage: "gearshape") { vm.openSettings() }
                Button("Center Island", systemImage: "align.horizontal.center") { vm.centerIsland() }
                Divider()
                Button("Hide to Background", systemImage: "eye.slash") { vm.hideToBackground() }
            }
        }
        .onHover { inside in
            guard inside != vm.hovered else { return }
            vm.hovered = inside
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: anchor)
        .padding(anchor == .top ? .top : .bottom, inset - extra)
        .preferredColorScheme(.dark)
        .tint(.white)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }

    private var launcherControls: some View {
        ZStack {
            Button { vm.openComposer() } label: {
                Text("Control your Mac")
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
                    .frame(width: 144, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("Open the composer.")

            Button { vm.toggleVoiceListening() } label: {
                Image(systemName: "mic")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(contrast == .increased ? 0.22 : 0.11), in: Circle())
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(IslandControlStyle())
            .accessibilityLabel("Start listening")
            .help("Talk")
            .offset(x: width / 2 - 24)
        }
    }

    private var mark: some View {
        IslandMark(active: active || vm.sharing,
                   listening: vm.isListening, level: vm.audioLevel, floating: !vm.isExpanded && compactConfirmation == nil)
    }

    @ViewBuilder
    private var statusIndicators: some View {
        if vm.isListening || vm.microphoneStarting {
            Image(systemName: "mic.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 1, green: 0.84, blue: 0.62))
                .accessibilityLabel(vm.isListening ? "Microphone on" : "Starting microphone")
        }
        if compactConsent != nil {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        } else if vm.sharing {
            Image(systemName: "display")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(red: 1, green: 0.88, blue: 0.75))
                .symbolEffect(.pulse, options: .nonRepeating, value: reduceMotion ? 0 : vm.observationCount)
                .accessibilityLabel("Sharing screen with \(vm.selectedModel)")
                .help("Sharing with \(vm.activeAgentDisplayName) · \(vm.selectedModel)")
        }
    }

    @ViewBuilder
    private var compact: some View {
        if let request = compactConfirmation {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    mark
                    Text("Confirm in \(request.targetApp)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    statusIndicators
                    icon("stop.fill", "Stop · Esc", action: vm.stopOrPause)
                }
                Text(request.action.reason.isEmpty || request.action.isFileDrop ? request.riskReason : request.action.reason)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(2)
                HStack(spacing: 14) {
                    if vm.isListening {
                        Text(vm.confirmationVoiceHint)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("Cancel") { vm.respondToConfirmation(approved: false) }
                    primary("Allow") { vm.respondToConfirmation(approved: true) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            // Anchor the glyph independently of the controls during the spring.
            let engaged = active || vm.sharing
            let notice = reply ?? compactConsent
            let sideOffset = width / 2 - 22
            HStack(spacing: 9) {
                if let notice {
                    mark
                    Text(notice).font(.system(size: 13, weight: .medium))
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                } else if launcher {
                    Color.clear
                } else {
                    Text("Working")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.89))
                        .fixedSize()
                        .opacity(working ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.1).delay(working ? 0.22 : 0), value: working)
                        .accessibilityHidden(!working)
                }
            }
                .padding(.leading, notice != nil && engaged ? 40 : 0)
                .padding(.trailing, notice != nil ? 45 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(LongPressGesture(minimumDuration: 0.38, maximumDistance: 6)
                    .exclusively(before: TapGesture())
                    .onEnded { value in
                        switch value {
                        case .first: vm.openComposer()
                        case .second: activateForm()
                        }
                    })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reply ?? label)
                .accessibilityHint("Open the composer.")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { activateForm() }
                .accessibilityAction(named: "Type a message") { vm.openComposer() }
                .accessibilityHidden(launcher)
                .overlay {
                    if launcher { launcherControls }
                    // Keep these layers mounted. A newly inserted trailing control
                    // would start at the final width and cross the clipping mask.
                    sessionControl
                        .modifier(DockEdge(offset: -sideOffset, engaged: engaged, reduced: reduceMotion))
                        .allowsHitTesting(engaged)
                        .accessibilityHidden(!engaged)
                    icon("stop.fill", "Stop · Esc", action: vm.stopOrPause)
                        .modifier(DockEdge(offset: sideOffset, engaged: engaged, reduced: reduceMotion))
                        .allowsHitTesting(engaged)
                        .accessibilityHidden(!engaged)
                    if !engaged && reply != nil {
                        icon("xmark", "Dismiss", action: vm.dismissToast)
                            .offset(x: sideOffset)
                    }
                }
                .padding(.horizontal, 4)
        }
    }

    private var sessionControl: some View {
        let mic = vm.isListening || vm.microphoneStarting
        let detail = vm.sharing ? "Sharing with " + vm.selectedModel : "Session settings"
        let description = mic ? "Microphone on. " + detail : detail
        return Button { vm.openSettings(tab: .access) } label: {
            ZStack {
                Circle().fill(.white.opacity(0.085))
                if vm.sharing {
                    Image(systemName: "display")
                        .font(.system(size: 13, weight: .medium))
                        .offset(x: mic ? -1 : 0, y: mic ? -1 : 0)
                }
                if mic {
                    Image(systemName: "mic.fill")
                        .font(.system(size: vm.sharing ? 9 : 13, weight: .semibold))
                        .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.66))
                        .frame(width: 11, height: 13)
                        .background(vm.sharing ? Color(white: 0.17) : .clear, in: Capsule())
                        .offset(x: vm.sharing ? 6 : 0, y: vm.sharing ? 4 : 0)
                } else if !vm.sharing {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .medium))
                }
            }
            .frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .accessibilityLabel(description)
        .buttonStyle(IslandControlStyle())
        .help(description)
    }

    private func activateForm() {
        if reply != nil { vm.dismissToast() }
        else if compactConsent != nil { vm.openComposer(tab: vm.needsConsent ? .live : .access) }
        else if active || vm.sharing { vm.openComposer() }
        else { vm.toggleVoiceListening() }
    }

    private var micButton: some View {
        let activeMic = vm.isListening || vm.microphoneStarting
        let title = vm.isListening
            ? "Microphone on · Stop"
            : (vm.voiceShortcut.map { "Talk · " + $0 } ?? "Talk")
        return icon(vm.isListening ? "mic.slash.fill" : "mic.fill", title, highlighted: activeMic, tint: Color(red: 1, green: 0.84, blue: 0.62), action: vm.toggleVoiceListening)
    }

    private func icon(_ symbol: String, _ title: String, highlighted: Bool = false, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(highlighted ? tint : .white)
                .frame(width: 30, height: 30)
                .background(highlighted ? tint.opacity(0.20) : .white.opacity(0.085), in: Circle())
                .contentShape(Circle())
        }.buttonStyle(IslandControlStyle()).accessibilityLabel(title).help(title)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            if vm.showingWelcome {
                welcomeAssistant
            } else if let request = vm.pendingConfirmation {
                Text("Allow action in " + request.targetApp + "?").font(.headline)
                Text(request.action.reason.isEmpty || request.action.isFileDrop ? request.riskReason : request.action.reason).lineLimit(3).foregroundStyle(.white.opacity(0.78))
                Spacer(minLength: 0)
                HStack {
                    if vm.isListening {
                        Text(vm.confirmationVoiceHint).font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                    Button("Cancel") { vm.respondToConfirmation(approved: false) }
                    primary("Allow") { vm.respondToConfirmation(approved: true) }
                }
            } else if vm.selectedTab == .live {
                if vm.needsConsent { consent }
                else if !vm.activity.isEmpty { transcript }
                ComposerField(text: $vm.composerText, submit: vm.submitComposerText, dismiss: vm.collapseComposer)
                    .frame(height: ComposerField.height(vm.composerText))
                    .overlay(alignment: .topLeading) {
                        if vm.composerText.isEmpty {
                            Text("What would you like to do?")
                                .foregroundStyle(.white.opacity(0.54)).font(.system(size: 17))
                                .padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                Spacer(minLength: 0)
                composerControls
            } else {
                settingsHeader
                switch vm.selectedTab {
                case .models: agentSettings
                case .general: generalSettings
                case .access:
                    ScrollView { access.padding(.horizontal, 1) }
                        .scrollBounceBehavior(.basedOnSize)
                case .memory: memorySubView
                case .live: EmptyView()
                }
            }
        }
        .padding(20)
    }

    private var composerControls: some View {
        HStack(spacing: 10) {
            icon("gearshape", "Settings") { vm.openSettings() }
                .accessibilityValue(vm.activeAgentDisplayName)
            Spacer()
            if active || vm.sharing { icon("stop.fill", "Stop", action: vm.stopOrPause) }
            icon(
                vm.sharing ? "display.and.arrow.down" : "display",
                vm.sharing ? "Screen · Sharing with " + vm.selectedModel : "Screen",
                highlighted: vm.sharing,
                tint: Color(red: 1, green: 0.88, blue: 0.75)
            ) { vm.openSettings(tab: .access) }
            icon("clock.arrow.circlepath", "Memory") { vm.openSettings(tab: .memory) }
            micButton
            if !vm.composerText.isEmpty && !vm.needsConsent {
                Button(action: vm.submitComposerText) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.black).frame(width: 30, height: 30).background(.white, in: Circle())
                }.accessibilityLabel("Send")
            } else { icon("chevron.down", "Collapse", action: vm.collapseComposer) }
        }
        .font(.system(size: 12.5, weight: .medium))
    }

    private var settingsHeader: some View {
        HStack(spacing: 10) {
            icon("chevron.left", "Back to composer") { vm.openComposer() }
            Picker("Settings", selection: Binding(get: { vm.selectedTab }, set: { vm.openSettings(tab: $0) })) {
                ForEach([CloudglideTab.models, .general, .access, .memory]) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            if active || vm.sharing { icon("stop.fill", "Stop", action: vm.stopOrPause) }
            icon("chevron.down", "Collapse", action: vm.collapseComposer)
        }
    }

    private var generalSettings: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                ForEach(IslandPositionPreset.selectablePresets) { preset in
                    positionTile(preset)
                }
            }
            Toggle(isOn: Binding(get: { dockVisibility.isHidden }, set: dockVisibility.setHidden)) {
                Text("Hide Dock icon")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .frame(height: 28)
            .help("Keep Cloudglide in the menu bar and remove its icon from the Dock.")
            Divider()
            HStack {
                Text("Cloudglide " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { vm.onCheckForUpdates?() } label: {
                    Text(vm.updateButtonTitle)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 13)
                        .frame(height: 28)
                        .background(.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(IslandControlStyle())
                .disabled(vm.checkingForUpdates)
            }
            Toggle(isOn: $installUpdatesAutomatically) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Install updates automatically").font(.system(size: 13, weight: .medium))
                    Text("Restarts after two idle minutes outside active sessions.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .onChange(of: installUpdatesAutomatically) { _, enabled in
                vm.onAutomaticUpdatesChanged?(enabled)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: vm.islandPosition)
    }

    private func positionTile(_ preset: IslandPositionPreset) -> some View {
        let selected = vm.islandPosition == preset
        let anchor: Alignment = switch preset {
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        case .topCenter: .top
        case .bottomCenter, .custom: .bottom
        }
        let tile = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let screen = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let strong = contrast == .increased
        return Button { vm.setIslandPosition(preset) } label: {
            VStack(spacing: 12) {
                screen
                    .fill(.black.opacity(0.24))
                    .overlay {
                        screen.strokeBorder(.white.opacity(selected || strong ? 0.9 : 0.48), lineWidth: 1.25)
                    }
                    .frame(width: 66, height: 44)
                    .overlay(alignment: anchor) {
                        Capsule()
                            .fill(.white)
                            .frame(width: 17, height: 5)
                            .padding(5)
                    }
                Text(preset.rawValue)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(selected || strong ? 1 : 0.8))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 108)
            .background(.white.opacity(selected ? 0.14 : 0.045), in: tile)
            .overlay {
                tile.strokeBorder(.white.opacity(selected ? 0.85 : (strong ? 0.5 : 0.10)),
                                  lineWidth: selected ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .padding(7)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(tile)
        }
        .buttonStyle(IslandControlStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var transcript: some View {
        HStack(spacing: 8) {
            Image(systemName: busy ? "cursorarrow" : "clock").foregroundStyle(.secondary)
            Text(busy ? label : (vm.activity.last(where: { $0.role == "user" })?.text ?? ""))
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
        }.frame(height: 34)
    }

    private func primary(_ text: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.black)
                .padding(.horizontal, 14).frame(height: 30).background(.white, in: Capsule())
        }
    }

    @ViewBuilder private var consent: some View {
        if !vm.permissions.accessibility || !vm.permissions.screenRecording {
            HStack {
                Text("Desktop access required").font(.headline)
                Spacer()
                primary("Review permissions") { vm.openSettings(tab: .access) }
            }
        } else {
            HStack(spacing: 14) {
                Text("Share screenshots and visible context with \(vm.selectedModel) for this session. Say “share screen” to continue.")
                    .font(.system(size: 13)).lineLimit(4)
                primary("Share & send", vm.allowScreenForSession)
            }
        }
    }

    private var welcomeAssistant: some View {
        ZStack {
            VStack(spacing: 16) {
                welcomeHeader
                ZStack {
                    // Keep each page's frame alive for the outgoing slide, but only mount one page.
                    ForEach(OnboardingStep.allCases) { step in
                        let distance = step.stepIndex - vm.onboardingStep.stepIndex
                        ZStack {
                            if distance == 0 {
                                VStack(alignment: .leading, spacing: 12) {
                                    switch step {
                                    case .agent: welcomeAgent
                                    case .permissions: welcomePermissions
                                    case .voice: welcomeVoice
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(x: reduceMotion ? 0 : CGFloat(distance) * 40)
                        .allowsHitTesting(distance == 0)
                        .accessibilityHidden(distance != 0)
                    }
                }
                .clipped()
            }
            .opacity(welcome.arriving ? 0 : 1)
            .disabled(welcome.arriving)
            .accessibilityHidden(welcome.arriving)
            if welcome.arriving {
                VStack(spacing: 5) {
                    Text("Ready").font(.system(size: 24, weight: .semibold))
                    Text(vm.voiceShortcut.map { "Press \($0) to speak" } ?? "Click the microphone to speak")
                        .foregroundStyle(.secondary)
                }
                .offset(y: 79)
                .transition(.opacity)
            }
        }
        .background {
            if !reduceTransparency && contrast != .increased {
                Circle()
                    .stroke(pearl, lineWidth: 0.8)
                    .frame(width: 304, height: 304)
                    .scaleEffect(welcome.arriving ? 1.22 : 0.18)
                    .opacity(welcome.arriving ? 0 : 0.26)
                    .animation(.easeOut(duration: 0.69), value: welcome.arriving)
                    .opacity(welcome.arriving ? 1 : 0)
                    .animation(.easeIn(duration: 0.06), value: welcome.arriving)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: vm.onboardingStep)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: welcome.arriving)
        .task(id: welcome.arriving) {
            guard welcome.arriving else { return }
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            if voiceStage && vm.canCompleteWelcome {
                vm.completeOnboarding()
            } else {
                welcome.arriving = false
            }
        }
        .onDisappear { welcome.arriving = false }
    }

    private var welcomeHeader: some View {
        HStack(spacing: 7) {
            GlideMark().fill(pearl).frame(width: 21, height: 21).accessibilityHidden(true)
            Text("Cloudglide").font(.system(size: 15, weight: .semibold))
            Spacer()
            HStack(spacing: 1) {
                ForEach(OnboardingStep.allCases) { step in
                    let selected = vm.onboardingStep == step
                    Button { vm.onboardingStep = step } label: {
                        Text("\(step.stepIndex + 1)  \(step.rawValue)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(selected ? .black : .white)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background {
                                if selected {
                                    Capsule().fill(pearl)
                                        .matchedGeometryEffect(id: "selection", in: welcomeSelection)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(.black.opacity(0.24), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(contrast == .increased ? 0.7 : 0.17)))
            Spacer()
            ZStack {
                if vm.canCompleteWelcome {
                    icon("chevron.down", "Finish setup and collapse", action: vm.completeOnboarding)
                }
            }
            .frame(width: 30, height: 30)
        }
    }

    private func welcomeHeading(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var welcomeAgent: some View {
        switch vm.onboardingAgentFlow {
        case .checking:
            HStack {
                ProgressView().controlSize(.small)
                Text("Checking signed-in agents on this Mac…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .detected(let candidates):
            welcomeHeading("Compatible agent detected", "Choose a signed-in agent to use on this Mac.")
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(candidates) { candidate in
                        let first = candidate.id == candidates.first?.id
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(candidate.title).font(.headline)
                                Text("\(candidate.defaultModel) · \(candidate.safeStatusLabel)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .accessibilityElement(children: .combine)
                            Spacer(minLength: 0)
                            primary("Use \(candidate.title)") { vm.confirmDetectedSubscription(candidate) }
                                .fixedSize()
                        }
                        .padding(12)
                        .background(.white.opacity(first ? 0.11 : 0.05), in: RoundedRectangle(cornerRadius: 15))
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            Button("Configure manually", action: vm.switchOnboardingToManual)
                .foregroundStyle(.secondary)
        case .manual:
            welcomeHeading("Set up your agent", "Connect a subscription, API key, custom endpoint or ACP agent.")
            ScrollView {
                VStack(spacing: 0) {
                    providerRows(onboarding: true)
                }
                .padding(.horizontal, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
            if let message = vm.loginMessage {
                Text(OnboardingEvaluator.sanitizeCredentialFreeStatus(message))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                if vm.providerHealths.contains(where: \.available) {
                    Button("Back to detected", action: vm.switchOnboardingToDetected)
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await vm.refreshDiagnostics() }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    private var welcomePermissions: some View {
        VStack(alignment: .leading, spacing: 10) {
            welcomeHeading("Permissions", "Allow Cloudglide to see your screen, control apps and hear you.")
            permissionRow("Screen Recording", "display", vm.permissions.screenRecording, "Privacy_ScreenCapture")
            permissionRow("Accessibility", "accessibility", vm.permissions.accessibility, "Privacy_Accessibility")
            permissionRow("Microphone", "mic", vm.permissions.microphone == "authorized", "Privacy_Microphone")
            Spacer(minLength: 0)
            HStack {
                if vm.allCorePermissionsGranted {
                    Text("All permissions granted").foregroundStyle(.secondary)
                }
                Spacer()
                primary("Continue", vm.advanceOnboardingStep)
            }
        }
    }

    private func permissionRow(_ title: String, _ symbol: String, _ granted: Bool, _ pane: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(pearl).frame(width: 20).accessibilityHidden(true)
            Text(title).fontWeight(.medium)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").font(.title3)
                    .accessibilityLabel("\(title) allowed")
            } else {
                subscriptionButton("Allow") { vm.requestAccess(pane) }
                    .accessibilityLabel("Allow \(title)")
            }
        }
        .frame(height: 32)
    }

    private var voiceHalo: some View {
        let progress = vm.sttAvailable ? 1 : vm.modelDownloadProgress ?? 0
        return ZStack {
            Circle().stroke(.white.opacity(contrast == .increased ? 0.64 : 0.16), lineWidth: 2)
            Circle().trim(from: 0, to: progress)
                .stroke(pearl, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.23), value: progress)
        }
        .frame(width: 94, height: 94)
        .accessibilityHidden(true)
    }

    private func voiceModelMenu(onboarding: Bool) -> some View {
        let activeModel = vm.activeVoiceModel
        let downloading = vm.downloadingVoiceModelID != nil
        return Menu {
            ForEach(vm.voiceModels) { model in
                let badge = model.badge.components(separatedBy: " · ")[0]
                    .replacingOccurrences(of: "languages", with: "langs")
                let detail = !onboarding && model.isDefault ? " (Default)" : " · \(badge)"
                let installed = vm.isVoiceModelInstalled(model) ? " · Installed" : ""
                let title = "\(model.displayName)\(detail) · \(model.sizeLabel)\(installed)"
                Button {
                    if model.id != vm.selectedVoiceModelID { vm.modelDownloadError = nil }
                    vm.selectVoiceModel(model)
                } label: {
                    if model.id == vm.selectedVoiceModelID {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(verbatim: title)
                    }
                }
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "waveform")
                Text(onboarding ? "Voice Model" : activeModel.shortName).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .medium))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .frame(height: onboarding ? 36 : 30)
            .background {
                if #available(macOS 26, *), !reduceTransparency && contrast != .increased {
                    Color.clear.glassEffect(.regular.interactive(), in: Capsule())
                } else {
                    Capsule().fill(Color(white: 0.19))
                        .overlay(Capsule().strokeBorder(.white.opacity(contrast == .increased ? 0.75 : 0.18)))
                }
            }
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(downloading)
        .accessibilityLabel("Voice model")
        .accessibilityValue(activeModel.displayName)
        .help(downloading ? "Cancel the download to switch models" : "\(activeModel.displayName) · \(activeModel.badge)")
    }

    private var welcomeVoice: some View {
        let model = vm.activeVoiceModel
        let detail = model.isDefault ? "Default local voice" : model.badge
        return VStack(spacing: 0) {
            // Reserve the stage for the dock's persistent Metal mark and its 94 pt halo.
            Color.clear.frame(height: 130).accessibilityHidden(true)
            Text(model.displayName)
                .font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Group {
                if vm.sttAvailable {
                    Text("\(model.shortName) is ready on this Mac.").foregroundStyle(.secondary)
                } else if let progress = vm.modelDownloadProgress {
                    Text("Downloading \(model.shortName) · \(Int(progress * 100))%").monospacedDigit()
                } else if vm.modelDownloadError != nil {
                    downloadError
                } else {
                    Text("\(detail) (\(model.sizeLabel))\nRequired to finish setup. Audio stays on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 5)
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                voiceModelMenu(onboarding: true)
                welcomeVoiceAction
            }
            .padding(.bottom, 9)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: vm.sttAvailable) { wasReady, ready in
            guard !wasReady && ready && voiceStage else { return }
            SoundFeedback.shared.playComplete()
            welcome.shimmering = !reduceMotion && !reduceTransparency && contrast != .increased
        }
        .task(id: welcome.shimmering) {
            guard welcome.shimmering else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            withAnimation(.easeOut(duration: 0.48)) { welcome.shimmering = false }
        }
        .onDisappear { welcome.shimmering = false }
    }

    @ViewBuilder private var welcomeVoiceAction: some View {
        // Keep the selector and action stationary as the download changes state.
        if !vm.sttAvailable && vm.modelDownloadProgress != nil {
            Button(action: vm.cancelVoiceModelDownload) {
                Text("Cancel download")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 206, height: 36)
                    .background(.white.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(IslandControlStyle())
        } else {
            Button {
                if vm.sttAvailable { startCloudglide() }
                else { vm.downloadVoiceModel(vm.activeVoiceModel) }
            } label: {
                Text(vm.sttAvailable ? "Start using Cloudglide" : "Download \(vm.activeVoiceModel.shortName)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 206, height: 36)
                    .background(pearl, in: Capsule())
                    .overlay {
                        LinearGradient(colors: [.clear, .white.opacity(0.9), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: 42, height: 64)
                            .rotationEffect(.degrees(22))
                            .offset(x: welcome.shimmering ? -140 : 140)
                            .allowsHitTesting(false)
                    }
                    .clipShape(Capsule())
                    .shadow(color: Color(red: 0.6, green: 0.87, blue: 1)
                        .opacity(welcome.shimmering ? 0.42 : 0), radius: 14)
            }
            .buttonStyle(IslandControlStyle())
        }
    }

    private func startCloudglide() {
        guard vm.canCompleteWelcome && !welcome.arriving else { return }
        SoundFeedback.shared.playComplete()
        if reduceMotion { vm.completeOnboarding() }
        else { welcome.arriving = true }
    }

    private var cancelDownload: some View {
        Button("Cancel", action: vm.cancelVoiceModelDownload)
            .accessibilityLabel("Cancel voice model download")
    }

    @ViewBuilder private var downloadError: some View {
        if let error = vm.modelDownloadError {
            Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2).help(error)
        }
    }

    private var voiceModelRow: some View {
        let model = vm.activeVoiceModel
        let installed = vm.isVoiceModelInstalled(model)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voice").fontWeight(.semibold)
                    Text(installed ? "On this Mac" : "Not installed").font(.caption).foregroundStyle(.secondary)
                }
                .frame(width: 88, alignment: .leading)
                .accessibilityElement(children: .combine)
                voiceModelMenu(onboarding: false)
                Spacer(minLength: 0)
                if installed {
                    Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                } else if let progress = vm.modelDownloadProgress {
                    Text("\(Int(progress * 100))%").monospacedDigit()
                        .accessibilityLabel("Voice model download \(Int(progress * 100))%")
                    cancelDownload
                } else {
                    primary("Download") { vm.downloadVoiceModel(vm.activeVoiceModel) }
                    Button("Open folder") { vm.showModelFolder() }
                        .help("Add \(model.fileName) here to enable voice.")
                }
            }
            .frame(minHeight: 40)
            if !installed && vm.modelDownloadProgress == nil { downloadError }
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                permission("Screen Recording", vm.permissions.screenRecording, "Privacy_ScreenCapture")
                permission("Accessibility", vm.permissions.accessibility, "Privacy_Accessibility")
                permission("Microphone", vm.permissions.microphone == "authorized", "Privacy_Microphone")
            }
            if let issue = vm.accessNotice { Text(issue).foregroundStyle(.secondary) }
            voiceModelRow
            HStack(spacing: 18) {
                Text(vm.voiceShortcut.map { "Voice  " + $0 } ?? "Use the microphone button")
                Text(vm.composerRegistered ? "Type  ⌘⇧J" : "Typing shortcut in use")
            }
            if vm.voiceShortcut == "⌃⌥Space" { Text("Another app is using ⌃Space.").foregroundStyle(.secondary) }
            if vm.supportsRememberedVision {
                Toggle(isOn: Binding(get: { vm.remembersVision }, set: { vm.rememberVision($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Live screen context").fontWeight(.medium)
                        Text("Keep screen ready during voice sessions so requests respond immediately.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.switch).controlSize(.small).disabled(vm.signingIn != nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if vm.sharing {
                HStack(spacing: 12) {
                    primary("Stop sharing", vm.revokeScreen)
                    if active {
                        Button("End session", action: vm.stopOrPause)
                        if vm.observationAttempts > 0 {
                            Spacer()
                            Text("\(vm.observationCount) of \(vm.observationAttempts) updates received")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            else {
                if !vm.supportsRememberedVision {
                    Text("While sharing, \(vm.selectedModel) receives screenshots and visible context for visual tasks.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 14) {
                    if vm.permissions.screenRecording && vm.permissions.accessibility {
                        primary(vm.remembersVision ? "Start listening" : "Share once & listen", vm.startLive)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Button("Restart", action: vm.restart)
                }
            }
        }.font(.system(size: 12.5))
    }

    private func permission(_ name: String, _ ok: Bool, _ pane: String) -> some View {
        Button { vm.requestAccess(pane) } label: {
            Label(name, systemImage: ok ? "checkmark" : "arrow.up.right")
                .foregroundStyle(ok ? Color.white.opacity(0.7) : .white).padding(.vertical, 7).padding(.horizontal, 11)
                .background(.white.opacity(0.09), in: Capsule())
        }.accessibilityLabel(name + (ok ? " allowed" : " required"))
    }

    private var agentSettings: some View {
        VStack(spacing: 8) {
            agentList
            HStack(spacing: 10) {
                Text(vm.loginMessage ?? "Active agent · " + vm.activeAgentDisplayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(vm.loginMessage ?? vm.activeAgentDisplayName)
                Spacer()
                icon("arrow.clockwise", "Refresh agent status") {
                    Task { await vm.refreshDiagnostics() }
                }
            }
        }
    }

    private var agentList: some View {
        ScrollView {
            VStack(spacing: 0) {
                providerRows(onboarding: false)
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func providerSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .accessibilityAddTraits(.isHeader)
    }

    // Keep the same ordering in first-run setup and Settings.
    @ViewBuilder
    private func providerRows(onboarding: Bool) -> some View {
        providerSectionTitle("Subscriptions")
        ForEach(vm.subscriptionProviders) { item in
            if onboarding {
                let connecting = vm.signingIn == item.id
                HStack {
                    Text(item.title).fontWeight(.medium)
                    Spacer()
                    if connecting { ProgressView().controlSize(.small) }
                    subscriptionButton(connecting ? "Cancel" : "Connect") {
                        if connecting { vm.cancelLogin() }
                        else { vm.launchSubscriptionLogin(for: item.id) }
                    }
                    .disabled(vm.signingIn != nil && !connecting)
                    .accessibilityLabel((connecting ? "Cancel " : "Connect ") + item.title)
                }
                .frame(height: 40)
            } else {
                subscriptionRow(item)
            }
            Divider().opacity(0.55)
        }
        customACPRow(onboarding: onboarding)
        providerSectionTitle("API keys")
            .padding(.top, 10)
        directRow(.openRouter, onboarding: onboarding)
        Divider().opacity(0.55)
        goRow(onboarding: onboarding)
        Divider().opacity(0.55)
        openAIAPIRow(onboarding: onboarding)
        Divider().opacity(0.55)
        directRow(.anthropic, onboarding: onboarding)
        Divider().opacity(0.55)
        directRow(.gemini, onboarding: onboarding)
        providerSectionTitle("Custom OpenAI-compatible endpoint")
            .padding(.top, 10)
        customEndpointRow(onboarding: onboarding)
    }

    private func customEndpointRow(onboarding: Bool) -> some View {
        let selected = !onboarding && vm.customEndpointActive
        let use = { vm.useCustomEndpoint(onboarding: onboarding) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    if let endpoint = vm.customEndpoint {
                        Text(verbatim: endpoint.baseURL.absoluteString)
                            .lineLimit(1).truncationMode(.middle).help(endpoint.baseURL.absoluteString)
                        Text(verbatim: selected ? vm.selectedModel : endpoint.model)
                            .foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        TextField("Base URL including /v1", text: $vm.customBaseURL)
                            .modifier(AgentFieldStyle()).accessibilityLabel("Custom API base URL")
                        TextField("Vision model ID", text: $vm.customModelInput)
                            .modifier(AgentFieldStyle()).accessibilityLabel("Custom vision model ID")
                        SecureField("API key (optional)", text: $vm.customKeyInput)
                            .modifier(AgentFieldStyle()).accessibilityLabel("Optional custom API key")
                            .onSubmit(use)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 5) {
                    if selected {
                        Label("Active", systemImage: "checkmark.circle.fill")
                    } else {
                        subscriptionButton("Use", action: use)
                            .accessibilityLabel("Use custom endpoint")
                            .disabled(vm.signingIn != nil)
                    }
                    if vm.customEndpoint != nil {
                        subscriptionButton("Remove", action: vm.removeCustomEndpoint)
                            .accessibilityLabel("Remove custom endpoint and key")
                    }
                }
            }
            Text("Visual tasks send screenshots and context to this server. Usage charges may apply.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .padding(.vertical, 6)
    }

    private func subscriptionRow(_ item: CloudglideViewModel.SubscriptionProviderItem) -> some View {
        let health = vm.providerHealth(for: item.id)
        let selected = vm.selectedProviderID == item.id
        let signingIn = vm.signingIn == item.id
        let accountAction = item.id == "acp-opencode" ? "Add account" : "Switch account"
        let action = signingIn ? "Cancel" : (health?.available == true ? accountAction : "Connect")

        return HStack(spacing: 12) {
            providerName(item.title, selected: selected, status: subscriptionStatus(health, selected: selected))
                .help(health?.reason ?? item.subtitle)
            modelMenu(item, selected: selected)
            subscriptionButton(action) {
                if signingIn { vm.cancelLogin() }
                else { vm.launchSubscriptionLogin(for: item.id) }
            }
            .accessibilityLabel("\(action), \(item.title)")
            .help(item.usesTerminalLogin && !signingIn ? "Connect \(item.title) in Terminal" : "\(action) · \(item.title)")
        }
        .frame(height: 45)
    }

    private func subscriptionStatus(_ health: ProviderHealth?, selected: Bool) -> String {
        guard let health else { return "Checking" }
        if health.available { return selected ? "Active" : "Ready" }
        if health.reason.localizedCaseInsensitiveContains("CLI not found") { return "Not installed" }
        return "Signed out"
    }

    private func providerName(_ name: String, selected: Bool, status: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(name).font(.system(size: 13, weight: .semibold))
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                }
            }
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 112, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func modelMenu(_ item: CloudglideViewModel.SubscriptionProviderItem, selected: Bool) -> some View {
        let models = vm.modelsForProvider(item)
        let suggested = models.contains(item.defaultModel) ? item.defaultModel : models.first ?? item.defaultModel
        return modelMenu(provider: item.title, models: models, suggested: suggested, selected: selected) { option in
            vm.selectProvider(id: item.id, model: option)
        }
    }

    private func modelMenu(provider: String, models: [String], suggested: String, selected: Bool,
                           select: @escaping (String) -> Void) -> some View {
        let model = selected ? vm.selectedModel : suggested
        let shortName = model.hasPrefix("opencode/") ? String(model.dropFirst("opencode/".count)) : model

        return Menu {
            ForEach(models, id: \.self) { option in
                Button {
                    select(option)
                } label: {
                    if selected && option == model {
                        Label(option, systemImage: "checkmark")
                    } else {
                        Text(verbatim: option)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: shortName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .medium))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(.white.opacity(0.07), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("\(provider) model")
        .accessibilityValue(model)
        .help(model)
    }

    private func subscriptionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 106, height: 28)
                .background(.white.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(IslandControlStyle())
    }

    private func directRow(_ provider: DirectAPI, onboarding: Bool) -> some View {
        let id = provider.rawValue
        let environment = vm.usesEnvironmentKey(provider)
        let connected = environment || vm.storedDirectKeys.contains(id)
        let selected = connected && vm.selectedProviderID == id
        let checking = vm.signingIn == id
        let input = Binding(
            get: { vm.directKeyDrafts[id] ?? "" },
            set: { vm.directKeyDrafts[id] = $0 }
        )
        let valid = !input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let connect = { vm.connectDirectAPI(provider, onboarding: onboarding) }
        let status = selected ? "Active" : environment ? "Environment" : connected ? "Keychain" : "API key"

        return HStack(spacing: 12) {
            providerName(provider == .anthropic ? "Claude API" : provider == .gemini ? "Gemini API" : provider.title,
                         selected: selected, status: status)
            if connected {
                modelMenu(provider: provider.title, models: provider.models,
                          suggested: provider.models.first ?? "Choose model", selected: selected) { model in
                    vm.selectProvider(id: id, model: model)
                    if onboarding { vm.advanceOnboardingStep() }
                }
                if environment {
                    subscriptionButton("Use") {
                        guard let model = provider.models.first else { return }
                        vm.selectProvider(id: id, model: model)
                        if onboarding { vm.advanceOnboardingStep() }
                    }
                    .accessibilityLabel("Use " + provider.title)
                } else {
                    subscriptionButton("Remove") { vm.removeDirectKey(provider) }
                        .accessibilityLabel("Remove " + provider.title + " key from Keychain")
                }
            } else {
                SecureField("Paste API key", text: input)
                    .modifier(AgentFieldStyle())
                    .accessibilityLabel(provider.title + " API key")
                    .help("Connect verifies access before saving this key in Keychain.")
                    .onSubmit(connect)
                    .disabled(checking)
                if checking {
                    subscriptionButton("Cancel", action: vm.cancelLogin)
                        .accessibilityLabel("Cancel " + provider.title + " connection")
                } else {
                    subscriptionButton("Connect", action: connect)
                        .accessibilityLabel("Connect " + provider.title)
                        .disabled(vm.signingIn != nil || !valid)
                        .opacity(vm.signingIn == nil && valid ? 1 : 0.45)
                }
            }
        }
        .frame(height: 52)
    }

    private func goRow(onboarding: Bool) -> some View {
        let selected = vm.hasGoKey && vm.selectedProviderID == OpenCodeGoProvider.id
        let checking = vm.signingIn == OpenCodeGoProvider.id
        let connect = { vm.connectGo(onboarding: onboarding) }
        return HStack(spacing: 12) {
            providerName("OpenCode Go", selected: selected,
                         status: selected ? "Active" : vm.hasGoKey ? "Keychain" : "Subscription")
            if vm.hasGoKey {
                modelMenu(provider: "OpenCode Go", models: OpenCodeGoProvider.visionModels,
                          suggested: OpenCodeGoProvider.defaultModel, selected: selected) { model in
                    vm.selectProvider(id: OpenCodeGoProvider.id, model: model)
                    if onboarding { vm.advanceOnboardingStep() }
                }
                subscriptionButton("Remove", action: vm.removeGoKey)
                    .accessibilityLabel("Remove OpenCode Go key from Keychain")
            } else {
                SecureField("Paste Go API key", text: $vm.goKeyInput)
                    .modifier(AgentFieldStyle())
                    .accessibilityLabel("OpenCode Go subscription API key")
                    .onSubmit(connect)
                    .disabled(checking)
                if checking {
                    subscriptionButton("Cancel", action: vm.cancelLogin)
                } else {
                    subscriptionButton("Connect", action: connect)
                        .opacity(vm.goKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                        .disabled(vm.signingIn != nil || vm.goKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(height: 52)
    }

    private func openAIAPIRow(onboarding: Bool) -> some View {
        let usingAPI = vm.selectedProviderID == "openai-api"
        let selected = !onboarding && usingAPI
        let status = vm.hasOpenAIAPIKey ? (selected ? "Active" : "Keychain") : "API key"
        let valid = vm.openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("sk-")
        let save = { vm.saveOpenAIAPIKey(advanceOnboarding: onboarding) }
        return HStack(spacing: 12) {
            providerName("OpenAI API", selected: selected, status: status)
            if vm.hasOpenAIAPIKey {
                let models = CloudglideViewModel.openAIAPIModels
                modelMenu(provider: "OpenAI API", models: models, suggested: models.first ?? "Choose model",
                          selected: usingAPI && models.contains(vm.selectedModel)) { option in
                    vm.selectProvider(id: "openai-api", model: option)
                    if onboarding { vm.advanceOnboardingStep() }
                }
                subscriptionButton("Remove", action: vm.removeOpenAIAPIKey)
                    .accessibilityLabel("Remove OpenAI API key from Keychain")
            } else {
                SecureField("OpenAI API key (sk-...)", text: $vm.openAIAPIKeyInput)
                    .modifier(AgentFieldStyle())
                    .accessibilityLabel("OpenAI API key")
                    .onSubmit { if valid { save() } }
                subscriptionButton("Save", action: save)
                    .accessibilityLabel("Save OpenAI API key in Keychain")
                    .disabled(!valid)
                    .opacity(valid ? 1 : 0.45)
            }
        }
        .frame(height: 52)
    }

    private func customACPRow(onboarding: Bool) -> some View {
        let selected = !onboarding && vm.selectedProviderID == "acp-custom"
        let submit = onboarding ? vm.confirmManualCustomACP : useCustomACP
        let valid = vm.customACPCommand.hasPrefix("/")
        return HStack(spacing: 12) {
            providerName("Custom ACP", selected: selected, status: selected ? "Active" : "Local agent")
            TextField("Path to a signed-in ACP agent", text: $vm.customACPCommand)
                .modifier(AgentFieldStyle())
                .accessibilityLabel("Custom ACP command")
                .onSubmit { if valid { submit() } }
            subscriptionButton("Use", action: submit)
                .accessibilityLabel("Use custom ACP")
                .disabled(!valid)
                .opacity(valid ? 1 : 0.45)
        }
        .frame(height: 52)
    }

    private func useCustomACP() {
        vm.selectProvider(id: "acp-custom", model: "default")
    }

    private var memorySubView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Picker("", selection: $vm.newMemoryScope) {
                    Text("Pref").tag("preference")
                    Text("Global").tag("global")
                    Text("Task").tag("task")
                }
                .labelsHidden()
                .frame(width: 68)
                .controlSize(.small)

                TextField("Name", text: $vm.newMemoryKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .frame(width: 110)

                TextField("Remember…", text: $vm.newMemoryValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .onSubmit { vm.addMemoryEntry() }

                Button("Add") { vm.addMemoryEntry() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    memoryGroup("Preferences", items: vm.preferenceNotes, clearScope: .preference)
                    memoryGroup("General", items: vm.globalNotes, clearScope: .global)
                    memoryGroup("Current task", items: vm.taskNotes, clearScope: nil)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func memoryGroup(_ title: String, items: [MemoryRecord], clearScope: MemoryScope?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if let clearScope, !items.isEmpty {
                    Button("Clear") { vm.clearMemoryScope(clearScope) }
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.5))
                        .buttonStyle(.plain)
                }
            }
            if items.isEmpty {
                Text("No notes").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.3))
            } else {
                ForEach(items) { rec in
                    HStack {
                        Text(rec.key).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                        Text(rec.content).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.75)).lineLimit(2)
                        Spacer()
                        Button { vm.forgetMemory(rec) } label: {
                            Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

}

/// Reveal the controls once there is physical room for them. Driving this
/// from position keeps a reversed or interrupted transition in sync.
private struct DockEdge: ViewModifier, Animatable {
    nonisolated var offset: CGFloat
    let engaged: Bool
    let reduced: Bool

    nonisolated var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        let t = min(1, max(0, (abs(offset) - 36) / 14))
        let reveal = reduced ? 1 : t * t * (3 - 2 * t)
        content
            .scaleEffect(0.74 + 0.26 * reveal)
            .opacity(engaged ? reveal : 0)
            .offset(x: offset)
    }
}

private struct AgentFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(.white.opacity(0.07), in: Capsule())
    }
}

private struct IslandControlStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.91 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: configuration.isPressed ? 0.08 : 0.17),
                       value: configuration.isPressed)
    }
}
