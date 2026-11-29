import Foundation
import MiniTui
import PiSwiftCodingAgent

public final class HookInputComponent: Container, SystemCursorAware, @MainActor HookDisposableComponent {
    private let input: Input
    private let onSubmitCallback: (String) -> Void
    private let onCancelCallback: () -> Void
    private var countdown: CountdownTimer?
    public var usesSystemCursor: Bool {
        get { input.usesSystemCursor }
        set { input.usesSystemCursor = newValue }
    }

    public init(
        title: String,
        placeholder: String? = nil,
        description: String? = nil,
        initialValue: String? = nil,
        timeoutMs: Int? = nil,
        tui: TUI? = nil,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onSubmitCallback = onSubmit
        self.onCancelCallback = onCancel
        self.input = Input()
        super.init()

        addChild(DynamicBorder())
        addChild(Spacer(1))
        let titleText = Text(theme.fg(.accent, title), paddingX: 1, paddingY: 0)
        addChild(titleText)
        addChild(Spacer(1))
        if let timeoutMs, timeoutMs > 0, let tui {
            countdown = CountdownTimer(timeoutMs: timeoutMs, tui: tui,
                onTick: { seconds in titleText.setText(theme.fg(.accent, "\(title) (\(seconds)s)")) },
                onExpire: { [weak self] in self?.onCancelCallback() })
        }
        if let description, !description.isEmpty {
            addChild(Text(theme.fg(.dim, description), paddingX: 1, paddingY: 0))
            addChild(Spacer(1))
        }

        if let value = initialValue ?? placeholder {
            input.setValue(value)
        }
        addChild(input)

        addChild(Spacer(1))
        addChild(Text(theme.fg(.dim, "enter submit  esc cancel"), paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        addChild(DynamicBorder())
    }

    public func dispose() { countdown?.dispose(); countdown = nil }

    public override func handleInput(_ keyData: String) {
        if isEnter(keyData) || keyData == "\n" {
            onSubmitCallback(input.getValue())
            return
        }
        if isEscape(keyData) || isCtrlC(keyData) {
            onCancelCallback()
            return
        }
        input.handleInput(keyData)
    }
}
