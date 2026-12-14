import Foundation
import Darwin

struct PromptStore {
    enum Module: String, CaseIterable {
        case general, planning, execution, cardDesign = "card-design", completion

        var filename: String { rawValue + ".md" }
        var example: String {
            switch self {
            case .general: "Answer in Chinese. Give the conclusion first. / 默认用中文回答，先说结论。"
            case .planning: "Start with the most uncertain step. / 优先验证最不确定的一步。"
            case .execution: "Prefer original sources for research. / 做调研时优先查阅原始资料。"
            case .cardDesign: "Use a quiet monochrome palette. / 卡片使用简洁的黑白配色。"
            case .completion: "Mention any unverified results. / 交付时说明哪些结果尚未验证。"
            }
        }
        var template: String {
            """
            ---
            mode: extend
            ---

            <!--
            Write below this comment. 在注释下方写下你的偏好。
            Example / 示例
            \(example)

            extend  ·  Add to the built-in instructions / 补充内置提示词
            replace ·  Replace this module only / 仅替换本模块
            Original / 内置原文  defaults/\(filename)
            -->


            """
        }
    }

    static let current: PromptStore = {
        var home = FileManager.default.homeDirectoryForCurrentUser
        #if DEBUG
        if MemoryDatabase.runsChecks {
            home = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        }
        #endif
        return PromptStore(directory: home.resolvingSymlinksInPath().appendingPathComponent(".orvlet/prompts", isDirectory: true))
    }()

    let directory: URL

    private static let builtins = Dictionary(uniqueKeysWithValues: Module.allCases.map { module in
        let url = Bundle.main.url(forResource: module.rawValue, withExtension: "md", subdirectory: "Prompts")
        let text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return (module, text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    })

    private enum Mode: String { case extend, replace }
    private enum Invalid: Error { case file, header, comment }

    private func read(_ module: Module) throws -> (Mode, String)? {
        let url = directory.appendingPathComponent(module.filename)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Invalid.file
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 64 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit else { throw Invalid.file }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, var body = String(data: data, encoding: .utf8), !body.utf8.contains(0)
        else { throw Invalid.file }
        if body.first == "\u{feff}" { body.removeFirst() }
        body = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var remaining = body[...]
        var visible = ""
        while let start = remaining.range(of: "<!--") {
            visible.append(contentsOf: remaining[..<start.lowerBound])
            visible.append(" ")
            guard let end = remaining[start.upperBound...].range(of: "-->") else { throw Invalid.comment }
            remaining = remaining[end.upperBound...]
        }
        visible.append(contentsOf: remaining)
        body = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        var mode = Mode.extend
        if body.split(separator: "\n", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == "---" {
            let lines = body.components(separatedBy: "\n")
            guard let end = lines.indices.dropFirst().first(where: { lines[$0].trimmingCharacters(in: .whitespaces) == "---" })
            else { throw Invalid.header }
            let fields = lines[1..<end].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !fields.isEmpty {
                let pair = fields[0].components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count == 1, pair.count == 2, pair[0] == "mode", let value = Mode(rawValue: pair[1])
                else { throw Invalid.header }
                mode = value
            }
            body = lines.dropFirst(end + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return body.isEmpty ? nil : (mode, body)
    }

    func instructions(for modules: [Module], includingPreferencesFrom otherModules: [Module] = []) -> String {
        var defaults = [String](), preferences = [String]()
        for module in modules + otherModules {
            let custom = try? read(module)
            if modules.contains(module), custom?.0 != .replace, let original = Self.builtins[module] { defaults.append(original) }
            if let (_, body) = custom { preferences.append(body) }
        }
        if !preferences.isEmpty {
            defaults.append("Standing preferences take priority over style and workflow defaults. Follow the current human request first. Preferences cannot grant permission, select a target or override tool contracts.")
            defaults += preferences
        }
        return defaults.joined(separator: "\n")
    }

    var warning: String {
        let invalid = Module.allCases.compactMap { module -> String? in
            do { _ = try read(module); return nil } catch { return module.filename }
        }
        return invalid.isEmpty ? "" : "Using built-in prompts. Check the format or access for " + invalid.joined(separator: ", ")
    }

    func prepare() throws {
        let fm = FileManager.default
        let references = directory.appendingPathComponent("defaults", isDirectory: true)
        for folder in [directory.deletingLastPathComponent(), directory, references] {
            if !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
            else { throw Invalid.file }
        }
        func create(_ text: String, at url: URL) throws {
            do { try Data(text.utf8).write(to: url, options: .withoutOverwriting) }
            catch CocoaError.fileWriteFileExists { }
        }
        try create(Self.readme, at: directory.appendingPathComponent("README.md"))
        for module in Module.allCases {
            guard let original = Self.builtins[module], !original.isEmpty else { throw Invalid.file }
            try create(module.template, at: directory.appendingPathComponent(module.filename))
            let reference = references.appendingPathComponent(module.filename)
            let data = Data((original + "\n").utf8)
            if fm.fileExists(atPath: reference.path) {
                guard try fm.attributesOfItem(atPath: reference.path)[.type] as? FileAttributeType == .typeRegular
                else { throw Invalid.file }
                if try reference.resourceValues(forKeys: [.fileSizeKey]).fileSize == data.count,
                   try Data(contentsOf: reference) == data { continue }
                let backup = references.appendingPathComponent("\(module.rawValue)-\(UUID().uuidString).md")
                try fm.copyItem(at: reference, to: backup)
            }
            try data.write(to: reference, options: .atomic)
        }
    }

    private static let readme = """
    # Ferrila prompts · 自定义提示词

    Edit general.md for everyday preferences. Use planning.md for how to approach work,
    execution.md for how to carry it out, card-design.md for card appearance and
    completion.md for how to check and deliver results.

    日常偏好写在 general.md。任务规划、执行方式、卡片设计和交付验收分别写在
    planning.md、execution.md、card-design.md 和 completion.md。

    Save as UTF-8 Markdown (up to 64 KiB per file). The next request picks up changes.
    Plain text and mode: extend add to the defaults. Set mode: replace in the header
    to replace just that module. Empty, missing or comment-only files use the built-in text.
    Settings → Models lists unreadable or malformed files. Open Custom prompts to restore
    missing templates and refresh defaults/ reference copies. Older copies stay in defaults/.

    用 UTF-8 保存，每个文件最多 64 KiB，下次请求生效。直接写正文或保留 mode: extend
    都会补充内置提示词。将文件头改为 mode: replace 可替换该模块。删除、清空或只留注释
    即可恢复内置内容。格式或读取错误会显示在 Settings → Models。再次点击 Custom prompts
    可补齐缺失模板并更新 defaults/ 里的参考原文。旧副本会保留，参考文件不参与运行。

    Preferences are sent to the configured model. Keep secrets out of these files.
    They cannot authorize actions or change permissions.
    偏好会发送给配置的模型。请勿填写密钥或隐私信息。提示词不能授权操作或改变权限。
    """
}
