import Foundation

/// What a partial transcript most likely asks for. Only targets whose preparation can be hidden
/// or undone are modeled; anything else is left to the normal model turn.
public enum SpeculativeTarget: Hashable, Sendable {
    case application(name: String)
    case website(name: String, host: String)
    case webSearch

    public var key: String {
        switch self {
        case .application(let name): return "app:" + DesktopRequest.fold(name)
        case .website(_, let host): return "web:" + host
        case .webSearch: return "web:www.google.com"
        }
    }

    public var host: String? {
        switch self {
        case .application: return nil
        case .website(_, let host): return host
        case .webSearch: return "www.google.com"
        }
    }
}

public enum SpeculativeVerb: String, Sendable {
    case open
    case upload
    case search
    case play
    case compose
}

public struct SpeculativePrediction: Equatable, Sendable {
    public let target: SpeculativeTarget
    public let verb: SpeculativeVerb?
    /// Confidence for this transcript alone, before stability across partials is considered.
    public let confidence: Double
    /// False when the target sits at the end of the transcript and could still grow
    /// ("YouTube" becoming "YouTube Studio", "Google" becoming "Google Chrome").
    public let targetMayGrow: Bool
}

/// Lexical, allocation-light intent guesser for partial transcripts. It never executes anything:
/// its output only feeds `SpeculationController`, which limits itself to hidden preparation.
public struct SpeculativeIntentPredictor: Sendable {
    public struct Site: Sendable {
        public let aliases: [[String]]
        public let name: String
        public let host: String
        public init(name: String, host: String, aliases: [String]) {
            self.name = name
            self.host = host
            self.aliases = aliases.map { DesktopRequest.tokens($0) }
        }
    }

    public struct App: Sendable {
        public let aliases: [[String]]
        public let name: String
        public init(name: String, aliases: [String]) {
            self.name = name
            self.aliases = (aliases + [name]).map { DesktopRequest.tokens($0) }
        }
    }

    public static let defaultSites: [Site] = [
        Site(name: "YouTube Studio", host: "studio.youtube.com", aliases: ["youtube studio", "yutub studio", "you tube studio", "estudio de youtube"]),
        Site(name: "YouTube Music", host: "music.youtube.com", aliases: ["youtube music", "yutub music"]),
        Site(name: "YouTube", host: "www.youtube.com", aliases: ["youtube", "yutub", "you tube", "yutube"]),
        Site(name: "Gmail", host: "mail.google.com", aliases: ["gmail", "g mail", "correo de google"]),
        Site(name: "Google Drive", host: "drive.google.com", aliases: ["google drive", "drive de google"]),
        Site(name: "Google Docs", host: "docs.google.com", aliases: ["google docs", "documentos de google"]),
        Site(name: "Google Calendar", host: "calendar.google.com", aliases: ["google calendar", "calendario de google"]),
        Site(name: "GitHub", host: "github.com", aliases: ["github", "git hub"]),
        Site(name: "WhatsApp Web", host: "web.whatsapp.com", aliases: ["whatsapp web"]),
        Site(name: "Netflix", host: "www.netflix.com", aliases: ["netflix"]),
        Site(name: "Instagram", host: "www.instagram.com", aliases: ["instagram"]),
        Site(name: "LinkedIn", host: "www.linkedin.com", aliases: ["linkedin", "linked in"]),
        Site(name: "Google", host: "www.google.com", aliases: ["google"])
    ]

    public static let defaultApps: [App] = [
        App(name: "Calculator", aliases: ["calculadora"]),
        App(name: "Chess", aliases: ["ajedrez"]),
        App(name: "Notes", aliases: ["notas"]),
        App(name: "Safari", aliases: []),
        App(name: "Spotify", aliases: ["espotify", "spotifai"]),
        App(name: "Finder", aliases: []),
        App(name: "Mail", aliases: ["correo", "apple mail"]),
        App(name: "Calendar", aliases: ["calendario"]),
        App(name: "Messages", aliases: ["mensajes"]),
        App(name: "TextEdit", aliases: ["text edit", "editor de texto"]),
        App(name: "Preview", aliases: ["vista previa"]),
        App(name: "System Settings", aliases: ["ajustes", "ajustes del sistema", "configuracion", "settings"]),
        App(name: "Photos", aliases: ["fotos"]),
        App(name: "Maps", aliases: ["mapas"]),
        App(name: "Slack", aliases: []),
        App(name: "Discord", aliases: []),
        App(name: "Zoom", aliases: []),
        App(name: "Xcode", aliases: []),
        App(name: "Google Chrome", aliases: ["chrome"])
    ]

