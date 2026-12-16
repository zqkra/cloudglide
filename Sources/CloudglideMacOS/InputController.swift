import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import CloudglideCore

public enum InputControlError: Error, LocalizedError, Sendable {
    private static func describe(_ value: Double) -> String {
        value.isFinite ? String(format: "%.0f", value) : "invalid"
    }

    case accessibilityDenied
    case invalidParameters(String)
    case appLaunchFailed(String)
    case pointerDidNotArrive(x: Double, y: Double)
    case pointerLeftTarget(x: Double, y: Double, completedPresses: Int)
    case eventUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is required to control mouse and keyboard. Enable Cloudglide in System Settings > Privacy & Security > Accessibility."
        case .invalidParameters(let msg):
            return "Invalid action parameters: \(msg)"
        case .appLaunchFailed(let app):
            return "Could not open or focus application: \(app)"
        case .pointerDidNotArrive(let x, let y):
            return "The pointer did not reach (\(Self.describe(x)), \(Self.describe(y))), so nothing was pressed."
        case .pointerLeftTarget(let x, let y, let completedPresses):
            return "The pointer left (\(Self.describe(x)), \(Self.describe(y))) after \(completedPresses) of the presses, so the rest were not sent."
        case .eventUnavailable(let kind):
            return "Could not create the \(kind) event, so it was not sent."
        }
    }
}

