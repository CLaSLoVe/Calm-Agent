import Foundation
import Darwin

nonisolated final class FolderWorkspace: @unchecked Sendable {
    enum Problem: String, LocalizedError {
        case path = "Choose a regular file in the working folder. Hidden paths, links and parent directories are unavailable."
        case changed = "The file or folder changed. Read it again before making changes."
        case limit = "Too many files or too much data. Choose a smaller folder or fewer files."
        case text = "Programs can read UTF-8 text only. Other files can still be copied or moved."
        case conflict = "The destination exists or the changes conflict. Choose a different name or read the original before editing it."
        case denied = "Cannot access the selected folder. Check file permissions and free space."
        case invalid = "Missing file operation details. Check the action and filename."
        case partial = "Some changes may have taken effect before the interruption. Check the folder and backups before trying again."
        var errorDescription: String? { rawValue }
    }

    struct Change: Codable, Sendable {
        enum Op: String, Codable, Sendable { case write, copy, move, mkdir }
        let op: Op
        let path: String
        var from: String?
        var content: String?
    }

    struct Snapshot: Sendable {
        let entries: [String]
        let files: [String:String]
        var input: [String:Any] { ["entries":entries, "files":files] }
    }

    struct Plan: Sendable {
        fileprivate struct Step: Sendable {
            let change: Change
            let prior: Stamp?
            let backup: String?
        }
        fileprivate let steps: [Step]
        fileprivate let inputs: [String:String]
        var count: Int { steps.count }
        var createsOnlyEmptyFolders:Bool { !steps.isEmpty && steps.allSatisfy { $0.change.op == .mkdir && $0.prior == nil } }
        var backups: [String] {
            steps.compactMap { step in
                guard let name = step.backup else { return nil }
                let parent = (step.change.path as NSString).deletingLastPathComponent
                return parent.isEmpty ? name : parent + "/" + name
            }
        }
        var summary: String {
            steps.map { item in
                let change = item.change
                switch change.op {
                case .mkdir: return "Create folder  " + change.path
                case .move: return "Move  \(change.from!) → \(change.path)"
                case .copy: return "Copy  \(change.from!) → \(change.path)"
                case .write:
                    let header = item.backup.map { "Replace  \(change.path)  ·  Keep original as \($0)" } ?? "Create  \(change.path)"
                    return header + "  (\(change.content!.utf8.count) B)"
                }
            }.joined(separator:"\n")
        }
        var preview: String {
            summary + steps.compactMap { step in
                guard let text = step.change.content else { return nil }
                let old = inputs[step.change.path].map { "\nOriginal\n" + $0 } ?? ""
                return "\n\n—— " + step.change.path + " ——" + old + "\nNew content\n" + text
            }.joined()
        }
    }

    fileprivate struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let seconds: Int
        let nanos: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
        }
    }

    let url: URL
    private let root: Int32
    private static let directoryFlags = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC
    init(_ selected: URL) throws {
        guard selected.isFileURL, selected.path != "/" else { throw Problem.path }
        let fd = open(selected.path,Self.directoryFlags)
        guard fd >= 0 else { throw Problem.denied }
        root = fd
        url = selected
    }
    deinit { close(root) }

    private func checkRoot() throws {
        var original = stat(), current = stat()
        guard fstat(root,&original) == 0, lstat(url.path,&current) == 0,
              original.st_dev == current.st_dev, original.st_ino == current.st_ino else { throw Problem.changed }
    }

    private func at<T>(_ path: String, _ visit: (Int32,String) throws -> T) throws -> T {
        let parts = path.split(separator:"/",omittingEmptySubsequences:false)
        guard (1...24).contains(parts.count), path.utf8.count <= 1024,
              !path.contains(":"), !path.contains("\\"), !path.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .format
              }), parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255 }) else { throw Problem.path }
        var fd = root
        defer { if fd != root { close(fd) } }
        for part in parts.dropLast() {
            let next = openat(fd,String(part),Self.directoryFlags)
            guard next >= 0 else { throw Problem.path }
            if fd != root { close(fd) }
            fd = next
        }
        return try visit(fd,String(parts.last!))
    }

    private func info(_ fd: Int32, _ name: String) throws -> Stamp? {
        var value = stat()
        if fstatat(fd,name,&value,AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Problem.denied
        }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
              value.st_flags & UInt32(SF_DATALESS) == 0 else { throw Problem.path }
        return Stamp(value)
    }

    private func bytes(_ fd: Int32, _ name: String, limit: Int) throws -> Data {
        guard let stamp = try info(fd,name) else { throw Problem.changed }
        guard stamp.bytes <= limit else { throw Problem.limit }
        let file = openat(fd,name,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Problem.denied }
        let handle = FileHandle(fileDescriptor:file,closeOnDealloc:true)
        defer { try? handle.close() }
        var value = stat()
        guard fstat(file,&value) == 0, Stamp(value) == stamp else { throw Problem.changed }
        let data = try handle.read(upToCount:limit+1) ?? Data()
        guard data.count == stamp.bytes, try info(fd,name) == stamp else { throw Problem.changed }
        return data
    }

    func snapshot(read paths: [String]) throws -> Snapshot {
        try checkRoot()
        guard paths.count <= 32, Set(paths).count == paths.count else { throw Problem.limit }
        let fd = openat(root,".",Self.directoryFlags)
        guard fd >= 0 else { throw Problem.denied }
        guard let dir = fdopendir(fd) else { close(fd); throw Problem.denied }
        defer { closedir(dir) }
        var entries = [String]()
        var remaining = 128 * 1024
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw Problem.denied }
                break
            }
            let name = withUnsafeBytes(of:entry.pointee.d_name) { String(decoding:$0.prefix(Int(entry.pointee.d_namlen)),as:UTF8.self) }
            if name.hasPrefix(".") { continue }
            var item = stat()
            guard fstatat(root,name,&item,AT_SYMLINK_NOFOLLOW) == 0 else { throw Problem.changed }
            let kind = item.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG && item.st_nlink == 1 else { continue }
            remaining -= name.utf8.count
            guard entries.count < 1024, remaining >= 0 else { throw Problem.limit }
            entries.append(name + (kind == S_IFDIR ? "/" : ""))
        }
        var files = [String:String]()
        for path in paths {
            let data = try at(path) { try bytes($0,$1,limit:remaining) }
            guard let text = String(data:data,encoding:.utf8), !text.contains("\0") else { throw Problem.text }
            files[path] = text
            remaining -= data.count
        }
        return Snapshot(entries:entries.sorted(),files:files)
    }

    func prepare(_ changes: [Change], snapshot: Snapshot) throws -> Plan {
        try checkRoot()
        guard changes.count <= 32 else { throw Problem.limit }
        var destinations = Set<String>(), moved = Set<String>(), sources = Set<String>()
        var steps = [Plan.Step]()
        var budget = 32 * 1024 * 1024
        for change in changes {
            let key = change.path.lowercased()
            guard destinations.insert(key).inserted else { throw Problem.conflict }
            let exists = try at(change.path,info)
            var prior: Stamp?
            var backup: String?
            switch change.op {
            case .write:
                guard change.from == nil, let text = change.content, !text.contains("\0"), text.utf8.count <= 131072 else { throw Problem.invalid }
                if let exists {
                    guard let old = snapshot.files[change.path] else { throw Problem.conflict }
                    guard try at(change.path,{ try bytes($0,$1,limit:131072) }) == Data(old.utf8) else { throw Problem.changed }
                    prior = exists
                    backup = "Orvlet-" + UUID().uuidString + ".backup"
                } else if snapshot.files[change.path] != nil { throw Problem.changed }
            case .mkdir:
                guard change.from == nil, change.content == nil, exists == nil else { throw Problem.conflict }
            case .copy, .move:
                guard change.content == nil, let from = change.from, exists == nil,
                      let file = try at(from,info) else { throw Problem.conflict }
                prior = file
                sources.insert(from.lowercased())
                if change.op == .copy {
                    guard file.bytes <= budget else { throw Problem.limit }
                    budget -= Int(file.bytes)
                } else if !moved.insert(from.lowercased()).inserted { throw Problem.conflict }
            }
            steps.append(.init(change:change,prior:prior,backup:backup))
        }
        guard sources.isDisjoint(with:destinations),
              !changes.contains(where:{ $0.op == .copy && moved.contains($0.from!.lowercased()) }) else { throw Problem.conflict }
        return Plan(steps:steps,inputs:snapshot.files)
    }

    private func store(_ data: Data, in fd: Int32, name: String, prior: Stamp?, backup: String?) throws {
        let staging = backup ?? ".orvlet-" + UUID().uuidString
        let file = openat(fd,staging,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard file >= 0 else { throw Problem.denied }
        var staged = true
        defer { if staged { unlinkat(fd,staging,0) } }
        let handle = FileHandle(fileDescriptor:file,closeOnDealloc:true)
        try handle.write(contentsOf:data)
        try handle.synchronize()
        try handle.close()
        guard try info(fd,name) == prior else { throw Problem.changed }
        let flags = prior == nil ? RENAME_EXCL : RENAME_SWAP
        guard renameatx_np(fd,staging,fd,name,UInt32(flags)) == 0 else { throw Problem.conflict }
        staged = false
        if let prior {
            guard let moved = try info(fd,staging), moved.inode == prior.inode, moved.device == prior.device else { throw Problem.partial }
        }
        guard try bytes(fd,name,limit:data.count) == data else { throw Problem.partial }
    }

    func apply(_ plan: Plan) throws {
        try checkRoot()
        for (path,value) in plan.inputs {
            guard try at(path,{ try bytes($0,$1,limit:131072) }) == Data(value.utf8) else { throw Problem.changed }
        }
        for step in plan.steps {
            let target = try at(step.change.path,info)
            guard target == (step.backup == nil ? nil : step.prior) else { throw Problem.changed }
            if let from = step.change.from, try at(from,info) != step.prior { throw Problem.changed }
        }
        var done = 0
        do {
            for step in plan.steps {
                try Task.checkCancellation()
                try checkRoot()
                let change = step.change
                try at(change.path) { fd,name in
                    switch change.op {
                    case .mkdir:
                        guard mkdirat(fd,name,0o700) == 0 else { throw Problem.conflict }
                        var item = stat()
                        guard fstatat(fd,name,&item,AT_SYMLINK_NOFOLLOW) == 0,
                              item.st_mode & S_IFMT == S_IFDIR else { throw Problem.partial }
                    case .write:
                        try store(Data(change.content!.utf8),in:fd,name:name,prior:step.prior,backup:step.backup)
                    case .move, .copy:
                        try at(change.from!) { source,original in
                            guard let prior = step.prior, try info(source,original) == prior else { throw Problem.changed }
                            if change.op == .move {
                                guard renameatx_np(source,original,fd,name,UInt32(RENAME_EXCL)) == 0 else { throw Problem.conflict }
                                guard try info(source,original) == nil, let current = try info(fd,name), current.inode == prior.inode, current.device == prior.device else { throw Problem.partial }
                            } else {
                                let data = try bytes(source,original,limit:32*1024*1024)
                                try store(data,in:fd,name:name,prior:nil,backup:nil)
                            }
                        }
                    }
                }
                done += 1
            }
        } catch { throw done == 0 ? error : Problem.partial }
    }
}

extension FolderWorkspace {
    func commit(_ plan: Plan) async throws {
        try Task.checkCancellation()
        let task = Task.detached { try self.apply(plan) }
        try await withTaskCancellationHandler(operation:{ try await task.value },onCancel:{ task.cancel() })
    }
}