    private static let verbs: [String: SpeculativeVerb] = [
        "abre": .open, "abreme": .open, "abrir": .open, "abrirme": .open, "abrame": .open, "abra": .open, "abras": .open,
        "lanza": .open, "inicia": .open, "entra": .open, "ve": .open, "vete": .open, "llevame": .open, "muestrame": .open,
        "open": .open, "launch": .open, "start": .open, "go": .open,
        "sube": .upload, "subir": .upload, "subeme": .upload, "subelo": .upload, "subela": .upload, "publica": .upload,
        "publicar": .upload, "upload": .upload, "publish": .upload, "post": .upload,
        "busca": .search, "buscame": .search, "buscar": .search, "busques": .search, "googlea": .search,
        "search": .search, "find": .search, "look": .search,
        "pon": .play, "ponme": .play, "reproduce": .play, "play": .play,
        "escribe": .compose, "redacta": .compose, "manda": .compose, "envia": .compose, "responde": .compose,
        "write": .compose, "send": .compose, "compose": .compose, "reply": .compose
    ]

    private static let politeLead: Set<String> = [
        "hey", "ey", "oye", "eh", "hola", "cloudglide", "porfa", "please", "ok", "okay", "bueno", "vale", "mira",
        "puedes", "podrias", "me", "quiero", "que", "necesito", "can", "could", "would", "you", "i", "want", "need", "to", "por", "favor"
    ]
    private static let questionLead: Set<String> = [
        "que", "como", "cual", "cuanto", "cuantos", "quien", "donde", "por", "what", "how", "which", "why", "who", "where", "is", "are", "does", "do"
    ]
    private static let deferredLead: Set<String> = [
        "no", "nunca", "jamas", "si", "cuando", "luego", "despues", "dont", "don", "never", "if", "when", "later", "after", "before"
    ]
    private static let correctionMarkers: [[String]] = [
        ["no", "mejor"], ["mejor"], ["espera"], ["perdon"], ["en", "realidad"], ["actually"], ["instead"], ["wait"], ["sorry"], ["no", "no"]
    ]
    private static let abandonMarkers: [[String]] = [
        ["never", "mind"], ["nevermind"], ["olvidalo"], ["olvida", "eso"], ["dejalo"], ["cancela"], ["cancel"], ["forget", "it"]
    ]
    private static let phraseStops: Set<String> = [
        "y", "and", "then", "luego", "para", "to", "en", "in", "with", "con", "que", "that", "por", "on", "a", "al"
    ]
    private static let articles: Set<String> = [
        "el", "la", "los", "las", "un", "una", "the", "mi", "my", "app", "aplicacion", "programa", "de"
    ]

    public let sites: [Site]
    public let apps: [App]

    public init(sites: [Site] = SpeculativeIntentPredictor.defaultSites, apps: [App] = SpeculativeIntentPredictor.defaultApps) {
        self.sites = sites
        self.apps = apps
    }

    public func predict(_ transcript: String) -> SpeculativePrediction? {
        guard transcript.count <= 280 else { return nil }
        var tokens = DesktopRequest.tokens(transcript)
        guard !tokens.isEmpty else { return nil }
        if Self.lastMatch(of: Self.abandonMarkers, in: tokens) != nil { return nil }
        tokens = Self.lastClause(tokens)
        tokens = Self.dropLead(tokens)
        guard let first = tokens.first else { return nil }
        if Self.deferredLead.contains(first) || Self.questionLead.contains(first) { return nil }

        let verbIndex = tokens.firstIndex { Self.verbs[$0] != nil }
        let verb = verbIndex.map { Self.verbs[tokens[$0]]! }
        let searchFrom = verbIndex.map { $0 + 1 } ?? 0

        if let (site, end, grows) = matchSite(tokens, from: searchFrom) {
            let target: SpeculativeTarget = site.host == "www.google.com" && verb == .search
                ? .webSearch : .website(name: site.name, host: site.host)
            return make(target, verb: verb, endsAt: end, count: tokens.count, grows: grows)
        }
        if verb == .search {
            return SpeculativePrediction(target: .webSearch, verb: verb, confidence: 0.5, targetMayGrow: false)
        }
        if let (app, end, grows) = matchApp(tokens, from: searchFrom) {
            return make(.application(name: app.name), verb: verb, endsAt: end, count: tokens.count, grows: grows)
        }
        guard let verbIndex, verb == .open else { return nil }
        var phrase: [String] = []
        for token in tokens[(verbIndex + 1)...] {
            if Self.phraseStops.contains(token) && !phrase.isEmpty { break }
            if phrase.isEmpty && (Self.articles.contains(token) || Self.phraseStops.contains(token)) { continue }
            phrase.append(token)
            if phrase.count == 3 { break }
        }
        guard !phrase.isEmpty else { return nil }
        let grows = verbIndex + 1 + phrase.count >= tokens.count
        return make(.application(name: phrase.joined(separator: " ")), verb: verb, endsAt: tokens.count, count: tokens.count, grows: grows, base: 0.5)
    }

