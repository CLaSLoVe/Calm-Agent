import Foundation

// The host and both signed XPC peers must agree on the same, fixed host ID.
nonisolated enum FerrilaEdition {
    private static let experimentID = "app.orvlet.desktop.experiment"
    private static let isExperiment = [experimentID, experimentID + ".SelectionReader", experimentID + ".ProgramRunner"]
        .contains(Bundle.main.bundleIdentifier ?? "")
    static let identifier = isExperiment ? experimentID : "app.orvlet.desktop"
    static let name = isExperiment ? "Ferrila 实验版" : "Ferrila"
}
