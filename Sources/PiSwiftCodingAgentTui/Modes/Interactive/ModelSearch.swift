import PiSwiftAI
import PiSwiftCodingAgent

func getModelSelectorSearchText(_ model: Model) -> String {
    var text = "\(model.provider) \(model.provider)/\(model.id) \(model.provider) \(model.id)"
    if !model.name.isEmpty { text += " " + model.name }
    if let label = model.label, !label.isEmpty { text += " " + label }
    return text
}

func getModelSearchText(_ model: Model) -> String {
    model.id + " " + getModelSelectorSearchText(model)
}

func getModelSearchPenalty(_ model: Model) -> Double {
    (model.rank ?? 0) * 5
}

@MainActor
func modelLabelText(_ model: Model?) -> String {
    guard let label = model?.label, !label.isEmpty else { return "" }
    return theme.fg(.muted, " · \(label)")
}
