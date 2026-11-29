import Foundation
import MiniTui
import PiSwiftCodingAgent

public struct FirstTimeSetupResult: Sendable, Equatable {
    public var shareAnalytics: Bool

    public init(shareAnalytics: Bool) {
        self.shareAnalytics = shareAnalytics
    }
}

public final class FirstTimeSetupComponent: Container {
    private struct SetupOption {
        var label: String
        var shareAnalytics: Bool
    }

    private let analyticsOptions = [
        SetupOption(label: "Share anonymous usage data", shareAnalytics: true),
        SetupOption(label: "Don't share", shareAnalytics: false),
    ]

    private var selectedAnalyticsIndex = 0
    private let listContainer: Container
    private let onSubmitCallback: (FirstTimeSetupResult) -> Void
    private let onCancelCallback: () -> Void

    public init(
        onSubmit: @escaping (FirstTimeSetupResult) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.listContainer = Container()
        self.onSubmitCallback = onSubmit
        self.onCancelCallback = onCancel
        super.init()

        update()
    }

    public override func invalidate() {
        update()
        super.invalidate()
    }

    private func update() {
        clear()
        addChild(DynamicBorder())
        addChild(Spacer(1))
        let logo = supportsPiLogo() ? [piLogoLines().top, piLogoLines().bottom].joined(separator: "\n") : piWordmark()
        addChild(Text(logo, paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        addChild(Text(theme.fg(.accent, theme.bold("Welcome to \(APP_NAME), the minimal coding agent.")), paddingX: 1, paddingY: 0))
        addChild(Spacer(1))

        addChild(Text(theme.fg(.text, "Opt-in to anonymous usage data sharing?"), paddingX: 1, paddingY: 0))
        addChild(Text(
            theme.fg(.muted, "Opting in stores a tracking identifier in settings.json and enables anonymous\nusage analytics. This helps us to better debug, reproduce, and resolve issues\nand bugs within Pi. You can observe what is shared using /privacy and make\nchanges anytime in settings.json."),
            paddingX: 1, paddingY: 0
        ))

        addChild(Spacer(1))
        addChild(listContainer)
        addChild(Spacer(1))
        addChild(Text(rawKeyHint("↑↓", "navigate") + "  " + keyHint(EditorAction.selectConfirm, "finish") + "  " + keyHint(EditorAction.selectCancel, "skip setup"), paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        addChild(DynamicBorder())

        updateList()
    }

    private func updateList() {
        listContainer.clear()
        let options = analyticsOptions
        let selectedIndex = selectedAnalyticsIndex

        for (index, option) in options.enumerated() {
            let isSelected = index == selectedIndex
            let prefix = isSelected ? theme.fg(.accent, "→ ") : "  "
            let line = isSelected
                ? prefix + theme.fg(.accent, option.label)
                : prefix + theme.fg(.text, option.label)
            listContainer.addChild(Text(line, paddingX: 1, paddingY: 0))
        }
    }

    private func moveSelection(_ delta: Int) {
        selectedAnalyticsIndex = max(0, min(analyticsOptions.count - 1, selectedAnalyticsIndex + delta))
        update()
    }

    public override func handleInput(_ keyData: String) {
        let kb = getKeybindings()
        if kb.matches(keyData, TUIKeybinding.selectUp) || keyData == "k" {
            moveSelection(-1)
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectDown) || keyData == "j" {
            moveSelection(1)
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectConfirm) || keyData == "\n" {
            onSubmitCallback(FirstTimeSetupResult(shareAnalytics: analyticsOptions[selectedAnalyticsIndex].shareAnalytics))
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectCancel) {
            onCancelCallback()
        }
    }
}