    private func make(_ target: SpeculativeTarget, verb: SpeculativeVerb?, endsAt: Int, count: Int, grows: Bool, base: Double = 0.62) -> SpeculativePrediction {
        var confidence = verb == nil ? 0.35 : base
        let mayGrow = grows && endsAt >= count
        if mayGrow { confidence *= 0.65 }
        return SpeculativePrediction(target: target, verb: verb, confidence: confidence, targetMayGrow: mayGrow)
    }

    private func matchSite(_ tokens: [String], from start: Int) -> (Site, Int, Bool)? {
        var best: (Site, Int, Int, Bool)?
        for site in sites {
            for alias in site.aliases {
                guard let at = Self.find(alias, in: tokens, from: start) else { continue }
                if best == nil || alias.count > best!.2 || (alias.count == best!.2 && at < best!.1 - best!.2) {
                    let longer = sites.contains { other in
                        other.aliases.contains { $0.count > alias.count && Array($0.prefix(alias.count)) == alias }
                    }
                    best = (site, at + alias.count, alias.count, longer)
                }
            }
        }
        return best.map { ($0.0, $0.1, $0.3) }
    }

    private func matchApp(_ tokens: [String], from start: Int) -> (App, Int, Bool)? {
        var best: (App, Int, Int)?
        for app in apps {
            for alias in app.aliases {
                guard let at = Self.find(alias, in: tokens, from: start) else { continue }
                if best == nil || alias.count > best!.2 { best = (app, at + alias.count, alias.count) }
            }
        }
        guard let best else { return nil }
        let matched = best.2
        let longer = apps.contains { other in
            other.aliases.contains { $0.count > matched && Array($0.prefix(matched)) == Array(tokens[(best.1 - matched)..<best.1]) }
        }
        return (best.0, best.1, longer)
    }

    private static func find(_ alias: [String], in tokens: [String], from start: Int) -> Int? {
        guard !alias.isEmpty, tokens.count - start >= alias.count, start >= 0 else { return nil }
        var i = start
        while i + alias.count <= tokens.count {
            if Array(tokens[i..<(i + alias.count)]) == alias { return i }
            i += 1
        }
        return nil
    }

    private static func lastMatch(of markers: [[String]], in tokens: [String]) -> Int? {
        var result: Int?
        for marker in markers {
            var i = 0
            while i + marker.count <= tokens.count {
                if Array(tokens[i..<(i + marker.count)]) == marker {
                    let end = i + marker.count
                    if result == nil || end > result! { result = end }
                }
                i += 1
            }
        }
        return result
    }

    /// The words after the last self-correction ("abre YouTube, no, mejor Spotify"), ignoring
    /// a trailing marker such as "instead" that leaves nothing after it.
    private static func lastClause(_ tokens: [String]) -> [String] {
        var clauses: [[String]] = [[]]
        var i = 0
        while i < tokens.count {
            if let marker = correctionMarkers.filter({ i + $0.count <= tokens.count && Array(tokens[i..<(i + $0.count)]) == $0 })
                .max(by: { $0.count < $1.count }) {
                clauses.append([])
                i += marker.count
            } else {
                clauses[clauses.count - 1].append(tokens[i])
                i += 1
            }
        }
        return clauses.last(where: { !$0.isEmpty }) ?? []
    }

