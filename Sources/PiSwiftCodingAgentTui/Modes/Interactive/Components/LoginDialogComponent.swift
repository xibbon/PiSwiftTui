import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftCodingAgent

public enum LoginDialogError: Error, LocalizedError {
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Login cancelled"
        }
    }
}

public final class LoginDialogComponent: Container, SystemCursorAware, Focusable {
    private let contentContainer: Container
    private let input: Input
    private let tui: TUI
    private let onComplete: (Bool, String?) -> Void
    private var inputResolver: ((String) -> Void)?
    private var inputRejecter: ((Error) -> Void)?
    private var activeInputContainer: Container?
    private var activePromptContainer: Container?
    private var inputIsSecret = false
    private var pendingInputId: UUID?
    private var removeInputCancellationHandler: (@Sendable () -> Void)?
    private var authURL: AuthUrlComponent?
    private var deviceCodeAction: (info: OAuthDeviceCodeInfo, hint: Container)?
    var authBrowserOpener: (String) -> Bool = openBrowser
    var authURLCopy: @MainActor (String) -> PiSwiftCodingAgent.ClipboardCopyResult = copyToClipboard
    var deviceCodeConfirmKeyMatches: (String) -> Bool = {
        getKeybindings().matches($0, TUIKeybinding.selectConfirm)
    }
    public let signal: CancellationToken
    public var focused: Bool {
        get { input.focused }
        set { input.focused = newValue }
    }
    public var usesSystemCursor: Bool {
        get { input.usesSystemCursor }
        set { input.usesSystemCursor = newValue }
    }

    public init(
        tui: TUI,
        providerId: String,
        providerName: String? = nil,
        title: String? = nil,
        onComplete: @escaping (Bool, String?) -> Void
    ) {
        self.tui = tui
        self.onComplete = onComplete
        self.contentContainer = Container()
        self.input = Input()
        self.signal = CancellationToken()

        super.init()

        let name = providerName.flatMap { $0.isEmpty ? nil : $0 } ?? providerId

        addChild(DynamicBorder())
        addChild(Text(theme.fg(.accent, theme.bold(title ?? "Login to \(name)")), paddingX: 1, paddingY: 0))
        addChild(contentContainer)
        addChild(DynamicBorder())
        input.onSubmit = { [weak self] _ in self?.submitInput() }
        input.onEscape = { [weak self] in self?.cancel() }
    }

    private func rejectPendingInput() {
        let rejecter = inputRejecter
        activePromptContainer?.clear()
        activePromptContainer = nil
        activeInputContainer = nil
        inputResolver = nil
        inputRejecter = nil
        pendingInputId = nil
        removeInputCancellationHandler?()
        removeInputCancellationHandler = nil
        rejecter?(LoginDialogError.cancelled)
        tui.requestRender()
    }

    private func submitInput() {
        guard !signal.isCancelled else { rejectPendingInput(); return }
        guard let resolver = inputResolver else { return }
        let value = input.getValue()
        // Q3: upstream echoes secrets. Keep a bounded mask in submitted history.
        let submitted = inputIsSecret ? String(repeating: "•", count: min(value.count, 8)) : value
        activeInputContainer?.clear()
        activeInputContainer?.addChild(Text("> \(submitted)", paddingX: 0, paddingY: 0))
        activePromptContainer = nil
        activeInputContainer = nil
        inputResolver = nil
        inputRejecter = nil
        pendingInputId = nil
        removeInputCancellationHandler?()
        removeInputCancellationHandler = nil
        resolver(value)
        tui.requestRender()
    }