/// Real macOS mouse, keyboard, and application controller using CoreGraphics CGEvent synthesis.
/// Every synthetic event is tagged with `syntheticEventMarker` so PhysicalInputMonitor can distinguish
/// Cloudglide's actions from real human mouse/keyboard input.
public actor MacOSInputController: DesktopToolExecutor {
    /// "CGLD" in ASCII hex, stamped on kCGEventSourceUserData.
    public static let syntheticEventMarker: Int64 = 0x43474C44

    private let ledger = InputStateLedger()
    /// Where `preparePointer` left the pointer, and for which action.
    private var preparedTarget: (actionID: String, point: CGPoint)?
    private let eventSource: CGEventSource?
    /// The drag source of a file drop in progress. An interrupted drop is cancelled with Escape
    /// before the button is released, so the release cannot complete it.
    private var activeFileDragSource: FileDragSource?
    /// Set when held inputs are released while a file drop is in progress, including before its
    /// press, so the drop stops instead of pressing after the user interrupted.
    private var fileDropAbortRequested = false
    private var fileDropInProgress = false

    public init() {
        let src = CGEventSource(stateID: .privateState)
        src?.userData = Self.syntheticEventMarker
        self.eventSource = src
    }

    public func execute(action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> ActionOutcome {
        try Task.checkCancellation()
        let t0 = MonotonicClock.nowMs()

        switch action.kind {
        case .wait:
            let ms = UInt64(max(10, min(action.durationMs ?? 250, 5_000)))
            try await Task.sleep(nanoseconds: ms * 1_000_000)
            return ActionOutcome(actionID: action.id, kind: .wait, succeeded: true, detail: "Waited \(ms) ms", durationMs: MonotonicClock.nowMs() - t0)

        case .openApp:
            guard let name = action.appName, !name.isEmpty else {
                throw InputControlError.invalidParameters("openApp requires appName")
            }
            if let url = URL(string: name),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" || scheme == "x-apple.systempreferences" {
                Self.markInputDispatched()
                let opened = await MainActor.run { NSWorkspace.shared.open(url) }
                guard opened else { throw InputControlError.appLaunchFailed(name) }
                try await Task.sleep(nanoseconds: 350_000_000)
                return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened URL \(name)", durationMs: MonotonicClock.nowMs() - t0)
            }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "spotlight" {
                try await pressKeyChord(key: "space", modifiers: ["cmd"])
                try await Task.sleep(nanoseconds: 200_000_000)
                return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened Spotlight", durationMs: MonotonicClock.nowMs() - t0)
            }
            try await openApplication(named: name)
            return ActionOutcome(actionID: action.id, kind: .openApp, succeeded: true, detail: "Opened \(name)", durationMs: MonotonicClock.nowMs() - t0)

        case .focusApp:
            guard let name = action.appName, !name.isEmpty else {
                throw InputControlError.invalidParameters("focusApp requires appName")
            }
            try await openApplication(named: name)
            return ActionOutcome(actionID: action.id, kind: .focusApp, succeeded: true, detail: "Focused \(name)", durationMs: MonotonicClock.nowMs() - t0)

        case .click, .doubleClick, .rightClick, .move, .drag, .drawPath, .scroll, .typeText, .pressKey:
            guard AXIsProcessTrusted() else {
                throw InputControlError.accessibilityDenied
            }
            return try await executeCGAction(action, frame: frame, mapper: mapper, startedAtMs: t0)

        case .systemNotify:
            let message = action.text ?? action.reason
            let title = action.appName ?? "Cloudglide"
            sendSystemNotification(title: title, message: message)
            return ActionOutcome(actionID: action.id, kind: .systemNotify, succeeded: true, detail: "Sent macOS system notification: \(message)", durationMs: MonotonicClock.nowMs() - t0)

        case .annotate, .clearAnnotations, .finish:
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "Handled by coordinator", durationMs: MonotonicClock.nowMs() - t0)
        }
    }

    /// Records the first OS-visible effect of the voice command being traced, when tracing is on.
    private static func markInputDispatched() {
        LatencyTrace.current?.mark(.inputDispatched)
    }

    public func releaseAllHeldInputs() async {
        if fileDropInProgress { fileDropAbortRequested = true }
        await releaseAllHeldInputs(at: nil)
    }

    /// Glides the real pointer to the anchor of a pointer action and returns once it is there,
    /// so callers can revalidate the target after the motion and before input is dispatched.
    /// Returns `false` when the action does not lead with a pointer move.
    public func preparePointer(for action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper) async throws -> Bool {
        preparedTarget = nil
        guard Self.leadsWithPointerMove(action), AXIsProcessTrusted() else { return false }
        let anchor = action.primaryPoint
        let point = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
        try await glidePointer(to: point)
        preparedTarget = (action.id, point)
        return true
    }

    /// Glides the real pointer to a point in CoreGraphics global coordinates and confirms arrival.
    public func glidePointer(to point: Point2D) async throws {
        guard AXIsProcessTrusted() else { throw InputControlError.accessibilityDenied }
        guard point.x.isFinite, point.y.isFinite else {
            throw InputControlError.invalidParameters("Pointer target must be finite")
        }
        try await glidePointer(to: CGPoint(x: point.x, y: point.y))
    }

    /// Actions whose anchor (`primaryPoint`, the same point execution resolves) is where the
    /// pointer travels before anything is pressed. Drags need an explicit source; multi-point
    /// drags and file drops position the pointer themselves and are excluded.
    public static func leadsWithPointerMove(_ action: DesktopAction) -> Bool {
        switch action.kind {
        case .click, .doubleClick, .rightClick, .move:
            return action.primaryPoint != nil
        case .drag:
            return action.x != nil && action.y != nil && !action.isFileDrop
                && (action.points?.count ?? 0) < 3 && (action.strokes?.isEmpty ?? true)
        default:
            return false
        }
    }

    private func releaseAllHeldInputs(at position: CGPoint?) async {
        let plan = await ledger.drainReleasePlan()
        guard !plan.isEmpty else { return }

        let releasePos = position ?? CGEvent(source: nil)?.location ?? .zero
        if let source = activeFileDragSource, !plan.mouseButtonsToRelease.isEmpty,
           await MainActor.run(body: { source.phase == .dragging }) {
            for keyDown in [true, false] {
                if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: 53, keyDown: keyDown) {
                    ev.flags = []
                    ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    ev.post(tap: .cghidEventTap)
                }
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        for btn in plan.mouseButtonsToRelease {
            let upType: CGEventType = btn == "right" ? .rightMouseUp : .leftMouseUp
            let cgBtn: CGMouseButton = btn == "right" ? .right : .left
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: releasePos, mouseButton: cgBtn) {
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
        for key in plan.keysToRelease {
            if let code = Self.keyCode(for: key),
               let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                ev.flags = []
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
        for mod in plan.modifiersToRelease {
            if let code = Self.modifierKeyCode(for: mod),
               let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                ev.flags = []
                ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - CoreGraphics Action Execution

    private func executeCGAction(_ action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper, startedAtMs t0: Double) async throws -> ActionOutcome {
        switch action.kind {
        case .move:
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await bringPointer(to: pt, for: action.id)
            return ActionOutcome(actionID: action.id, kind: .move, succeeded: true, detail: "Moved pointer to (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .click:
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .left, clicks: 1, actionID: action.id)
            return ActionOutcome(actionID: action.id, kind: .click, succeeded: true, detail: "Clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .doubleClick:
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .left, clicks: 2, actionID: action.id)
            return ActionOutcome(actionID: action.id, kind: .doubleClick, succeeded: true, detail: "Double-clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .rightClick:
            let anchor = action.primaryPoint
            let pt = try resolvePoint(x: anchor?.x, y: anchor?.y, frame: frame, mapper: mapper)
            try await performClick(at: pt, button: .right, clicks: 1, actionID: action.id)
            return ActionOutcome(actionID: action.id, kind: .rightClick, succeeded: true, detail: "Right-clicked (\(Int(pt.x)), \(Int(pt.y)))", durationMs: MonotonicClock.nowMs() - t0)

        case .drag:
            if action.isFileDrop {
                return try await executeFileDrop(action, frame: frame, mapper: mapper, startedAtMs: t0)
            }
            let strokes = action.resolvedStrokes
            let hasMultiPointPath = (action.points?.count ?? 0) >= 3 || (action.strokes?.isEmpty == false)
            if hasMultiPointPath && !strokes.isEmpty {
                return try await executeStrokePath(actionID: action.id, strokes: strokes, kind: .drag, frame: frame, mapper: mapper, startedAtMs: t0)
            }
            let start = try resolvePoint(x: action.x, y: action.y, frame: frame, mapper: mapper)
            let end = try resolvePoint(x: action.toX, y: action.toY, frame: frame, mapper: mapper)
            var steps = DragGesturePlanner.plan(
                from: Point2D(x: start.x, y: start.y),
                to: Point2D(x: end.x, y: end.y),
                bounds: frame.display.cgBounds
            )
            let dragPasteboardBefore = await MainActor.run { NSPasteboard(name: .drag).changeCount }
            try await bringPointer(to: start, for: action.id)
            // The glide already brought the pointer to the source. Re-posting the approach move
            // would silently undo a takeover; keep only its settle before the press, which
            // confirms the pointer is still there.
            if let approach = steps.first, approach.event == .move, approach.phase == .approach {
                steps.removeFirst()
                try await Task.sleep(nanoseconds: UInt64(approach.pauseAfterMs * 1_000_000))
            }
            try await performDragGesture(steps)
            let startedSession = await MainActor.run { NSPasteboard(name: .drag).changeCount } != dragPasteboardBefore
            let sessionNote = startedSession ? "; a drag-and-drop session started" : ""
            return ActionOutcome(actionID: action.id, kind: .drag, succeeded: true, detail: "Dragged (\(Int(start.x)),\(Int(start.y))) -> (\(Int(end.x)),\(Int(end.y)))\(sessionNote)", durationMs: MonotonicClock.nowMs() - t0)

        case .drawPath:
            let strokes = action.resolvedStrokes
            guard !strokes.isEmpty else {
                throw InputControlError.invalidParameters("drawPath requires points or strokes")
            }
            return try await executeStrokePath(actionID: action.id, strokes: strokes, kind: .drawPath, frame: frame, mapper: mapper, startedAtMs: t0)

        case .scroll:
            if let x = action.x, let y = action.y {
                let pt = try resolvePoint(x: x, y: y, frame: frame, mapper: mapper)
                postMouse(type: .mouseMoved, at: pt, button: .left)
            }
            var scrollFlags: CGEventFlags = []
            for mod in action.modifiers ?? [] {
                switch mod.lowercased() {
                case "cmd", "command", "super", "meta": scrollFlags.insert(.maskCommand)
                case "shift": scrollFlags.insert(.maskShift)
                case "opt", "option", "alt": scrollFlags.insert(.maskAlternate)
                case "ctrl", "control": scrollFlags.insert(.maskControl)
                default: break
                }
            }
            let totalDY = Int32(action.deltaY ?? -360)
            let totalDX = Int32(action.deltaX ?? 0)
            let steps = scrollFlags.isEmpty
                ? max(1, min(8, Int(max(abs(totalDY), abs(totalDX)) / 60)))
                : max(6, min(12, Int(max(abs(totalDY), abs(totalDX)) / 20)))
            let stepDY = totalDY / Int32(steps)
            let stepDX = totalDX / Int32(steps)
            for i in 0..<steps {
                try Task.checkCancellation()
                let dy = (i == steps - 1) ? (totalDY - stepDY * Int32(steps - 1)) : stepDY
                let dx = (i == steps - 1) ? (totalDX - stepDX * Int32(steps - 1)) : stepDX
                if let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                    if !scrollFlags.isEmpty {
                        ev.flags = scrollFlags
                    }
                    ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                    Self.markInputDispatched()
                    ev.post(tap: .cghidEventTap)
                }
                if i + 1 < steps {
                    try await Task.sleep(nanoseconds: 16_000_000)
                }
            }
            return ActionOutcome(actionID: action.id, kind: .scroll, succeeded: true, detail: "Scrolled dx=\(totalDX) dy=\(totalDY)", durationMs: MonotonicClock.nowMs() - t0)

        case .typeText:
            guard let text = action.text, !text.isEmpty else {
                throw InputControlError.invalidParameters("typeText requires non-empty text")
            }
            try await typeUnicodeString(text)
            return ActionOutcome(actionID: action.id, kind: .typeText, succeeded: true, detail: "Typed \(text.count) chars", durationMs: MonotonicClock.nowMs() - t0)

        case .pressKey:
            guard let key = action.key, !key.isEmpty else {
                throw InputControlError.invalidParameters("pressKey requires key")
            }
            try await pressKeyChord(key: key, modifiers: action.modifiers ?? [])
            let modStr = (action.modifiers ?? []).isEmpty ? "" : (action.modifiers ?? []).joined(separator: "+") + "+"
            return ActionOutcome(actionID: action.id, kind: .pressKey, succeeded: true, detail: "Pressed \(modStr)\(key)", durationMs: MonotonicClock.nowMs() - t0)

        default:
            return ActionOutcome(actionID: action.id, kind: action.kind, succeeded: true, detail: "No-op", durationMs: MonotonicClock.nowMs() - t0)
        }
    }

    private func executeStrokePath(
        actionID: String,
        strokes rawStrokes: [[Point2D]],
        kind: DesktopActionKind,
        frame: ScreenFrame,
        mapper: CoordinateMapper,
        startedAtMs t0: Double
    ) async throws -> ActionOutcome {
        let displayBounds = frame.display.cgBounds
        var totalSamples = 0
        var drawnStrokes = 0

        for (strokeIdx, imagePoints) in rawStrokes.enumerated() {
            guard !imagePoints.isEmpty else { continue }
            let screenWaypoints = imagePoints.map { pt in
                mapper.imagePixelToCGScreenPoint(
                    pixel: pt,
                    imageWidth: frame.imageWidth,
                    imageHeight: frame.imageHeight,
                    display: frame.display
                )
            }
            let smoothSamples = StrokeTrajectory.resample(
                points: screenWaypoints,
                spacing: 5.5,
                maxSamples: 220,
                bounds: displayBounds
            )
            guard let firstSample = smoothSamples.first, let lastSample = smoothSamples.last else { continue }

            let startCG = CGPoint(x: firstSample.x, y: firstSample.y)
            let endCG = CGPoint(x: lastSample.x, y: lastSample.y)

            try Task.checkCancellation()
            postMouse(type: .mouseMoved, at: startCG, button: .left)
            try await Task.sleep(nanoseconds: 24_000_000)
            try await confirmPointer(at: startCG, repostIfMissing: true)

            await ledger.markMouseDown("left")
            if Task.isCancelled {
                await ledger.markMouseUp("left")
                throw CancellationError()
            }

            var lastPoint = startCG
            postMouse(type: .leftMouseDown, at: startCG, button: .left)
            do {
                try await Task.sleep(nanoseconds: 16_000_000)
                // Pace drag samples around ~160 Hz so web canvases (tldraw, Excalidraw, Figma)
                // coalesce smooth pointermove events without dropping segments.
                let stepNs: UInt64 = smoothSamples.count > 120 ? 4_500_000 : 6_000_000
                for sample in smoothSamples.dropFirst() {
                    try Task.checkCancellation()
                    let cur = CGPoint(x: sample.x, y: sample.y)
                    lastPoint = cur
                    postMouse(type: .leftMouseDragged, at: cur, button: .left)
                    try await Task.sleep(nanoseconds: stepNs)
                }
                try await Task.sleep(nanoseconds: 16_000_000)
            } catch {
                await releaseAllHeldInputs(at: lastPoint)
                throw error
            }

            if await ledger.hasHeldInputs() {
                postMouse(type: .leftMouseUp, at: endCG, button: .left)
                await ledger.markMouseUp("left")
            }

            drawnStrokes += 1
            totalSamples += smoothSamples.count

            // Brief pause between strokes so canvases commit each shape cleanly before starting the next.
            if strokeIdx + 1 < rawStrokes.count {
                try await Task.sleep(nanoseconds: 42_000_000)
            }
        }

        return ActionOutcome(
            actionID: actionID,
            kind: kind,
            succeeded: drawnStrokes > 0,
            detail: "Drew \(drawnStrokes) stroke(s) (\(totalSamples) spline samples)",
            durationMs: MonotonicClock.nowMs() - t0
        )
    }

    // MARK: - Drag and Drop

    private enum DragPickupError: Error {
        case sourceNotVisible
        case notPressed
        case sessionDidNotStart
    }

    /// Posts a planned press-drag-release gesture. `checkpoint` runs after the last step of each phase
    /// and may throw to abort; the button is always released on any error or cancellation.
    private func performDragGesture(_ steps: [DragGestureStep], checkpoint: ((DragGesturePhase) async throws -> Void)? = nil) async throws {
        var lastPoint: CGPoint?
        var pressed = false
        do {
            for (index, step) in steps.enumerated() {
                try Task.checkCancellation()
                if fileDropInProgress && fileDropAbortRequested { throw CancellationError() }
                let point = CGPoint(x: step.point.x, y: step.point.y)
                switch step.event {
                case .move:
                    postPointer(type: .mouseMoved, at: point, previous: lastPoint)
                case .down:
                    try await confirmPointer(at: point, repostIfMissing: false)
                    await ledger.markMouseDown("left")
                    if Task.isCancelled || (fileDropInProgress && fileDropAbortRequested) {
                        await ledger.markMouseUp("left")
                        throw CancellationError()
                    }
                    pressed = true
                    postMouse(type: .leftMouseDown, at: point, button: .left)
                case .drag:
                    postPointer(type: .leftMouseDragged, at: point, previous: lastPoint)
                case .up:
                    if await ledger.hasHeldInputs() {
                        postMouse(type: .leftMouseUp, at: point, button: .left)
                        await ledger.markMouseUp("left")
                    }
                    pressed = false
                }
                lastPoint = point
                if step.pauseAfterMs > 0 {
                    try await Task.sleep(nanoseconds: UInt64(step.pauseAfterMs * 1_000_000))
                }
                if let checkpoint, index + 1 < steps.count, steps[index + 1].phase != step.phase {
                    try await checkpoint(step.phase)
                }
            }
        } catch {
            if pressed {
                await releaseAllHeldInputs(at: lastPoint)
            }
            throw error
        }
    }

    /// Like `postMouse`, with motion deltas filled in. Some drag sources and canvases read deltas
    /// rather than absolute positions, and synthetic events otherwise report zero motion.
    private func postPointer(type: CGEventType, at point: CGPoint, previous: CGPoint?) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        if let previous {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - previous.x).rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - previous.y).rounded()))
        }
        ev.setIntegerValueField(.mouseEventClickState, value: 1)
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        Self.markInputDispatched()
        ev.post(tap: .cghidEventTap)
    }

    /// Drops files from known paths onto `toX`/`toY` with Cloudglide as the drag source.
    private func executeFileDrop(_ action: DesktopAction, frame: ScreenFrame, mapper: CoordinateMapper, startedAtMs t0: Double) async throws -> ActionOutcome {
        func failure(_ detail: String, nothingDropped: Bool = true) -> ActionOutcome {
            ActionOutcome(actionID: action.id, kind: .drag, succeeded: false, detail: detail, durationMs: MonotonicClock.nowMs() - t0, safeToReplan: nothingDropped)
        }

        // Mark the drop before the first suspension so an interruption at any later point stops it.
        fileDropInProgress = true
        fileDropAbortRequested = false
        defer {
            fileDropInProgress = false
            fileDropAbortRequested = false
        }

        let urls: [URL]
        switch FileDrop.resolve(action.filePaths ?? []) {
        case .success(let resolved): urls = resolved
        case .failure(let error): return failure(error.localizedDescription)
        }
        let target = try resolvePoint(x: action.toX, y: action.toY, frame: frame, mapper: mapper)
        let bounds = frame.display.cgBounds
        let start: CGPoint
        if action.x != nil, action.y != nil {
            start = try resolvePoint(x: action.x, y: action.y, frame: frame, mapper: mapper)
        } else {
            let point = FileDrop.sourcePoint(near: Point2D(x: target.x, y: target.y), in: bounds)
            start = CGPoint(x: point.x, y: point.y)
        }

        let targetIsBrowser = Self.isWebBrowserWindow(at: target)
        let titleBefore = targetIsBrowser ? Self.windowTitle(at: target) : nil
        let names = urls.map(\.lastPathComponent)
        let label = names.count == 1 ? names[0] : "\(names.count) files (\(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? ", ..." : ""))"
        let source = await MainActor.run { FileDragSource(fileURLs: urls, center: start) }
        await MainActor.run { source.show() }
        activeFileDragSource = source
        defer { activeFileDragSource = nil }

        do {
            guard try await waitForWindowOnScreen(source, at: start) else { throw DragPickupError.sourceNotVisible }
            let steps = DragGesturePlanner.plan(from: Point2D(x: start.x, y: start.y), to: Point2D(x: target.x, y: target.y), bounds: bounds)
            try await performDragGesture(steps, checkpoint: { phase in
                switch phase {
                case .press:
                    // The press must have reached the drag source before anything moves with the button down.
                    guard try await Self.poll(timeoutMs: 250, { await MainActor.run { source.phase != .idle } }) else {
                        throw DragPickupError.notPressed
                    }
                case .lift:
                    let started = try await Self.poll(timeoutMs: 900) {
                        await MainActor.run {
                            if case .idle = source.phase { return false }
                            if case .pressed = source.phase { return false }
                            return true
                        }
                    }
                    guard started else { throw DragPickupError.sessionDidNotStart }
                default:
                    break
                }
            })
        } catch let error as DragPickupError {
            await MainActor.run { source.close() }
            switch error {
            case .sourceNotVisible:
                return failure("Could not pick up \(label): another window covers the spot where Cloudglide shows the file. Nothing was pressed or dropped.")
            case .notPressed:
                // The press went to whatever else was there, so the screen may have changed.
                return failure("Could not pick up \(label): the press did not reach Cloudglide's drag source, so another window may have received a click. Nothing was dropped. Check the screen before retrying.", nothingDropped: false)
            case .sessionDidNotStart:
                return failure("Could not start dragging \(label). Nothing was dropped.")
            }
        } catch {
            await MainActor.run { source.close() }
            throw error
        }

        var operation: NSDragOperation?
        let deadline = MonotonicClock.nowMs() + 2_500
        while MonotonicClock.nowMs() < deadline, !Task.isCancelled {
            if case .ended(let op) = await MainActor.run(body: { source.phase }) {
                operation = op
                break
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        await MainActor.run { source.close() }
        try Task.checkCancellation()

        let at = "(\(Int(target.x)),\(Int(target.y)))"
        guard let operation else {
            return failure("Dropped \(label) at \(at), but the drop did not finish. Check the screen before retrying.", nothingDropped: false)
        }
        if operation.isEmpty {
            return failure("The target at \(at) rejected \(label); nothing was uploaded. Make sure the drop zone is visible (open the upload dialog first) or use the site's file picker.")
        }
        var note = "Check the screen to confirm the upload started"
        if targetIsBrowser {
            switch try await openedDroppedFileInstead(at: target, titleBefore: titleBefore, names: names) {
            case .fileURL(let opened):
                return failure("The browser opened \(opened) in the window instead of uploading it, because the page did not accept the drop at \(at). Go back (cmd+[), make sure the upload drop zone is visible, and drop onto it, or use the site's file picker.")
            case .title(let opened):
                note = "The window title now shows \(opened), so the browser may have opened the file instead of uploading it. Check the screen; if the file is open in the tab, go back (cmd+[) and drop onto the visible upload area"
            case nil:
                break
            }
        }
        return ActionOutcome(
            actionID: action.id,
            kind: .drag,
            succeeded: true,
            detail: "Dropped \(label) at \(at); the target accepted the drop. \(note)",
            durationMs: MonotonicClock.nowMs() - t0
        )
    }

    private enum OpenedFileEvidence {
        /// The web area now shows the dropped file's file:// URL.
        case fileURL(String)
        /// Only the window title changed to the file's name; an app could also do that after a successful import.
        case title(String)
    }

    /// A browser that receives a file drop its page did not accept opens the file itself. Detects that
    /// so the outcome does not report an upload that never happened.
    private func openedDroppedFileInstead(at point: CGPoint, titleBefore: String?, names: [String]) async throws -> OpenedFileEvidence? {
        let deadline = MonotonicClock.nowMs() + 800
        var titleMatch: String?
        repeat {
            if let url = Self.webAreaURL(at: point) {
                if url.isFileURL, let name = names.first(where: { $0 == url.lastPathComponent }) {
                    return .fileURL(name)
                }
            } else if let title = Self.windowTitle(at: point), title != titleBefore,
                      let name = names.first(where: { title.hasPrefix($0) }) {
                titleMatch = name
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        } while MonotonicClock.nowMs() < deadline
        return titleMatch.map { .title($0) }
    }

    /// True when the app that owns the window under `point` is registered to open https URLs.
    private static func isWebBrowserWindow(at point: CGPoint) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef, AXUIElementGetPid(hit, &pid) == .success,
              let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL?.standardizedFileURL,
              let probe = URL(string: "https://example.com") else { return false }
        return NSWorkspace.shared.urlsForApplications(toOpen: probe).contains { $0.standardizedFileURL == bundleURL }
    }

    /// URL of the web page under a CoreGraphics global point, from the nearest AXWebArea ancestor.
    private static func webAreaURL(at point: CGPoint) -> URL? {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              var element = hitRef else { return nil }
        for _ in 0..<40 {
            AXUIElementSetMessagingTimeout(element, 0.25)
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXWebArea" {
                var urlRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRef) == .success else { return nil }
                if let url = urlRef as? URL { return url }
                if let text = urlRef as? String { return URL(string: text) }
                return nil
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else { return nil }
            element = parentRef as! AXUIElement
        }
        return nil
    }

    /// Title of the window under a CoreGraphics global point, read through Accessibility.
    private static func windowTitle(at point: CGPoint) -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.25)
        var window = hit
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &windowRef) == .success,
           let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() {
            window = windowRef as! AXUIElement
        } else {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &roleRef)
            guard (roleRef as? String) == (kAXWindowRole as String) else { return nil }
        }
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }

    /// Waits until the drag source window is the frontmost window under `point` that belongs to another
    /// process or to the source itself, so the synthetic press lands on it. Returns false on timeout.
    private func waitForWindowOnScreen(_ source: FileDragSource, at point: CGPoint) async throws -> Bool {
        let windowNumber = await MainActor.run { source.windowNumber }
        let ownPID = Int(getpid())
        let deadline = MonotonicClock.nowMs() + 600
        while MonotonicClock.nowMs() < deadline {
            try Task.checkCancellation()
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            // The list is ordered front to back. Cloudglide's own overlays ignore mouse events, so skip them.
            let front = list.first { info in
                guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary), bounds.contains(point) else { return false }
                let number = info[kCGWindowNumber as String] as? Int
                let owner = info[kCGWindowOwnerPID as String] as? Int
                let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
                return number == windowNumber || (owner != ownPID && alpha > 0.01)
            }
            if (front?[kCGWindowNumber as String] as? Int) == windowNumber {
                try await Task.sleep(nanoseconds: 30_000_000)
                return true
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        return false
    }

    private static func poll(timeoutMs: Double, _ condition: () async -> Bool) async throws -> Bool {
        let deadline = MonotonicClock.nowMs() + timeoutMs
        while true {
            if await condition() { return true }
            if MonotonicClock.nowMs() > deadline { return false }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func resolvePoint(x: Double?, y: Double?, frame: ScreenFrame, mapper: CoordinateMapper) throws -> CGPoint {
        guard let x, let y else {
            throw InputControlError.invalidParameters("Missing x/y coordinates")
        }
        let mapped = mapper.imagePixelToCGScreenPoint(
            pixel: Point2D(x: x, y: y),
            imageWidth: frame.imageWidth,
            imageHeight: frame.imageHeight,
            display: frame.display
        )
        return CGPoint(x: mapped.x, y: mapped.y)
    }

    private func performClick(at point: CGPoint, button: CGMouseButton, clicks: Int, actionID: String) async throws {
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        let btnName = button == .right ? "right" : "left"

        try await bringPointer(to: point, for: actionID)
        try await Task.sleep(nanoseconds: 22_000_000)

        for c in 1...clicks {
            try Task.checkCancellation()
            do {
                try await confirmPointer(at: point, repostIfMissing: false)
            } catch InputControlError.pointerDidNotArrive(let x, let y) where c > 1 {
                throw InputControlError.pointerLeftTarget(x: x, y: y, completedPresses: c - 1)
            }
            await ledger.markMouseDown(btnName)
            if Task.isCancelled {
                await ledger.markMouseUp(btnName)
                throw CancellationError()
            }
            guard postMouse(type: downType, at: point, button: button, clickCount: c) else {
                await ledger.markMouseUp(btnName)
                throw InputControlError.eventUnavailable("\(btnName) mouse-down")
            }
            do {
                try await Task.sleep(nanoseconds: 34_000_000)
            } catch {
                await releaseAllHeldInputs(at: point)
                throw error
            }
            if await ledger.hasHeldInputs() {
                guard postMouse(type: upType, at: point, button: button, clickCount: c) else {
                    await releaseAllHeldInputs(at: point)
                    throw InputControlError.eventUnavailable("\(btnName) mouse-up")
                }
                await ledger.markMouseUp(btnName)
            }
            if c < clicks {
                try await Task.sleep(nanoseconds: 35_000_000)
            }
        }
        if button == .left && clicks == 1 {
            try await Task.sleep(nanoseconds: 40_000_000)
            _ = AccessibilityService.assistNativeMenuOrPopupIfClosed(at: point)
        }
    }

    /// Gets the pointer onto `point` before input is sent. When `preparePointer` already glided there
    /// for this action, the engine has revalidated the screen with the pointer in place, so the
    /// pointer is only confirmed: moving it again would invalidate that check.
    private func bringPointer(to point: CGPoint, for actionID: String) async throws {
        let prepared = preparedTarget
        preparedTarget = nil
        if let prepared, prepared.actionID == actionID,
           PointerGlide.hasArrived(Point2D(x: prepared.point.x, y: prepared.point.y), at: Point2D(x: point.x, y: point.y)) {
            try await confirmPointer(at: point, repostIfMissing: false)
        } else {
            try await glidePointer(to: point)
        }
    }

    /// Moves the real pointer along the shared trajectory, finishing on the exact target, then
    /// confirms WindowServer reports the cursor there. This is the only place that moves the
    /// pointer ahead of a press, so the motion always completes before input is sent.
    private func glidePointer(to target: CGPoint) async throws {
        try Task.checkCancellation()
        guard target.x.isFinite, target.y.isFinite else {
            throw InputControlError.invalidParameters("Pointer target must be finite")
        }
        let current = CGEvent(source: nil)?.location ?? target
        let glide = PointerGlide(
            start: Point2D(x: current.x, y: current.y),
            target: Point2D(x: target.x, y: target.y),
            displays: Self.activeDisplayBounds(),
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        if glide.animates {
            try await PointerGlideRunner(glide: glide, source: eventSource, trace: LatencyTrace.current).run()
        } else {
            LatencyTrace.current?.mark(.pointerMoveStarted)
            postMouse(type: .mouseMoved, at: target, button: .left)
        }
        try await confirmPointer(at: target, repostIfMissing: true)
        LatencyTrace.current?.mark(.pointerArrived)
    }

    private func confirmPointer(at target: CGPoint, repostIfMissing: Bool) async throws {
        let destination = Point2D(x: target.x, y: target.y)
        for attempt in 0..<10 {
            try Task.checkCancellation()
            if let location = CGEvent(source: nil)?.location,
               PointerGlide.hasArrived(Point2D(x: location.x, y: location.y), at: destination) {
                return
            }
            if repostIfMissing && attempt == 4 {
                postMouse(type: .mouseMoved, at: target, button: .left)
            }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        throw InputControlError.pointerDidNotArrive(x: target.x, y: target.y)
    }

    private static func activeDisplayBounds() -> [Rect2D] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map {
            let b = CGDisplayBounds($0)
            return Rect2D(x: b.origin.x, y: b.origin.y, width: b.width, height: b.height)
        }
    }

    @discardableResult
    private func postMouse(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickCount: Int = 1) -> Bool {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return false
        }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        Self.markInputDispatched()
        ev.post(tap: .cghidEventTap)
        return true
    }

    /// Post Unicode directly so ñ, URLs and punctuation survive non-US input sources.
    private func typeUnicodeString(_ text: String) async throws {
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for ch in text {
            try Task.checkCancellation()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target else { throw CancellationError() }
            if ch == "\n" || ch == "\t" {
                try await pressKeyChord(key: ch == "\n" ? "return" : "tab", modifiers: [])
                continue
            }
            let units = Array(String(ch).utf16)
            guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) else {
                throw InputControlError.invalidParameters("Could not type text.")
            }
            for event in [down, up] {
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                Self.markInputDispatched()
                event.post(tap: .cghidEventTap)
            }
            try await Task.sleep(for: .milliseconds(6))
        }
    }

    private func sendSystemNotification(title: String, message: String) {
        let escapedTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedMsg = message.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", "display notification \"\(escapedMsg)\" with title \"\(escapedTitle)\""]
        proc.standardInput = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    private func pressKeyChord(key rawKey: String, modifiers rawModifiers: [String]) async throws {
        let (key, modifiers) = Self.parseKeyChord(key: rawKey, modifiers: rawModifiers)
        guard let code = Self.keyCode(for: key) else {
            throw InputControlError.invalidParameters("Unsupported key name: \(rawKey)")
        }
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "super", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }

        try Task.checkCancellation()
        await ledger.markKeyDown(key)
        for mod in modifiers { await ledger.markModifierDown(mod) }
        if Task.isCancelled {
            await ledger.markKeyUp(key)
            for mod in modifiers { await ledger.markModifierUp(mod) }
            throw CancellationError()
        }

        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            Self.markInputDispatched()
            down.post(tap: .cghidEventTap)
        }
        do {
            try await Task.sleep(nanoseconds: 25_000_000)
        } catch {
            await releaseAllHeldInputs()
            throw error
        }
        if await ledger.hasHeldInputs() {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) {
                up.flags = flags
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
                up.post(tap: .cghidEventTap)
            }
            await ledger.markKeyUp(key)
            for mod in modifiers { await ledger.markModifierUp(mod) }
        }

        // Allow newly created windows/tabs (e.g. Cmd+N / Cmd+T) to become key before subsequent typing in the same batch
        if flags.contains(.maskCommand) && ["n", "t", "o"].contains(key.lowercased()) {
            try await Task.sleep(nanoseconds: 280_000_000)
        }
    }

    /// Opens an application directly via NSWorkspace and verifies its bundle identifier.
    public func launchVerifiedApplication(_ application: InstalledApplicationIndex.Application) async throws -> NSRunningApplication {
        try Task.checkCancellation()
        let name = application.url.lastPathComponent
        guard InstalledApplicationIndex.isCurrent(application) else {
            throw InputControlError.appLaunchFailed(name)
        }
        // If already running, explicitly activate all its windows too so macOS switches Spaces reliably.
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: application.bundleID).first,
           !existing.isTerminated {
            Self.markInputDispatched()
            _ = await MainActor.run {
                existing.unhide()
                existing.activate(options: [.activateAllWindows])
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        Self.markInputDispatched()
        let app = try await NSWorkspace.shared.openApplication(at: application.url, configuration: config)
        try Task.checkCancellation()
        guard app.bundleIdentifier == application.bundleID else { throw InputControlError.appLaunchFailed(name) }
        for _ in 0..<30 {
            try Task.checkCancellation()
            if app.isActive { return app }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw InputControlError.appLaunchFailed(name)
    }

    private func openApplication(named name: String) async throws {
        if let app = try await InstalledApplicationIndex.shared.resolveFlexible(name) {
            _ = try await launchVerifiedApplication(app)
            return
        }
        // Fallback: match currently running regular GUI applications (handles apps outside standard /Applications roots)
        if let runningApp = findRunningRegularApp(matching: name),
           let bundleURL = runningApp.bundleURL,
           let bundleID = runningApp.bundleIdentifier,
           !AccessibilityService.isForbiddenBundleID(bundleID),
           bundleID.lowercased() != "dev.cloudglide.desktop" {
            let target = InstalledApplicationIndex.Application(url: bundleURL, bundleID: bundleID)
            if InstalledApplicationIndex.isCurrent(target) {
                _ = try await launchVerifiedApplication(target)
                return
            }
            Self.markInputDispatched()
            _ = await MainActor.run {
                runningApp.unhide()
                runningApp.activate(options: [.activateAllWindows])
            }
            try await Task.sleep(for: .milliseconds(200))
            return
        }
        throw InputControlError.appLaunchFailed(name)
    }

    private func findRunningRegularApp(matching query: String) -> NSRunningApplication? {
        let foldedQuery = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTokens = foldedQuery.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !queryTokens.isEmpty else { return nil }

        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  let bid = app.bundleIdentifier,
                  !AccessibilityService.isForbiddenBundleID(bid),
                  bid.lowercased() != "dev.cloudglide.desktop" else { return false }
            let locName = (app.localizedName ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            let tokens = locName.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            guard queryTokens.count <= tokens.count else { return false }
            for i in 0...(tokens.count - queryTokens.count) {
                if Array(tokens[i..<(i + queryTokens.count)]) == queryTokens {
                    return true
                }
            }
            return false
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    // MARK: - macOS Virtual Keycode Map

    public static func modifierKeyCode(for name: String) -> CGKeyCode? {
        switch name.lowercased() {
        case "cmd", "command", "super", "meta": return 55
        case "shift": return 56
        case "opt", "option", "alt": return 58
        case "ctrl", "control": return 59
        default: return nil
        }
    }

    public static func parseKeyChord(key rawKey: String, modifiers rawModifiers: [String]) -> (key: String, modifiers: [String]) {
        var mods = rawModifiers
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "+" {
            return ("plus", mods)
        }
        if trimmed.contains("+") {
            let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count >= 2 {
                let prefix = parts.dropLast()
                let allModifiers = prefix.allSatisfy { modifierKeyCode(for: $0) != nil }
                if allModifiers, let finalKey = parts.last, !finalKey.isEmpty {
                    mods.append(contentsOf: prefix)
                    return (finalKey, mods)
                }
            }
        }
        return (trimmed.isEmpty ? rawKey : trimmed, mods)
    }

    public static func keyCode(for name: String) -> CGKeyCode? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        if name == " " { return 49 }
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "equal": 24, "equals": 24, "plus": 24,
            "9": 25, "7": 26, "-": 27, "minus": 27, "dash": 27, "8": 28,
            "0": 29, "]": 30, "bracketright": 30, "o": 31, "u": 32, "[": 33, "bracketleft": 33,
            "i": 34, "p": 35, "return": 36, "enter": 36, "kpenter": 36,
            "l": 37, "j": 38, "'": 39, "quote": 39, "k": 40, ";": 41, "semicolon": 41,
            "\\": 42, "backslash": 42, ",": 43, "comma": 43,
            "/": 44, "slash": 44, "n": 45, "m": 46, ".": 47, "period": 47, "dot": 47,
            "tab": 48, "space": 49, "spacebar": 49, "`": 50, "grave": 50, "tilde": 50, "backquote": 50,
            "backspace": 51, "delete": 51, "del": 51, "back": 51,
            "escape": 53, "esc": 53, "fn": 63, "globe": 63,
            "left": 123, "arrowleft": 123, "leftarrow": 123,
            "right": 124, "arrowright": 124, "rightarrow": 124,
            "down": 125, "arrowdown": 125, "downarrow": 125,
            "up": 126, "arrowup": 126, "uparrow": 126,
            "home": 115, "pageup": 116, "pgup": 116,
            "forwarddelete": 117, "fwddelete": 117,
            "end": 119, "pagedown": 121, "pgdn": 121,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
        ]
        return map[normalized]
    }
}

/// Delivers a glide's pointer samples from a short-lived time-constrained thread.
///
/// Swift concurrency and ordinary thread sleeps are coalesced (30-40 ms per step was measured on
/// a macOS 26 runner), which turns a 150 ms glide into a few visible jumps. A thread with a
/// time-constraint policy wakes at its 120 Hz deadlines (8.4 ms median, 12.4 ms worst on the same
/// runner) independently of the main thread. Each sample is computed from elapsed time, so a late
/// wake skips ahead rather than slowing the motion, and the final sample is always the target.
private final class PointerGlideRunner: @unchecked Sendable {
    private static let frameNanoseconds: UInt64 = 8_333_333

    private let glide: PointerGlide
    private let source: CGEventSource?
    private let trace: LatencyTrace?
    private let lock = NSLock()
    private var cancelled = false

    init(glide: PointerGlide, source: CGEventSource?, trace: LatencyTrace?) {
        self.glide = glide
        self.source = source
        self.trace = trace
    }

    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let thread = Thread { [self] in
                    Self.requestFrameDeadlines()
                    continuation.resume(with: Result { try deliver() })
                }
                thread.qualityOfService = .userInteractive
                thread.name = "Cloudglide pointer glide"
                thread.start()
            }
        } onCancel: {
            lock.withLock { cancelled = true }
        }
    }

    private func deliver() throws {
        let began = DispatchTime.now().uptimeNanoseconds
        var frame: UInt64 = 0
        while true {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = Double(now - began) / 1e9
            post(glide.position(at: elapsed))
            if glide.isFinished(at: elapsed) { return }
            frame = max(frame + 1, (now - began) / Self.frameNanoseconds + 1)
            Self.wait(until: began + frame * Self.frameNanoseconds)
        }
    }

    private var previous: Point2D?

    private func post(_ point: Point2D) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                  mouseCursorPosition: CGPoint(x: point.x, y: point.y), mouseButton: .left) else {
            return
        }
        if let previous {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - previous.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - previous.y).rounded()))
        }
        if previous == nil, let trace {
            trace.mark(.pointerMoveStarted)
            trace.mark(.inputDispatched)
        }
        previous = point
        event.setIntegerValueField(.eventSourceUserData, value: MacOSInputController.syntheticEventMarker)
        event.post(tap: .cghidEventTap)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func machTicks(nanoseconds: UInt64) -> UInt64 {
        nanoseconds * UInt64(timebase.denom) / UInt64(timebase.numer)
    }

    /// Sleeps until an uptime deadline in nanoseconds, the clock `DispatchTime` reports.
    private static func wait(until deadline: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { return }
        mach_wait_until(mach_absolute_time() + machTicks(nanoseconds: deadline - now))
    }

    /// Asks the scheduler for a periodic real-time slot: about 1 ms of work every frame. If the
    /// request is refused the thread keeps its user-interactive QoS and the motion stays time-based.
    private static func requestFrameDeadlines() {
        var policy = thread_time_constraint_policy_data_t(
            period: UInt32(machTicks(nanoseconds: frameNanoseconds)),
            computation: UInt32(machTicks(nanoseconds: 1_000_000)),
            constraint: UInt32(machTicks(nanoseconds: 2_000_000)),
            preemptible: 1
        )
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &policy) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
    }
}
