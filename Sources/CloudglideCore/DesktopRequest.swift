import Foundation

/// App-agnostic parser and semantic risk classifier for direct desktop actions (English and Spanish).
/// Returns `nil` for compound, negated, ambiguous, or non-direct instructions so the
/// general visual model can take over.
public enum DesktopRequest: Equatable, Sendable {
    public enum ControlHint: String, Equatable, Sendable {
        case any
        case button
        case tab
        case link
        case menuItem
        case textField
        case checkbox
    }

    public enum ScrollDirection: String, Equatable, Sendable {
        case up
        case down
        case left
        case right
    }

    public enum ShortcutKind: String, Equatable, Sendable {
        case copy
        case selectAll
        case nextTab
        case previousTab
        case newTab
        case closeTab
        case reload
        case addressBar
        case goBack
        case goForward
        case save
        case zoomIn
        case zoomOut
        case tabKey
        case shiftTabKey
        case escape
        case undo
        case redo
        case find
    }

    case click(target: String, hint: ControlHint)
    case point(target: String, hint: ControlHint, moveCursor: Bool)
    case typeText(String)
    case scroll(direction: ScrollDirection, amount: Int)
    case shortcut(ShortcutKind)
    case findInPage(query: String)

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,"))

    private static let quotePairs: [(Character, Character)] = [
        ("\"", "\""),
        ("'", "'"),
        ("«", "»"),
        ("“", "”")
    ]

    private static let politePrefixPattern = #"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|hi|hello|cloudglide|please|por\s+favor|porfa|disculpa|perdona|excuse\s+me|sorry|a\s+ver|bueno|vale|ok|okay|alright)[,¿¡!?\s]+)+"#
    private static let politeModalPattern = #"(?i)^(?:(?:me\s+)?(?:puedes|podr[ií]as|pod[eé]s)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+|(?:can|could|would)\s+you\s+(?:please\s+)?|i\s+(?:want|would\s+like|need)\s+(?:you\s+)?to\s+)"#
    private static let trailingPolitePattern = #"(?i)[,\s]+(?:por\s+favor|porfa|please)$"#

    private static let negatedOrDeferredPattern = #"(?i)^(?:no|don'?t|do\s+not|never|nunca|jam[aá]s|if|when|later|after|before|si|cuando|luego|despu[eé]s|m[aá]s\s+tarde|antes)\s+"#

    private static let compoundConnectorPattern = #"(?i)(?:(?:\s+y\s+|,\s*)(?:luego|despu[eé]s|despues|entonces|ahora)\b|(?:\s+and\s+|,\s*)(?:then|after|afterwards)\b|(?:\s+y\s+|,\s*)(?:haz\s+clic|haz\s+click|hacer\s+clic|clica|clickea|clic|click|pulsa|pulsar|presiona|presionar|toca|escribe|escribir|dicta|teclea|se[ñn]ala|apunta|sube|baja|despl[aá]zate|desplazate|haz\s+scroll|copia|copiar|pega|pegar|corta|selecciona|seleccionar|abre|abrir|cierra|cerrar|env[ií]a|envia|enviar|manda|mandar|borra|borrar|elimina|eliminar|confirma|confirmar|paga|pagar|compra|comprar|busca|buscar|guarda|guardar|dale|cambia|pasa|ve\s+a|deshaz|rehaz)\b|(?:\s+and\s+|,\s*)(?:click|press|tap|hit|type|write|dictate|point|hover|scroll|copy|paste|cut|select|open|close|send|submit|delete|remove|erase|confirm|pay|buy|search|find|save|switch|go\s+to|undo|redo)\b|\b(?:antes\s+de|despu[eé]s\s+de|despues\s+de|para\s+luego)\s+|\b(?:before|after)\s+(?:clicking|pressing|typing|sending|deleting|opening|closing|scrolling|that)\b)"#

    private static let ambiguousTargets: Set<String> = [
        "eso", "esto", "aquello", "algo", "ahi", "alli", "aqui", "aca", "alla",
        "lo mismo", "lo de antes", "lo anterior", "lo siguiente",
        "el cursor", "mi cursor", "cursor", "el puntero", "el raton", "el mouse",
        "el boton", "un boton", "ese boton", "este boton", "aquel boton",
        "el primero", "la primera", "el segundo", "la segunda", "el tercero", "la tercera",
        "el ultimo", "la ultima", "el primer boton", "el segundo boton", "el ultimo boton",
        "el enlace", "ese enlace", "este enlace", "el link", "ese link", "este link",
        "la pestana", "esa pestana", "esta pestana", "otra pestana",
        "el campo", "ese campo", "este campo", "la casilla", "esa casilla",
        "la opcion", "esa opcion", "el icono", "ese icono", "el elemento", "ese elemento",
        "la ventana", "esta ventana", "la pantalla", "esta pantalla",
        "that", "this", "it", "something", "here", "there",
        "the same", "previous", "next",
        "the cursor", "my cursor", "the pointer", "pointer", "the mouse", "mouse",
        "the button", "a button", "that button", "this button",
        "the first", "the second", "the third", "the last",
        "the first button", "the second button", "the last button",
        "the link", "that link", "this link",
        "the tab", "that tab", "this tab", "another tab",
        "the field", "that field", "this field",
        "the checkbox", "that checkbox", "this checkbox",
        "the option", "that option", "the icon", "that icon",
        "the element", "that element",
        "the window", "this window", "the screen", "this screen"
    ]