    private static func dropLead(_ tokens: [String]) -> [String] {
        var index = 0
        while index < tokens.count, politeLead.contains(tokens[index]), verbs[tokens[index]] == nil {
            if questionLead.contains(tokens[index]), index + 1 < tokens.count, verbs[tokens[index + 1]] == nil,
               !politeLead.contains(tokens[index + 1]) {
                break
            }
            index += 1
        }
        return Array(tokens[index...])
    }
}

// MARK: - Preparation

/// Preparation that leaves the screen, focus and running processes unchanged.
public enum PrewarmAction: Hashable, Sendable {
    case resolveApplication(String)
    case resolveHost(String)

    public var label: String {
        switch self {
        case .resolveApplication(let name): return "resolve-app:\(name)"
        case .resolveHost(let host): return "dns:\(host)"
        }
    }
}

public struct SpeculationPolicy: Sendable {
    public var threshold: Double
    public var maxActionsPerUtterance: Int

    public init(threshold: Double = 0.5, maxActionsPerUtterance: Int = 6) {
        self.threshold = threshold
        self.maxActionsPerUtterance = maxActionsPerUtterance
    }

    public func plan(for target: SpeculativeTarget, confidence: Double) -> PrewarmAction? {
        guard confidence >= threshold else { return nil }
        switch target {
        case .application(let name): return .resolveApplication(name)
        case .website, .webSearch: return target.host.map(PrewarmAction.resolveHost)
        }
    }
}

/// Side effects the controller may request. Implementations must not change anything the user
/// can see or interact with: no windows, no focus changes, no launched processes.
public protocol SpeculationEffects: Sendable {
    func resolveApplication(_ name: String) async -> Bool
    func resolveHost(_ host: String) async -> Bool
}

public enum SpeculationVerdict: Equatable, Sendable {
    /// No preparation was dispatched for this utterance.
    case idle
    /// The final transcript asks for the prepared target.
    case hit(SpeculativeTarget)
    /// Preparation was dispatched only for targets the final transcript does not ask for.
    case miss(predicted: [SpeculativeTarget], final: SpeculativeTarget?)

    /// Short form for latency traces: `idle`, `hit:<target>` or `miss:<predicted>-><final>`.
    public var traceLabel: String {
        switch self {
        case .idle: return "idle"
        case .hit(let target): return "hit:\(target.key)"
        case .miss(let predicted, let final):
            return "miss:\(predicted.map(\.key).joined(separator: ","))->\(final?.key ?? "none")"
        }
    }
}

public struct SpeculationLedger: Equatable, Sendable {
    public var utterances = 0
    public var partialsObserved = 0
    public var actionsDispatched = 0
    public var hits = 0
    public var misses = 0
    public var idle = 0
    public var wastedActions = 0
    public var predictorMicros: Double = 0
    public init() {}
}

