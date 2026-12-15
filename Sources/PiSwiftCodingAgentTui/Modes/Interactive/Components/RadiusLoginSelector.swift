import Foundation
import MiniTui
import PiSwiftCodingAgent

private let radiusBrandColors: [MiniTui.Color] = [
    try! MiniTui.parseColor("#4d9abf"),
    try! MiniTui.parseColor("#83ccd2"),
    try! MiniTui.parseColor("#f1be57"),
    try! MiniTui.parseColor("#f09082"),
]
private let radiusCharsPerColor: Double = 4
private let radiusCharsPerSecond: Double = 10

/// Colors `text` with the Radius logo colors flowing left to right.
@MainActor
public func radiusShimmer(_ text: String, elapsedMilliseconds: Double) -> String {
    let mode: MiniTui.TerminalColorMode = theme.getColorMode() == "truecolor" ? .truecolor : .color256
    let cycle = Double(radiusBrandColors.count) * radiusCharsPerColor
    let offset = (elapsedMilliseconds / 1000.0) * radiusCharsPerSecond
    var result = ""
    var index = 0.0
    for character in text {
        let raw = (index - offset).truncatingRemainder(dividingBy: cycle)
        let position = (raw + cycle).truncatingRemainder(dividingBy: cycle)
        let band = Int(floor(position / radiusCharsPerColor)) % radiusBrandColors.count
        let t = position / radiusCharsPerColor - Double(band)
        // Smoothstep keeps each band recognizable while still blending into the next one.
        let amount = min(1.0, max(0.0, t * t * (3.0 - 2.0 * t)))
        let from = radiusBrandColors[band]
        let to = radiusBrandColors[(band + 1) % radiusBrandColors.count]
        let color = try! MiniTui.mixColors(from, to, amount: amount, space: .srgb)
        result += MiniTui.foregroundAnsi(color, mode) + String(character)
        index += 1.0
    }
    return result + "\u{1b}[39m"
}

@MainActor
func providerBrandStyle(for providerId: String) -> (@MainActor (String, Double) -> String)? {
    if providerId == RADIUS_PROVIDER_ID { return radiusShimmer }
    if providerId == "openrouter" { return openRouterProviderBrand }
    return nil
}

/// The "Sign in with Radius" option: `label` is the full option, starting with the animated `text`.
public struct RadiusLoginMenuOption: Sendable, Equatable {
    public let label: String
    public let text: String

    public init(label: String, text: String) {
        self.label = label
        self.text = text
    }
}

/// Top-level `/login` selector whose Radius option shimmers in the Radius logo colors while selected.
@MainActor
public final class RadiusLoginMenuComponent: Container, @MainActor HookDisposableComponent, SelectorClosable {
    public override var capturesViewportInput: Bool { true }

    private let inner: HookSelectorComponent
    private let radiusOption: RadiusLoginMenuOption
    private let animationStart = Date()
    private var animationTask: Task<Void, Never>?
    private var animating = false
    private var closed = false

    public init(
        tui: TUI,
        title: String,
        options: [String],
        radiusOption: RadiusLoginMenuOption,
        onSelect: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.radiusOption = radiusOption
        var stopRef: (() -> Void)?
        self.inner = HookSelectorComponent(
            title: title,
            options: options,
            onSelect: { option in
                stopRef?()
                onSelect(option)
            },
            onCancel: {
                stopRef?()
                onCancel()
            }
        )
        super.init()
        stopRef = { [weak self] in self?.stopAnimation() }
        animationTask = Task { @MainActor [weak self, weak tui] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !self.closed else { return }
                if self.animating {
                    tui?.requestRender()
                }
            }
        }
    }

    public override func render(width: Int) -> [String] {
        var lines = inner.render(width: width)
        let selectedLine = Text(theme.fg(.accent, "→ ") + theme.fg(.accent, radiusOption.label), paddingX: 1, paddingY: 0)
            .render(width: width).first
        if let selectedLine, let index = lines.firstIndex(of: selectedLine) {
            animating = true
            let elapsed = Date().timeIntervalSince(animationStart) * 1000.0
            let shimmer = radiusShimmer(radiusOption.text, elapsedMilliseconds: elapsed)
            let suffix = String(radiusOption.label.dropFirst(radiusOption.text.count))
            let animatedLine = theme.fg(.accent, "→ ") + shimmer + suffix
            lines[index] = Text(animatedLine, paddingX: 1, paddingY: 0).render(width: width).first ?? ""
        } else {
            animating = false
        }
        return lines
    }

    public override func handleInput(_ keyData: String) {
        inner.handleInput(keyData)
    }

    private func stopAnimation() {
        closed = true
        animating = false
        animationTask?.cancel()
        animationTask = nil
    }

    public func closeSelector() {
        stopAnimation()
    }

    public func dispose() {
        stopAnimation()
        inner.dispose()
    }
}