    private func awaitInput(secret: Bool = false) async throws -> String {
        guard !signal.isCancelled, !Task.isCancelled else {
            rejectPendingInput()
            throw LoginDialogError.cancelled
        }
        inputIsSecret = secret
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingInputId = id
                inputResolver = { value in continuation.resume(returning: value) }
                inputRejecter = { error in continuation.resume(throwing: error) }
                removeInputCancellationHandler = signal.onCancel { [weak self] in
                    Task { @MainActor in self?.rejectPendingInput() }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard self?.pendingInputId == id else { return }
                self?.rejectPendingInput()
            }
        }
    }

    private func beginPrompt() -> Container {
        let prompt = Container()
        activePromptContainer = prompt
        contentContainer.addChild(prompt)
        return prompt
    }

    private func addInput(to prompt: Container) {
        let container = Container()
        container.addChild(input)
        activeInputContainer = container
        prompt.addChild(container)
    }

    private func cancel() {
        signal.cancel()
        rejectPendingInput()
        onComplete(false, "Login cancelled")
    }

    public func showAuth(_ url: String, _ instructions: String?) {
        deviceCodeAction = nil
        contentContainer.clear()
        contentContainer.addChild(Spacer(1))
        let link = AuthUrlComponent(url: url, requestRender: { [tui] in tui.requestRender() },
                                    clipboardCopy: authURLCopy)
        authURL = link
        contentContainer.addChild(link)

        if let instructions {
            contentContainer.addChild(Spacer(1))
            contentContainer.addChild(Text(theme.fg(.warning, instructions), paddingX: 1, paddingY: 0))
        }

        if !authBrowserOpener(url) {
            contentContainer.addChild(Spacer(1))
            contentContainer.addChild(Text(theme.fg(.warning, "Failed to open browser. Copy the URL above into your browser."), paddingX: 1, paddingY: 0))
        }
        tui.requestRender()
    }

    public func showDeviceCode(_ info: OAuthDeviceCodeInfo) {
        authURL = nil
        deviceCodeAction = nil
        contentContainer.clear()
        contentContainer.addChild(Spacer(1))
        let shownURL = replaceControlCharacters(info.verificationUri)
        let safeURL = trustedOAuthHttpURL(info.verificationUri)
        contentContainer.addChild(Text(theme.fg(.accent,
            safeURL.map { hyperlink(shownURL, url: $0) } ?? shownURL), paddingX: 1, paddingY: 0))
#if os(macOS)
        let clickHint = "Cmd+click to open"
#else
        let clickHint = "Ctrl+click to open"
#endif
        contentContainer.addChild(Text(theme.fg(.dim,
            safeURL.map { hyperlink(clickHint, url: $0) } ?? clickHint), paddingX: 1, paddingY: 0))
        contentContainer.addChild(Spacer(1))
        contentContainer.addChild(Text(theme.fg(.warning,
            "Enter code: \(replaceControlCharacters(info.userCode))"), paddingX: 1, paddingY: 0))

        if !signal.isCancelled, info.openBrowserOnConfirm || info.copyCodeOnConfirm {
            let actionLabel: String
            if info.openBrowserOnConfirm {
                actionLabel = info.copyCodeOnConfirm ? "to open browser and copy code" : "to open browser"
            } else {
                actionLabel = "to copy code"
            }
            let hint = Container()
            let confirmKeys = formatKeys(getKeybindings().getKeys(TUIKeybinding.selectConfirm))
            hint.addChild(Text(theme.fg(.dim, "(\(confirmKeys) \(actionLabel))"), paddingX: 1, paddingY: 0))
            contentContainer.addChild(hint)
            deviceCodeAction = (info, hint)
        }
        tui.requestRender()
    }

    private func setDeviceCodeStatus(_ hint: Container, _ message: String) {
        guard !signal.isCancelled, focused else { return }
        hint.clear()
        hint.addChild(Text(theme.fg(.dim, message), paddingX: 1, paddingY: 0))
        tui.requestRender()
    }

    private func activateDeviceCode(_ action: (info: OAuthDeviceCodeInfo, hint: Container)) {
        let info = action.info
        setDeviceCodeStatus(action.hint, info.copyCodeOnConfirm ? "Copying code..." : "Browser open requested")
        if info.copyCodeOnConfirm {
            switch authURLCopy(info.userCode) {
            case .success, .osc52SentUnverified:
                setDeviceCodeStatus(action.hint, "Code copied to clipboard")
            case .failure:
                setDeviceCodeStatus(action.hint, "Copy code manually")
            }
        }
        if info.openBrowserOnConfirm, let url = trustedOAuthHttpURL(info.verificationUri) {
            _ = authBrowserOpener(url)
        }
    }

    public func showManualInput(_ prompt: String) async throws -> String {
        try await showManualInput(prompt, placeholder: nil)
    }

    func showManualInput(_ prompt: String, placeholder: String?) async throws -> String {
        deviceCodeAction = nil
        guard !signal.isCancelled, !Task.isCancelled else { throw LoginDialogError.cancelled }
        let block = beginPrompt()
        block.addChild(Spacer(1))
        block.addChild(Text(theme.fg(.dim, prompt), paddingX: 1, paddingY: 0))
        if let placeholder {
            block.addChild(Text(theme.fg(.dim, "e.g., \(placeholder)"), paddingX: 1, paddingY: 0))
        }
        addInput(to: block)
        block.addChild(Text(theme.fg(.dim, "(Escape to cancel)"), paddingX: 1, paddingY: 0))

        input.setValue("")
        tui.requestRender()

        return try await awaitInput()
    }

    public func showPrompt(_ message: String, _ placeholder: String? = nil, secret: Bool = false) async throws -> String {
        deviceCodeAction = nil
        guard !signal.isCancelled, !Task.isCancelled else { throw LoginDialogError.cancelled }
        let block = beginPrompt()
        block.addChild(Spacer(1))
        block.addChild(Text(theme.fg(.text, message), paddingX: 1, paddingY: 0))
        if let placeholder {
            block.addChild(Text(theme.fg(.dim, "e.g., \(placeholder)"), paddingX: 1, paddingY: 0))
        }
        addInput(to: block)
        block.addChild(Text(theme.fg(.dim, "(Escape to cancel, Enter to submit)"), paddingX: 1, paddingY: 0))
        // MiniTui Input has no secret display option. Q3 permits masking after Enter.
        input.setValue("")
        tui.requestRender()
        return try await awaitInput(secret: secret)
    }

    public func showDetails(_ lines: [String]) {
        authURL = nil
        deviceCodeAction = nil
        contentContainer.clear()
        contentContainer.addChild(Spacer(1))
        for line in lines {
            contentContainer.addChild(Text(line, paddingX: 1, paddingY: 0))
        }
        tui.requestRender()
    }

    public func showInfo(_ message: String, links: [AuthInfoLink] = [], showCloseHint: Bool = false) {
        contentContainer.addChild(Spacer(1))
        contentContainer.addChild(Text(theme.fg(.text, message), paddingX: 1, paddingY: 0))
        for link in links {
            let text = link.label.flatMap { $0.isEmpty ? nil : "\($0): \(link.url)" } ?? link.url
            let hyperlink = "\u{001B}]8;;\(link.url)\u{0007}\(text)\u{001B}]8;;\u{0007}"
            contentContainer.addChild(Text(theme.fg(.accent, hyperlink), paddingX: 1, paddingY: 0))
        }
        if showCloseHint {
            contentContainer.addChild(Spacer(1))
            contentContainer.addChild(Text("(Escape to close)", paddingX: 1, paddingY: 0))
        }
        tui.requestRender()
    }

    public func showWaiting(_ message: String) {
        contentContainer.addChild(Spacer(1))
        contentContainer.addChild(Text(theme.fg(.dim, message), paddingX: 1, paddingY: 0))
        contentContainer.addChild(Text(theme.fg(.dim, "(Escape to cancel)"), paddingX: 1, paddingY: 0))
        tui.requestRender()
    }

    public func showProgress(_ message: String) {
        contentContainer.addChild(Text(theme.fg(.dim, message), paddingX: 1, paddingY: 0))
        tui.requestRender()
    }

    public override func handleInput(_ keyData: String) {
        if isEscape(keyData) || isCtrlC(keyData) {
            cancel()
            return
        }
        if let authURL, appKeyMatches(keyData, .copyMessage) {
            authURL.copy()
            return
        }
        if let action = deviceCodeAction, inputResolver == nil, !signal.isCancelled,
           focused, deviceCodeConfirmKeyMatches(keyData) {
            deviceCodeAction = nil
            activateDeviceCode(action)
            return
        }
        input.handleInput(keyData)
    }
}

private func openBrowser(_ url: String) -> Bool {
    let process = Process()
#if os(macOS)
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [url]
#elseif os(Windows)
    process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
    process.arguments = ["/c", "start", "", url]
#else
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
    process.arguments = [url]
#endif

    do {
        try process.run()
        return true
    } catch {
        return false
    }
}