/// Turns streaming partial transcripts into bounded preparation.
/// No method awaits an effect, so the committed path keeps its latency. Utterance identifiers
/// must increase; an utterance stops accepting partials once it is finalized or cancelled, so
/// messages delivered out of order cannot start work for a closed or superseded utterance.
public actor SpeculationController {
    public struct Dispatch: Equatable, Sendable {
        public let action: PrewarmAction
        public let target: SpeculativeTarget
        public let confidence: Double
    }

    private let predictor: SpeculativeIntentPredictor
    private let policy: SpeculationPolicy
    private let effects: any SpeculationEffects

    private var utterance: UInt64 = 0
    private var highestClosed: UInt64 = 0
    private var isOpen = false
    private var lastKey: String?
    private var stable = 0
    private var dispatched: Set<PrewarmAction> = []
    private var dispatchedTargets: [String: SpeculativeTarget] = [:]
    private var actionsPerTarget: [String: Int] = [:]
    private var nextEffectID: UInt64 = 0
    private var pendingEffects: [UInt64: (key: String, task: Task<Void, Never>)] = [:]
    public private(set) var ledger = SpeculationLedger()

    public init(predictor: SpeculativeIntentPredictor = SpeculativeIntentPredictor(), policy: SpeculationPolicy = SpeculationPolicy(), effects: any SpeculationEffects) {
        self.predictor = predictor
        self.policy = policy
        self.effects = effects
    }

    /// Opens a new utterance. Identifiers at or below the current or any closed one are ignored,
    /// including one whose `finalize` or `cancel` arrived before its `beginUtterance`.
    public func beginUtterance(_ id: UInt64) {
        guard id > utterance, id > highestClosed else { return }
        closeCurrent(keeping: nil)
        utterance = id
        isOpen = true
        ledger.utterances += 1
    }

    @discardableResult
    public func observePartial(_ text: String, utterance id: UInt64) -> [Dispatch] {
        guard isOpen, id == utterance else { return [] }
        ledger.partialsObserved += 1
        let start = MonotonicClock.nowMs()
        let prediction = predictor.predict(text)
        ledger.predictorMicros += (MonotonicClock.nowMs() - start) * 1_000
        guard let prediction else {
            lastKey = nil
            stable = 0
            return []
        }
        let key = prediction.target.key
        stable = key == lastKey ? stable + 1 : 1
        lastKey = key
        let confidence = min(0.98, prediction.confidence + 0.2 * Double(min(stable - 1, 2)))
        guard let action = policy.plan(for: prediction.target, confidence: confidence),
              !dispatched.contains(action),
              dispatched.count < policy.maxActionsPerUtterance else {
            return []
        }
        dispatched.insert(action)
        dispatchedTargets[key] = prediction.target
        actionsPerTarget[key, default: 0] += 1
        ledger.actionsDispatched += 1
        run(action, key: key)
        return [Dispatch(action: action, target: prediction.target, confidence: confidence)]
    }

    /// Closes the utterance and classifies what was prepared against the final transcript.
    public func finalize(_ text: String, utterance id: UInt64) -> SpeculationVerdict {
        guard isOpen, id == utterance else {
            highestClosed = max(highestClosed, id)
            return .idle
        }
        let final = predictor.predict(text)?.target
        let finalKey = final?.key
        defer { closeCurrent(keeping: finalKey) }
        guard !dispatchedTargets.isEmpty else {
            ledger.idle += 1
            return .idle
        }
        let hitTarget = finalKey.flatMap { dispatchedTargets[$0] }
        let wrong = dispatchedTargets.filter { $0.key != finalKey }
        ledger.wastedActions += wrong.keys.reduce(0) { $0 + (actionsPerTarget[$1] ?? 0) }
        dispatchedTargets.removeAll()
        actionsPerTarget.removeAll()
        if let hitTarget {
            ledger.hits += 1
            return .hit(hitTarget)
        }
        ledger.misses += 1
        return .miss(predicted: Array(wrong.values), final: final)
    }

    /// A decode failure, an abandoned decode or a stopped session: close the utterance without a
    /// verdict and cancel its lookups that have not started. A closed utterance is left alone.
    public func cancel(utterance id: UInt64) {
        guard id == utterance, isOpen else {
            highestClosed = max(highestClosed, id)
            return
        }
        closeCurrent(keeping: nil)
    }

    /// Effects still running. Completed effects are released as soon as they finish.
    public var pendingEffectCount: Int { pendingEffects.count }

    /// Waits for effects that are still running. Benchmarks and tests only.
    public func drain() async {
        while let (_, entry) = pendingEffects.first {
            await entry.task.value
        }
    }

    private func run(_ action: PrewarmAction, key: String) {
        let effects = effects
        nextEffectID &+= 1
        let id = nextEffectID
        pendingEffects[id] = (key, Task(priority: .utility) { [weak self] in
            switch action {
            case .resolveApplication(let name): _ = await effects.resolveApplication(name)
            case .resolveHost(let host): _ = await effects.resolveHost(host)
            }
            await self?.effectFinished(id)
        })
    }

    private func effectFinished(_ id: UInt64) {
        pendingEffects[id] = nil
    }

    /// Cancels lookups for every target except `keeping`. Lookups already issued complete.
    private func closeCurrent(keeping key: String?) {
        if !dispatchedTargets.isEmpty {
            ledger.wastedActions += actionsPerTarget.values.reduce(0, +)
        }
        for (_, entry) in pendingEffects where entry.key != key {
            entry.task.cancel()
        }
        if isOpen { highestClosed = max(highestClosed, utterance) }
        isOpen = false
        lastKey = nil
        stable = 0
        dispatched.removeAll()
        dispatchedTargets.removeAll()
        actionsPerTarget.removeAll()
    }
}