    // MARK: - Parsing

    public static func parse(_ input: String, requireQuotedDictation: Bool = false) -> Self? {
        guard !input.isEmpty, input.count <= 280 else { return nil }
        guard !input.contains(where: { $0.isNewline || ($0.isASCII && ($0.asciiValue ?? 32) < 32) }) else {
            return nil
        }

        let cleaned = trimUtterance(input)
        guard !cleaned.isEmpty, cleaned.count <= 260 else { return nil }

        // Reject negated, conditional, or deferred commands immediately.
        if cleaned.range(of: negatedOrDeferredPattern, options: .regularExpression) != nil {
            return nil
        }

        // Reject multi-command separators (semicolons, shell chains) outside dictation?
        // Reject them globally to avoid partial acceptance of compound instructions.
        if cleaned.range(of: #"(?:;|&&|\|\|)"#, options: .regularExpression) != nil {
            return nil
        }

        // Reject compound commands before matching any single action.
        if cleaned.range(of: compoundConnectorPattern, options: .regularExpression) != nil {
            return nil
        }

        let command = stripPoliteModal(cleaned)
        let unwrapped = command.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !unwrapped.isEmpty else { return nil }
        let folded = fold(unwrapped)

        // 1. In-page find with literal query (Cmd+F + typeText verbatim, zero LLM latency).
        if let query = parseFindInPage(unwrapped) {
            return .findInPage(query: query)
        }

        // 2. Everyday keyboard shortcuts (checked before generic click/press so "press tab" / "pulsa tabulador" resolves here).
        if let shortcut = parseShortcut(folded) {
            return .shortcut(shortcut)
        }

        // 2. Scrolling commands (strictly excluding volume, brightness, file uploads, etc.).
        if let scroll = parseScroll(folded) {
            return scroll
        }

        // 3. Dictation into focused editable field without submitting.
        if let text = parseTypeText(command, requireQuotes: requireQuotedDictation) {
            return .typeText(text)
        }

        // 4. Point / hover commands.
        if let point = parsePoint(unwrapped) {
            return point
        }

        // 5. Click / press commands.
        if let click = parseClick(unwrapped) {
            return click
        }

        return nil
    }

    // MARK: - Semantic Safety Checks (Complementing SafetyPolicy)

