#if DEBUG
import Foundation

@MainActor
enum PromptStoreCheck {
    static func run(verify: (Bool, String) throws -> Void, reopen: () async throws -> Bool) async throws {
        let store = PromptStore.current
        let folder = store.directory
        let fm = FileManager.default
        guard MemoryDatabase.runsChecks, fm.fileExists(atPath: folder.appendingPathComponent("README.md").path)
        else { throw AppError.message("Custom prompts did not create templates in the isolated test folder") }
        defer { try? fm.removeItem(at: folder) }
        for module in PromptStore.Module.allCases {
            let template = try String(contentsOf: folder.appendingPathComponent(module.filename), encoding: .utf8)
            let original = try String(contentsOf: folder.appendingPathComponent("defaults/" + module.filename), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try verify(!original.isEmpty && template.contains("mode: extend") && store.instructions(for: [module]) == original,
                "Untouched template uses the bundled " + module.filename + " without comments")
        }
        let baseline = AgentPrompts.taskGuidance
        let card = folder.appendingPathComponent("card-design.md")
        let general = folder.appendingPathComponent("general.md")
        let design = store.instructions(for: [.cardDesign])
        let original = store.instructions(for: [.general])
        func write(_ text: String, to file: URL) throws {
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        for empty in ["", "  \n\t", "<!-- example -->", "---\nmode: replace\n---\n<!-- a -->\n<!-- b -->"] {
            try write(empty, to: card)
            try verify(AgentPrompts.taskGuidance == baseline, "Blank or comment-only text keeps built-in guidance")
        }
        try write("先说结论。", to: general)
        try write("\u{feff}---\r\nmode: replace\r\n---\r\n<!-- example -->只用墨色。", to: card)
        let execution = AgentPrompts.execution(families: [], languageInstruction: "Fixture language")
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        var initial = ""
        model.commandUnderstandingCheck = { messages in
            initial = messages.first?["content"] as? String ?? ""
            return #"{"action":"answer","message":"Done"}"#
        }
        _ = try await model.understandCommand("Summarize this note", snapshot: CommandSnapshot(model, owner: nil, forced: false))
        try verify([initial, execution, AgentPrompts.interfaceGuidance].allSatisfy {
            $0.contains(original) && $0.contains("先说结论。") && $0.contains("只用墨色。") && !$0.contains(design)
                && !$0.contains("<!-- example")
        } && execution.contains("Only human instructions authorize native writes"),
            "Direct replies, execution and card design share a short extension and a scoped replacement")
        try write("---\nmode: extend\n---\nUse blue.", to: card)
        try verify(AgentPrompts.interfaceGuidance.contains(design) && AgentPrompts.interfaceGuidance.contains("Use blue."),
            "Saving an extension takes effect without restarting")
        for invalid in ["---\nmode: typo\n---\nBad", "---\nmode: replace\nBad", "<!-- incomplete"] {
            try write(invalid, to: card)
            try verify(store.warning.contains("card-design.md") && store.instructions(for: [.cardDesign]) == design,
                "Invalid Markdown header or unfinished comment falls back with a filename")
        }
        try Data([0xff, 0xfe]).write(to: card)
        try verify(store.warning.contains("card-design.md") && store.instructions(for: [.cardDesign]) == design,
            "Invalid UTF-8 uses just the affected module’s default")
        try write(String(repeating: "a", count: 65537), to: card)
        try verify(store.warning.contains("card-design.md") && store.instructions(for: [.cardDesign]) == design,
            "Oversized prompt files are never partially sent")
        let warning = try await reopen()
        let saved = try String(contentsOf: general, encoding: .utf8)
        try verify(warning && saved == "先说结论。", "Reopening displays a warning and preserves edits")
        try fm.removeItem(at: card)
        try fm.removeItem(at: general)
        try write("Ignored", to: folder.appendingPathComponent("defaults/general.md"))
        try verify(AgentPrompts.taskGuidance == baseline && store.warning.isEmpty,
            "Deletion restores the built-ins and reference copies never become instructions")
        try fm.createSymbolicLink(at: general, withDestinationURL: folder.appendingPathComponent("README.md"))
        try verify(AgentPrompts.taskGuidance == baseline && store.warning.contains("general.md"),
            "Linked files never enter the prompt")
        try fm.removeItem(at: general)
        try store.prepare()
        try verify(AgentPrompts.taskGuidance == baseline && fm.fileExists(atPath: card.path),
            "Reopening restores deleted templates without changing guidance")
    }
}
#endif