    /// Bundle IDs of terminal emulators where local blind typing or mutation must never run.
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "com.mitchellh.ghostty",
        "co.zeit.hyper",
        "org.tabby",
        "com.panic.Prompt",
        "com.termius-dmg.mac",
        "com.raphaelamorim.rio",
        "com.wavesoftware.waveterm",
        "dev.commandline.waveterm"
    ]

    /// Bundle IDs of credential managers and system security/permission prompts.
    public static let restrictedSecurityBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.SecurityAgent",
        "com.apple.CoreAuthUI",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.coreservices.uiagent",
        "com.apple.CoreServices.UIAgent",
        "com.apple.authorizationhost",
        "com.apple.installer",
        "com.apple.systempreferences",
        "org.keepassxc.keepassxc",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop",
        "com.nordpass.macos",
        "ch.proton.pass"
    ]

    public static func isTerminalApp(appName: String, bundleID: String) -> Bool {
        if !bundleID.isEmpty && terminalBundleIDs.contains(bundleID) {
            return true
        }
        let combined = fold(appName + " " + bundleID)
        let tokens = ["terminal", "iterm", "warp", "kitty", "alacritty", "wezterm", "ghostty", "hyper", "tabby", "termius", "konsole", "xterm", "waveterm"]
        return tokens.contains { combined.contains($0) }
    }

    public static func isRestrictedSecurityApp(appName: String, bundleID: String) -> Bool {
        if !bundleID.isEmpty && restrictedSecurityBundleIDs.contains(bundleID) {
            return true
        }
        let combined = fold(appName + " " + bundleID)
        let tokens = ["keychain", "password", "keepass", "1password", "bitwarden", "lastpass", "dashlane", "enpass", "nordpass", "securityagent", "coreauth", "authorizationhost", "uiagent", "contrasena"]
        return tokens.contains { combined.contains($0) }
    }

    /// Detects credential inputs by AX role/subrole/labels/masked value.
    public static func isCredentialField(
        role: String,
        subrole: String,
        labels: [String],
        value: String
    ) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let trimmedVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedVal.count >= 2 && trimmedVal.allSatisfy({ $0 == "•" || $0 == "●" || $0 == "*" || $0 == "·" }) {
            return true
        }
        let combined = fold(labels.joined(separator: " "))
        guard !combined.isEmpty else { return false }
        let credentialTerms = [
            "password", "passwd", "contrasena", "clave", "passcode", "passphrase",
            "pin", "otp", "2fa", "mfa", "codigo de verificacion", "verification code",
            "security code", "codigo de seguridad", "api key", "apikey", "access token",
            "secret", "secreto", "credencial", "credential", "cvv", "cvc",
            "credit card", "tarjeta de credito", "numero de tarjeta", "card number",
            "iban", "private key", "clave privada", "seed phrase", "recovery key"
        ]
        return containsWholeTerm(in: combined, terms: credentialTerms)
    }

    /// Detects embedded terminal panes inside IDEs or browsers via AX labels/roles.
    public static func isEmbeddedTerminalContext(labels: [String]) -> Bool {
        let combined = fold(labels.joined(separator: " "))
        guard !combined.isEmpty else { return false }
        let terminalTerms = [
            "terminal", "xterm", "consola", "console", "shell", "zsh", "bash", "fish",
            "pty", "tty", "vterm", "powershell", "linea de comandos", "command line"
        ]
        return containsWholeTerm(in: combined, terms: terminalTerms)
    }

    /// Detects permission, privacy, or OS authorization dialogs from window/sheet text.
    public static func isPermissionDialogContext(
        windowRole: String,
        windowSubrole: String,
        contextTexts: [String]
    ) -> Bool {
        let combined = fold(contextTexts.joined(separator: " "))
        guard !combined.isEmpty else { return false }

        let strongPermissionPhrases = [
            "would like to", "quisiera", "quiere controlar", "wants to access",
            "quiere acceder", "solicita acceso", "requesting access",
            "grabacion de pantalla", "screen recording", "accesibilidad", "accessibility",
            "privacidad y seguridad", "privacy & security", "permisos del sistema",
            "system permissions", "touch id", "administrador", "administrator password",
            "llavero", "keychain", "controlar este ordenador", "control this computer",
            "keystrokes from any application", "pulsar teclas", "microphone access",
            "acceso al microfono", "acceso a la camara", "camera access",
            "ubicacion", "location access", "notificaciones", "allow notifications",
            "permitir notificaciones", "permitir acceso", "allow access",
            "abrir ajustes del sistema", "open system settings"
        ]
        if strongPermissionPhrases.contains(where: { combined.contains($0) }) {
            return true
        }

        let isDialogLike = windowRole == "AXSheet" || windowRole == "AXDialog" ||
            windowSubrole == "AXDialog" || windowSubrole == "AXSystemDialog" || windowSubrole == "AXStandardAlert"
        if isDialogLike {
            let dialogPermissionTerms = [
                "permiso", "permisos", "permission", "permissions",
                "permitir", "no permitir", "allow", "dont allow", "deny", "denegar",
                "autorizar", "authorize", "confiar", "trust", "autenticar", "authenticate",
                "privacidad", "privacy", "acceso", "access"
            ]
            if containsWholeTerm(in: combined, terms: dialogPermissionTerms) {
                return true
            }
        }
        return false
    }

    /// Returns a non-nil risk reason if clicking/interacting with the described control or dialog
    /// could send, delete, confirm an expense/purchase, or approve a permission prompt.
    public static func riskyClickReason(
        userText: String,
        controlLabels: [String],
        windowTitle: String,
        dialogTexts: [String],
        windowRole: String,
        windowSubrole: String
    ) -> String? {
        if isPermissionDialogContext(windowRole: windowRole, windowSubrole: windowSubrole, contextTexts: [windowTitle] + dialogTexts + controlLabels) {
            return "Interaction touches a permission or authorization dialog."
        }

        let targetText = fold(([userText] + controlLabels).joined(separator: " "))
        let allContextText = fold(([userText, windowTitle] + controlLabels + dialogTexts).joined(separator: " "))

        let permissionButtonTerms = [
            "permitir", "no permitir", "allow", "allow once", "allow always",
            "autorizar", "authorize", "conceder", "grant", "confiar", "trust",
            "aprobar", "approve"
        ]
        if containsWholeTerm(in: targetText, terms: permissionButtonTerms) {
            return "Control looks like a permission or approval action."
        }

        let sendTerms = [
            "enviar", "envia", "envialo", "mandar", "manda", "send", "submit",
            "publicar", "publica", "post", "responder", "reply", "compartir", "share",
            "entregar", "deliver", "emitir", "transmitir"
        ]
        if containsWholeTerm(in: targetText, terms: sendTerms) {
            return "Control may send, submit, or publish content."
        }

        let deleteTerms = [
            "borrar", "borra", "eliminar", "elimina", "suprimir", "suprime",
            "quitar", "vaciar papelera", "papelera", "delete", "remove", "erase",
            "trash", "empty trash", "purge", "destroy", "wipe", "format", "formatear",
            "desinstalar", "uninstall", "revocar", "revoke", "restablecer", "reset",
            "permanently", "definitivamente"
        ]
        if containsWholeTerm(in: targetText, terms: deleteTerms) {
            return "Control may delete, erase, or reset data."
        }

        let expenseTerms = [
            "pagar", "paga", "pago", "comprar", "compra", "checkout", "pay", "buy",
            "purchase", "place order", "realizar pedido", "confirmar pedido",
            "confirmar compra", "confirmar pago", "finalizar compra", "confirm payment",
            "confirm order", "suscribirse", "suscribirme", "subscribe", "contratar",
            "transferir", "transferencia", "abonar", "cobrar", "facturar", "charge",
            "donar", "donate", "propina", "apple pay", "gasto", "gastos", "expense",
            "autorizar pago", "authorize payment"
        ]
        if containsWholeTerm(in: targetText, terms: expenseTerms) {
            return "Control may confirm a purchase, payment, or expense."
        }

        // Generic confirmation button ("OK", "Confirm", "Continue", "Yes", "Aceptar", etc.) inside a risky dialog.
        let confirmButtonTerms = ["aceptar", "confirmar", "continuar", "ok", "si", "yes", "confirm", "continue", "done", "proceed"]
        let isDialogLike = windowRole == "AXSheet" || windowRole == "AXDialog" ||
            windowSubrole == "AXDialog" || windowSubrole == "AXSystemDialog" || windowSubrole == "AXStandardAlert"
        if isDialogLike && containsWholeTerm(in: targetText, terms: confirmButtonTerms) {
            if containsWholeTerm(in: allContextText, terms: deleteTerms + expenseTerms + sendTerms) ||
                allContextText.range(of: #"(?:€|\$|£|usd|eur)\s*\d|\d\s*(?:€|\$|£|usd|eur)"#, options: .regularExpression) != nil {
                return "Dialog confirmation involves a sensitive or irreversible action."
            }
        }

        return nil
    }

    /// Normalizes text for case-insensitive, diacritic-insensitive comparison.
    public static func fold(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES"))
        let cleaned = folded.replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func tokens(_ text: String) -> [String] {
        fold(text).split(separator: " ").map(String.init)
    }

    // MARK: - Private Parsing Helpers

    private static func trimUtterance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: politePrefixPattern, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: trailingPolitePattern, with: "", options: .regularExpression)
        return text.trimmingCharacters(in: outerTrimSet)
    }

    private static func stripPoliteModal(_ text: String) -> String {
        let stripped = text.replacingOccurrences(of: politeModalPattern, with: "", options: .regularExpression)
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    private static func parseShortcut(_ folded: String) -> ShortcutKind? {
        switch folded {
        case "copia", "copiar", "copialo", "copiala", "copia eso", "copia esto",
             "copia la seleccion", "copia el texto", "copiar seleccion", "copiar texto",
             "copy", "copy it", "copy that", "copy this", "copy selection",
             "copy the selection", "copy text", "copy the text":
            return .copy

        case "selecciona todo", "seleccionar todo", "marca todo", "marcar todo", "elige todo",
             "select all", "select everything":
            return .selectAll

        case "pestana siguiente", "siguiente pestana", "pasa a la siguiente pestana",
             "pasa a la pestana siguiente", "ve a la siguiente pestana", "ve a la pestana siguiente",
             "cambia a la siguiente pestana", "cambia a la pestana siguiente", "ir a la siguiente pestana",
             "next tab", "switch to next tab", "switch to the next tab",
             "go to next tab", "go to the next tab":
            return .nextTab

        case "pestana anterior", "anterior pestana", "pasa a la pestana anterior",
             "ve a la pestana anterior", "vuelve a la pestana anterior",
             "cambia a la pestana anterior", "ir a la pestana anterior",
             "previous tab", "prev tab", "switch to previous tab", "switch to the previous tab",
             "go to previous tab", "go to the previous tab", "back to previous tab":
            return .previousTab

        case "pulsa tabulador", "pulsa el tabulador", "presiona tabulador", "presiona el tabulador",
             "pulsa tab", "presiona tab", "tabulador", "siguiente campo",
             "press tab", "hit tab", "tab", "tab key", "next field":
            return .tabKey

        case "pulsa shift tab", "presiona shift tab", "pulsa mayusculas tabulador",
             "tabulador atras", "campo anterior",
             "press shift tab", "hit shift tab", "shift tab", "previous field":
            return .shiftTabKey

        case "pulsa escape", "presiona escape", "pulsa esc", "presiona esc", "tecla escape",
             "press escape", "hit escape", "press esc", "hit esc", "escape", "escape key":
            return .escape

        case "deshaz", "deshacer", "deshaz eso", "deshaz el ultimo cambio", "deshacer el ultimo cambio",
             "undo", "undo that", "undo last change", "undo the last change":
            return .undo

        case "rehaz", "rehacer", "rehaz eso",
             "redo", "redo that", "redo last change":
            return .redo

        case "abre buscar", "buscar en la pagina", "busca en la pagina", "buscar en esta pagina",
             "busca en esta pagina", "abre el buscador",
             "open find", "find in page", "find on page", "find on this page",
             "search in page", "search on page", "search this page":
            return .find

        case "nueva pestana", "abre una nueva pestana", "abre nueva pestana", "abrir nueva pestana",
             "abrir una nueva pestana", "crea una nueva pestana",
             "new tab", "open a new tab", "open new tab":
            return .newTab

        case "cierra esta pestana", "cierra la pestana", "cerrar esta pestana", "cerrar la pestana",
             "cierra pestana", "cerrar pestana",
             "close tab", "close this tab", "close the tab":
            return .closeTab

        case "recarga", "recargar", "recarga la pagina", "recargar la pagina", "recarga esta pagina",
             "actualiza la pagina", "actualizar la pagina", "refresca la pagina", "refrescar la pagina",
             "reload", "reload page", "reload this page", "reload the page",
             "refresh", "refresh page", "refresh this page", "refresh the page":
            return .reload

        case "barra de direcciones", "enfoca la barra de direcciones", "ve a la barra de direcciones",
             "selecciona la url", "selecciona la direccion",
             "address bar", "focus address bar", "focus the address bar", "select address bar", "select url":
            return .addressBar

        case "pagina anterior", "ve atras", "ir atras", "vuelve atras", "volver atras", "retrocede",
             "go back", "previous page", "navigate back":
            return .goBack

        case "pagina siguiente", "ve adelante", "ir adelante", "avanza",
             "go forward", "next page", "navigate forward":
            return .goForward

        case "guarda", "guardar", "guarda esto", "guarda el archivo", "guardar archivo", "guarda los cambios",
             "save", "save file", "save this", "save changes", "save document":
            return .save

        case "acerca", "acerca un poco", "acercar", "haz zoom", "hacer zoom", "aumenta el zoom", "sube el zoom",
             "zoom in", "zoom in a bit", "zoom in a little", "zoom in more", "increase zoom":
            return .zoomIn

        case "aleja", "aleja un poco", "alejar", "quita zoom", "baja el zoom", "reduce el zoom",
             "zoom out", "zoom out a bit", "zoom out a little", "zoom out more", "decrease zoom":
            return .zoomOut

        default:
            return nil
        }
    }

    /// Parses direct in-page search commands ("busca la palabra X en esta página", "find X on this page")
    /// preserving the query verbatim so Cloudglide executes native Cmd+F + typeText with zero LLM latency.
    private static func parseFindInPage(_ text: String) -> String? {
        let patterns: [String] = [
            // Spanish: "busca (la palabra|el texto|la frase|el término)? X en (esta|la) página / aquí / este documento"
            #"(?i)^(?:busca|buscar|encuentra|encontrar|localiza|localizar)\s+(?:(?:la\s+palabra|el\s+texto|la\s+frase|el\s+t[eé]rmino)\s+)?(.+?)\s+(?:en\s+(?:esta\s+p[aá]gina|la\s+p[aá]gina|este\s+documento|el\s+documento|este\s+archivo|el\s+archivo|esta\s+pantalla|la\s+pantalla)|aqu[ií])$"#,
            // Spanish: "busca en (esta|la) página (la palabra|el texto)? X"
            #"(?i)^(?:busca|buscar|encuentra|encontrar)\s+en\s+(?:esta\s+p[aá]gina|la\s+p[aá]gina|este\s+documento|el\s+documento)\s+(?:(?:la\s+palabra|el\s+texto|la\s+frase|el\s+t[eé]rmino)\s+)?(.+)$"#,
            // English: "find/search/look for (the word|the text|the phrase|the term)? X (on|in) (this|the) (page|document|file)"
            #"(?i)^(?:find|search(?:\s+for)?|look\s+for)\s+(?:(?:the\s+word|the\s+text|the\s+phrase|the\s+term)\s+)?(.+?)\s+(?:on|in)\s+(?:this\s+page|the\s+page|this\s+document|the\s+document|this\s+file|the\s+file|page)$"#,
            // English: "find/search (on|in) (this|the) page (for)? (the word)? X" or "search (this|the) page for X"
            #"(?i)^(?:find|search)\s+(?:(?:on|in)\s+)?(?:this\s+page|the\s+page)\s+(?:for\s+)?(?:(?:the\s+word|the\s+text|the\s+phrase)\s+)?(.+)$"#
        ]
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: fullRange),
                  match.numberOfRanges >= 2 else { continue }
            let captureRange = match.range(at: 1)
            guard captureRange.location != NSNotFound else { continue }
            var query = ns.substring(with: captureRange).trimmingCharacters(in: outerTrimSet)
            query = stripMatchingOuterQuotes(query).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, query.count <= 120 else { continue }
            // Never capture generic pronouns as literal search queries.
            let foldedQuery = fold(query)
            if ["eso", "esto", "algo", "that", "this", "it", "something"].contains(foldedQuery) {
                return nil
            }
            return query
        }
        return nil
    }

    private static func parseScroll(_ folded: String) -> Self? {
        // Explicit exclusions so volume/brightness/upload phrases never scroll.
        let blockedScrollSubjects = [
            "volumen", "brillo", "sonido", "audio", "archivo", "video", "foto", "imagen", "precio", "temperatura",
            "volume", "brightness", "sound", "file", "photo", "image", "picture", "price", "temperature", "upload"
        ]
        if blockedScrollSubjects.contains(where: { folded.contains($0) }) {
            return nil
        }

        let small = folded.contains("un poco") || folded.contains("poquito") || folded.contains("suave")
            || folded.contains("a bit") || folded.contains("a little") || folded.contains("slightly")
        let large = folded.contains("mucho") || folded.contains("bastante") || folded.contains("mas")
            || folded.contains("una pagina") || folded.contains("pagina")
            || folded.contains("a lot") || folded.contains("more") || folded.contains("a page") || folded.contains("page")
        let amount = small ? 220 : (large ? 640 : 420)

        let downExact: Set<String> = [
            "baja", "bajar", "baja un poco", "baja un poquito", "baja mas", "baja mucho", "baja bastante",
            "baja la pagina", "baja una pagina", "baja la pantalla", "pagina abajo",
            "desplazate hacia abajo", "desplazate abajo", "desplazar hacia abajo", "desplazar abajo",
            "haz scroll hacia abajo", "haz scroll abajo", "scroll hacia abajo", "scroll abajo",
            "mueve hacia abajo", "desliza hacia abajo", "desliza abajo",
            "desplazate un poco hacia abajo", "desplazate mas hacia abajo", "baja suavemente",
            "scroll down", "scroll down a bit", "scroll down a little", "scroll down slightly",
            "scroll down more", "scroll down a lot", "scroll down a page", "page down", "move down"
        ]
        if downExact.contains(folded) {
            return .scroll(direction: .down, amount: amount)
        }

        let upExact: Set<String> = [
            "sube", "subir", "sube un poco", "sube un poquito", "sube mas", "sube mucho", "sube bastante",
            "sube la pagina", "sube una pagina", "sube la pantalla", "pagina arriba",
            "desplazate hacia arriba", "desplazate arriba", "desplazar hacia arriba", "desplazar arriba",
            "haz scroll hacia arriba", "haz scroll arriba", "scroll hacia arriba", "scroll arriba",
            "mueve hacia arriba", "desliza hacia arriba", "desliza arriba",
            "desplazate un poco hacia arriba", "desplazate mas hacia arriba", "sube suavemente",
            "scroll up", "scroll up a bit", "scroll up a little", "scroll up slightly",
            "scroll up more", "scroll up a lot", "scroll up a page", "page up", "move up"
        ]
        if upExact.contains(folded) {
            return .scroll(direction: .up, amount: amount)
        }

        let leftExact: Set<String> = [
            "desplazate a la izquierda", "desplazate hacia la izquierda", "desplazate izquierda",
            "haz scroll a la izquierda", "haz scroll hacia la izquierda", "scroll a la izquierda", "scroll izquierda",
            "scroll left", "scroll to the left", "scroll left a bit", "scroll left a little", "scroll left more"
        ]
        if leftExact.contains(folded) {
            return .scroll(direction: .left, amount: amount)
        }

        let rightExact: Set<String> = [
            "desplazate a la derecha", "desplazate hacia la derecha", "desplazate derecha",
            "haz scroll a la derecha", "haz scroll hacia la derecha", "scroll a la derecha", "scroll derecha",
            "scroll right", "scroll to the right", "scroll right a bit", "scroll right a little", "scroll right more"
        ]
        if rightExact.contains(folded) {
            return .scroll(direction: .right, amount: amount)
        }

        return nil
    }

    private static func parseTypeText(_ text: String, requireQuotes: Bool) -> String? {
        let pattern = #"(?i)^(?:escribe|escr[ií]beme|escribeme|escriba|escribir|dicta|dictar|teclea|teclear|pon\s+el\s+texto|type|write|dictate|enter\s+text)(?:\s*:\s*|\s+)"#
        guard let match = text.range(of: pattern, options: .regularExpression) else { return nil }
        var payload = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty else { return nil }

        // Reject target-directed typing like "type in the search box ..." or "escribe en el buscador ..." because we only dictate into focused fields.
        if payload.range(of: #"(?i)^(?:en\s+(?:el|la|un|una|mi)|(?:in|into)\s+(?:the|a|an|my))\s+"#, options: .regularExpression) != nil {
            return nil
        }

        let literal = stripMatchingOuterQuotes(payload)
        if literal == payload {
            guard !requireQuotes else { return nil }
            payload = payload.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        } else {
            // Multiple quoted phrases can include instructions outside the literal.
            if requireQuotes, let close = payload.last, literal.contains(close) { return nil }
            payload = literal
        }
        let trimmed = payload.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, payload.count <= 220 else { return nil }
        guard !payload.contains(where: { $0.isNewline }) else { return nil }

        // Reject if dictation ends with an explicit submit instruction.
        if trimmed.range(of: #"(?i)(?:\s+y\s+(?:env[ií]a(?:lo|la)?|manda(?:lo|la)?|pulsa\s+enter|dale\s+a\s+enter|presiona\s+enter|busca(?:lo)?)|\s+and\s+(?:send(?:\s+it)?|submit(?:\s+it)?|press\s+enter|hit\s+enter|press\s+return|hit\s+return|search(?:\s+it)?))$"#, options: .regularExpression) != nil {
            return nil
        }

        return payload
    }

    private static func parsePoint(_ text: String) -> Self? {
        let moveCursorPattern = #"(?i)^(?:(?:mueve|mover|pon|poner|lleva|llevar|coloca|colocar|posiciona|posicionar|sit[uú]a|situar)\s+(?:el\s+)?(?:cursor|rat[oó]n|puntero|mouse)\s+(?:a|al|hacia|sobre|en)|(?:move|put|place|position)\s+(?:the\s+)?(?:cursor|mouse|pointer)\s+(?:to|over|on|onto))\s+"#
        if let match = text.range(of: moveCursorPattern, options: .regularExpression) {
            let matchedPrefix = fold(String(text[match]))
            var rawTarget = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            if matchedPrefix.hasSuffix("al") && !rawTarget.isEmpty {
                rawTarget = "el " + rawTarget
            }
            guard let (target, hint) = extractControlTarget(rawTarget) else { return nil }
            return .point(target: target, hint: hint, moveCursor: true)
        }

        let locatePattern = #"(?i)^(?:(?:(?:se[ñn]ala|se[ñn][aá]lame|se[ñn]alar(?:me)?|muestra|mu[eé]strame|mostrar(?:me)?|ense[ñn]a|ens[eé][ñn]ame|ense[ñn]ar(?:me)?|indica|ind[ií]came|indicar(?:me)?|apunta|ap[uú]ntame|apuntar(?:me)?|dime|decir(?:me)?)\s+)?d[oó]nde\s+(?:est[aá]|queda|se\s+encuentra)|(?:(?:point\s+out|show(?:\s+me)?|tell\s+me|find)\s+)?where\s+(?:is|are))\s+"#
        if let match = text.range(of: locatePattern, options: .regularExpression) {
            let rawTarget = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let (target, hint) = extractControlTarget(rawTarget) else { return nil }
            return .point(target: target, hint: hint, moveCursor: false)
        }

        let directPointPattern = #"(?i)^(?:se[ñn]ala(?:me)?(?:\s+(?:a|al|hacia))?|se[ñn][aá]lame(?:\s+(?:a|al|hacia))?|se[ñn]alar(?:me)?(?:\s+(?:a|al|hacia))?|apunta(?:me)?\s+(?:a|al|hacia)|ap[uú]ntame(?:\s+(?:a|al|hacia))?|apuntar(?:me)?\s+(?:a|al|hacia)|apunta|indica|ind[ií]came|indicar(?:me)?|resalta|res[aá]ltame|resaltar(?:me)?|point\s+(?:to|at)|hover\s+(?:over|on)|highlight)\s+"#
        if let match = text.range(of: directPointPattern, options: .regularExpression) {
            let matchedPrefix = fold(String(text[match]))
            var rawTarget = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            if matchedPrefix.hasSuffix("al") && !rawTarget.isEmpty {
                rawTarget = "el " + rawTarget
            }
            guard let (target, hint) = extractControlTarget(rawTarget) else { return nil }
            return .point(target: target, hint: hint, moveCursor: false)
        }

        let showControlPattern = #"(?i)^(?:(?:muestra|mu[eé]strame|mostrar(?:me)?|ense[ñn]a|ens[eé][ñn]ame|ense[ñn]ar(?:me)?)\s+(?=(?:el\s+|la\s+)?(?:bot[oó]n|tecla|n[uú]mero|d[ií]gito|pesta[ñn]a|enlace|link|casilla|checkbox|campo|cuadro|caja|opci[oó]n|men[uú]|control|elemento|[ií]cono|icono)\b)|show(?:\s+me)?\s+(?=(?:the\s+)?(?:button|key|number|digit|tab|link|checkbox|field|box|option|menu|control|element|icon)\b))"#
        if let match = text.range(of: showControlPattern, options: .regularExpression) {
            let rawTarget = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let (target, hint) = extractControlTarget(rawTarget) else { return nil }
            return .point(target: target, hint: hint, moveCursor: false)
        }

        return nil
    }

    private static func parseClick(_ text: String) -> Self? {
        let pattern = #"(?i)^(?:haz\s+clic\s+en|haz\s+click\s+en|hacer\s+clic\s+en|hacer\s+click\s+en|clic\s+en|click\s+en|clica\s+en|clickea\s+en|clica|clickea|pulsa\s+en|pulsa|pulsar\s+en|pulsar|presiona\s+en|presiona|presionar|toca\s+en|toca|dale\s+a|dale\s+al|dale\s+en|selecciona\s+la\s+pesta[ñn]a|cambia\s+a\s+la\s+pesta[ñn]a|ve\s+a\s+la\s+pesta[ñn]a|marca\s+la\s+casilla|desmarca\s+la\s+casilla|click\s+on|click|press\s+on|press|tap\s+on|tap|hit|select\s+the\s+tab|switch\s+to\s+the\s+tab|go\s+to\s+the\s+tab|check\s+the\s+checkbox|uncheck\s+the\s+checkbox|check\s+the\s+box|uncheck\s+the\s+box)\s+"#
        guard let match = text.range(of: pattern, options: .regularExpression) else { return nil }
        let matchedPrefix = fold(String(text[match]))
        var rawTarget = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)

        var presetHint: ControlHint = .any
        if matchedPrefix.contains("pestana") || matchedPrefix.contains("tab") {
            presetHint = .tab
        } else if matchedPrefix.contains("casilla") || matchedPrefix.contains("checkbox") || matchedPrefix.contains("box") {
            presetHint = .checkbox
        } else if matchedPrefix.hasSuffix("al") {
            rawTarget = "el " + rawTarget
        }

        guard let (target, parsedHint) = extractControlTarget(rawTarget, defaultHint: presetHint) else { return nil }
        return .click(target: target, hint: parsedHint)
    }

    private static func extractControlTarget(_ raw: String, defaultHint: ControlHint = .any) -> (String, ControlHint)? {
        var text = raw.trimmingCharacters(in: outerTrimSet)
        guard !text.isEmpty else { return nil }

        let initialFolded = fold(text)
        if ambiguousTargets.contains(initialFolded) {
            return nil
        }

        var hint = defaultHint
        let hintPrefixes: [(String, ControlHint)] = [
            (#"(?i)^(?:el\s+)?bot[oó]n(?:\s+(?:de|del|n[uú]mero))?\s+"#, .button),
            (#"(?i)^(?:la\s+)?tecla(?:\s+(?:de|del|n[uú]mero))?\s+"#, .button),
            (#"(?i)^(?:el\s+)?(?:n[uú]mero|d[ií]gito)(?:\s+de)?\s+"#, .button),
            (#"(?i)^(?:la\s+)?pesta[ñn]a(?:\s+(?:de|del))?\s+"#, .tab),
            (#"(?i)^(?:el\s+)?(?:enlace|link)(?:\s+(?:de|del))?\s+"#, .link),
            (#"(?i)^(?:la\s+)?casilla(?:\s+(?:de|del))?\s+"#, .checkbox),
            (#"(?i)^(?:el\s+)?checkbox(?:\s+(?:de|del))?\s+"#, .checkbox),
            (#"(?i)^(?:el\s+)?(?:campo|cuadro|caja)(?:\s+(?:de|del))?\s+"#, .textField),
            (#"(?i)^(?:la\s+)?opci[oó]n(?:\s+(?:de|del))?\s+"#, .menuItem),
            (#"(?i)^(?:el\s+)?men[uú](?:\s+(?:de|del))?\s+"#, .menuItem),
            (#"(?i)^(?:el\s+)?(?:control|elemento|icono|[ií]cono)(?:\s+(?:de|del))?\s+"#, .any),
            (#"(?i)^(?:the\s+)?button(?:\s+(?:labeled|named))?\s+"#, .button),
            (#"(?i)^(?:the\s+)?key\s+"#, .button),
            (#"(?i)^(?:the\s+)?(?:number|digit)\s+"#, .button),
            (#"(?i)^(?:the\s+)?tab\s+"#, .tab),
            (#"(?i)^(?:the\s+)?link\s+"#, .link),
            (#"(?i)^(?:the\s+)?(?:checkbox|check\s+box)\s+"#, .checkbox),
            (#"(?i)^(?:the\s+)?(?:text\s+field|field|box|input)\s+"#, .textField),
            (#"(?i)^(?:the\s+)?(?:option|menu\s+item|menu)\s+"#, .menuItem),
            (#"(?i)^(?:the\s+)?(?:control|element|icon)\s+"#, .any)
        ]

        var matchedHintPrefix = false
        for (pattern, candidateHint) in hintPrefixes {
            if let range = text.range(of: pattern, options: .regularExpression) {
                let remainder = String(text[range.upperBound...]).trimmingCharacters(in: outerTrimSet)
                if !remainder.isEmpty {
                    text = remainder
                    if hint == .any {
                        hint = candidateHint
                    }
                    matchedHintPrefix = true
                    break
                }
            }
        }

        if !matchedHintPrefix {
            let englishHintSuffixes: [(String, ControlHint)] = [
                (#"(?i)\s+button$"#, .button),
                (#"(?i)\s+key$"#, .button),
                (#"(?i)\s+tab$"#, .tab),
                (#"(?i)\s+link$"#, .link),
                (#"(?i)\s+(?:checkbox|check\s+box)$"#, .checkbox),
                (#"(?i)\s+(?:text\s+field|field)$"#, .textField),
                (#"(?i)\s+(?:option|menu\s+item)$"#, .menuItem),
                (#"(?i)\s+icon$"#, .any)
            ]
            for (pattern, candidateHint) in englishHintSuffixes {
                if let range = text.range(of: pattern, options: .regularExpression) {
                    var remainder = String(text[..<range.lowerBound]).trimmingCharacters(in: outerTrimSet)
                    if let theRange = remainder.range(of: #"(?i)^the\s+"#, options: .regularExpression) {
                        let withoutThe = String(remainder[theRange.upperBound...]).trimmingCharacters(in: outerTrimSet)
                        if !withoutThe.isEmpty {
                            remainder = withoutThe
                        }
                    }
                    if !remainder.isEmpty {
                        text = remainder
                        if hint == .any {
                            hint = candidateHint
                        }
                        break
                    }
                }
            }
        }

        text = stripMatchingOuterQuotes(text).trimmingCharacters(in: outerTrimSet)
        if let articleRange = text.range(
            of: #"(?i)^(?:el|la|the)\s+(?=(?:\d{1,3}|cero|uno|dos|tres|cuatro|cinco|seis|siete|ocho|nueve|zero|one|two|three|four|five|six|seven|eight|nine)$)"#,
            options: .regularExpression
        ) {
            text = String(text[articleRange.upperBound...]).trimmingCharacters(in: outerTrimSet)
        }
        guard !text.isEmpty, text.count <= 90 else { return nil }
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        let foldedTarget = fold(text)
        if ambiguousTargets.contains(foldedTarget) {
            return nil
        }

        // Reject positional/ordinal descriptions like "the first link" or "el primer enlace"
        // which need visual reasoning rather than AX name lookup.
        if foldedTarget.range(of: #"^(?:el|la|un|una|ese|esa|este|esta|the|a|an|that|this)?\s*(?:primer|primero|primera|segundo|segunda|tercer|tercero|tercera|cuarto|cuarta|ultimo|ultima|first|second|third|fourth|last)\b"#, options: .regularExpression) != nil {
            return nil
        }

        // Reject app-qualified requests like "Save in Safari" or "Guardar en Safari" so the visual model handles app switching.
        if foldedTarget.range(of: #"\b(?:en|in)\s+(?:safari|chrome|firefox|brave|arc|aside|finder|slack|discord|mail|correo|notas|notes|spotify|terminal|ajustes|settings|otra\s+ventana|another\s+window|other\s+window|la\s+otra\s+pantalla|the\s+other\s+screen)$"#, options: .regularExpression) != nil {
            return nil
        }

        return (text, hint)
    }

    private static func stripMatchingOuterQuotes(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, let last = text.last else { return text }
        for (open, close) in quotePairs where first == open && last == close {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    private static func containsWholeTerm(in foldedText: String, terms: [String]) -> Bool {
        let padded = " " + foldedText + " "
        for term in terms {
            if padded.contains(" " + term + " ") {
                return true
            }
        }
        return false
    }
}
