import Darwin
import Foundation

@objc(FerrilaProgramService)
nonisolated protocol ProgramServiceProtocol {
    func execute(_ job:Data, stdin:FileHandle, output:FileHandle, files:FileHandle, reply:@escaping (Int32)->Void)
}

// The broker accepts a workspace identity, never a sandbox profile or a launcher.
nonisolated struct ProgramProcess: Codable, Sendable {
    static let service = FerrilaEdition.identifier + ".ProgramRunner"
    let root:URL
    let paths:[String]
    let command:String?
    let requestedPath:String?
    let writable:Bool
    // The signed client chooses a bounded budget. Neither stdin nor the child
    // interpreter can raise it. Preserve the historical short default.
    static let defaultSeconds = 12
    static let maximumSeconds = 600
    var seconds:Int = defaultSeconds
    var cpuSeconds:Int { seconds > Self.defaultSeconds ? seconds : min(seconds,8) }

    static var python:URL? {
        let app = Bundle.main.bundleURL
        let container = app.pathExtension == "xpc" ? app.deletingLastPathComponent().deletingLastPathComponent() : app.appendingPathComponent("Contents")
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let file = container.appendingPathComponent("Resources/Python/" + arch + "/bin/python3.13")
        return FileManager.default.isExecutableFile(atPath:file.path) ? file : nil
    }

    private static let profile = """
        (version 1)
        (deny default)
        (import "dyld-support.sb")
        (allow process-exec (literal (param "PYTHON")))
        (allow sysctl-read)
        (allow file-read* file-map-executable (subpath "/System/Library") (subpath "/usr/lib") (subpath (param "FRAMEWORK")))
        (allow file-read* (subpath "/usr/share") (literal "/dev/urandom") (literal "/dev/null") (literal "/private/etc/localtime") (subpath (param "INPUTS")))
        (allow file-read* (subpath (param "WORK")))
        (allow file-map-executable (subpath (param "PACKAGES")))
        """
    private static let bootstrap = """
        import resource, sys, json
        for key, limit in [(resource.RLIMIT_CPU, int(sys.argv.pop(1))), (resource.RLIMIT_FSIZE, 33554432), (resource.RLIMIT_CORE, 0), (resource.RLIMIT_NOFILE, 128)]:
            resource.setrlimit(key, (limit, limit))
        payload = json.load(sys.stdin.buffer)
        if 'command' in payload:
            import os
            os.execv(payload['command'][0], payload['command'])
        class Inputs(dict):
            def __getitem__(self, key):
                value = super().__getitem__(key)
                pending.discard(key)
                return value
            def get(self, key, default=None):
                return self[key] if key in self else default
            def items(self):
                for key in self:
                    yield key, self[key]
            def values(self):
                for key in self:
                    yield self[key]
        sys.path.extend(payload.get('libraries', []))
        pending = set(payload['requiredReads'])
        scope = {'__name__':'__main__', 'inputs':Inputs(payload['inputs']) if pending else payload['inputs']}
        if 'files' in payload:
            scope['files'] = {name:open(name,'rb').read() for name in payload['files']}
        exec(compile(payload['code'], '<task>', 'exec'), scope)
        if pending:
            raise ValueError('Read all bound inputs before using this result')
        if 'files' in payload:
            for expression in payload['expressions']:
                if eval(expression, scope) is not True:
                    raise AssertionError()
            print(payload['marker'])
        """

    static let binDirectories = ["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]

    static func executable(_ path: String) -> String? {
        guard !path.isEmpty, !path.utf8.contains(0) else { return nil }
        guard let slash = path.lastIndex(of:"/") else {
            for directory in binDirectories {
                if let resolved = executable(directory + "/" + path) { return resolved }
            }
            return nil
        }
        let directory = String(path[..<slash])
        guard binDirectories.contains(directory),
              let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let target = String(cString: resolved)
        let parent = (target as NSString).deletingLastPathComponent
        if !binDirectories.contains(parent) {
            let prefix = (directory as NSString).deletingLastPathComponent
            guard ["/opt/homebrew", "/usr/local"].contains(prefix), target.hasPrefix(prefix + "/Cellar/"),
                  parent.hasSuffix("/bin") || parent.hasSuffix("/sbin") else { return nil }
        }
        var info = stat()
        guard stat(target, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isExecutableFile(atPath:target) else { return nil }
        return target
    }

    func execute(stdin:FileHandle,output:FileHandle) async throws -> Int32 {
        guard (1...Self.maximumSeconds).contains(seconds) else { throw CocoaError(.fileReadCorruptFile) }
        let work = root.appendingPathComponent("work",isDirectory:true)
        let inputs = root.appendingPathComponent("inputs",isDirectory:true)
        guard let python = Self.python, root.isFileURL, root.lastPathComponent.hasPrefix("orvlet-program-"),
              UUID(uuidString:String(root.lastPathComponent.dropFirst("orvlet-program-".count))) != nil,
              [root,work,inputs].allSatisfy({ dir in
                  var info = stat()
                  return lstat(dir.path,&info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
              }),
              paths.allSatisfy({ ($0 as NSString).deletingLastPathComponent == inputs.path }),
              (command == nil && requestedPath == nil) || (command != nil && requestedPath.flatMap(Self.executable) == command)
        else { throw CocoaError(.fileReadNoPermission) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/sandbox-exec")
        process.environment = ["HOME":work.path,"TMPDIR":work.path,"LC_ALL":"en_US.UTF-8"]
        process.currentDirectoryURL = work
        let framework = python.deletingLastPathComponent().deletingLastPathComponent()
        var profile = Self.profile + (writable ? "\n(allow file-write* (subpath (param \"WORK\")))" : "")
        if command != nil {
            profile += "\n(allow file-read* file-map-executable process-exec (literal (param \"COMMAND\")))"
        }
        if let executable = command, executable.hasPrefix("/opt/homebrew/") || executable.hasPrefix("/usr/local/") {
            profile += #"""

            (allow file-read-metadata (regex #"^/(opt/homebrew|usr/local)/opt/[^/]+$"))
            (allow file-read* file-map-executable (regex #"^/(opt/homebrew|usr/local)/(Cellar/[^/]+/[^/]+/|opt/[^/]+/)?lib/([^/]+/)*[^/]+[.]dylib$"))
            """#
        }
        process.arguments = ["-D","COMMAND="+(command ?? python.path),"-D","PYTHON="+python.path,"-D","FRAMEWORK="+framework.path,
            "-D","WORK="+work.path,"-D","PACKAGES="+inputs.appendingPathComponent(".packages").path,"-D","INPUTS="+inputs.path,"-p",profile,
            python.path,"-I","-B","-S","-c",Self.bootstrap,String(cpuSeconds)] + paths
        process.standardInput = stdin
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = ContinuousClock.now.advanced(by:.seconds(seconds))
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        while process.isRunning {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.stride)
            if proc_pidinfo(process.processIdentifier, PROC_PIDTASKINFO, 0, &info, size) == size,
               info.pti_resident_size > 256 * 1024 * 1024 { throw CocoaError(.fileReadTooLarge) }
            try await Task.sleep(for:.milliseconds(30))
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        return process.terminationStatus
    }
}

// The signed peers exchange a bounded tree through a descriptor. No archive
// programs, symbolic links, ownership, executable bits or extended attributes.
nonisolated enum ProgramFiles {
    private struct Limit {
        var bytes = 256 * 1024 * 1024
        var entries = 16384
        mutating func take(_ length:Int) throws {
            guard entries > 0, length >= -1, length <= bytes else { throw CocoaError(.fileReadTooLarge) }
            entries -= 1
            bytes -= max(0,length)
        }
    }

    private static func copy(_ count:Int, from source:FileHandle, to target:FileHandle) throws {
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try source.read(upToCount:min(remaining,262144)), !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try target.write(contentsOf:data)
            remaining -= data.count
        }
    }

    static func encode(root:URL, names:[String], into stream:FileHandle) throws {
        try stream.truncate(atOffset:0)
        try stream.seek(toOffset:0)
        var budget = Limit()
        func visit(_ url:URL, _ name:String, depth:Int) throws {
            try Task.checkCancellation()
            var info = stat()
            guard depth <= 48, lstat(url.path,&info) == 0 else { throw CocoaError(.fileReadCorruptFile) }
            let folder = info.st_mode & S_IFMT == S_IFDIR
            guard folder || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else { return }
            let length = folder ? -1 : Int(info.st_size)
            try budget.take(length)
            let header = try JSONEncoder().encode(Entry(name:name,length:length))
            guard header.count < 8192 else { throw CocoaError(.fileWriteInvalidFileName) }
            try stream.write(contentsOf:Data([UInt8(header.count >> 8), UInt8(header.count & 255)]))
            try stream.write(contentsOf:header)
            if folder {
                for child in try FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil) {
                    try visit(child,name+"/"+child.lastPathComponent,depth:depth+1)
                }
            } else {
                let file = try FileHandle(forReadingFrom:url)
                defer { try? file.close() }
                try copy(length,from:file,to:stream)
            }
        }
        for name in names { try visit(root.appendingPathComponent(name),name,depth:0) }
        try stream.write(contentsOf:Data([0,0]))
    }

    private struct Entry:Codable { let name:String; let length:Int }

    static func decode(_ stream:FileHandle, into root:URL, names:Set<String>) throws {
        try stream.seek(toOffset:0)
        var budget = Limit(), remaining = names
        while true {
            try Task.checkCancellation()
            guard let pair = try stream.read(upToCount:2), pair.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
            let count = Int(pair[0]) * 256 + Int(pair[1])
            if count == 0 { break }
            guard count < 8192, let data = try stream.read(upToCount:count), data.count == count else { throw CocoaError(.fileReadCorruptFile) }
            let entry = try JSONDecoder().decode(Entry.self,from:data)
            try budget.take(entry.length)
            let parts = entry.name.components(separatedBy:"/")
            guard let first = parts.first, names.contains(first), parts.count <= 49,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else { throw CocoaError(.fileReadInvalidFileName) }
            let url = root.appendingPathComponent(entry.name)
            if entry.length == -1 {
                try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                remaining.remove(entry.name)
            } else {
                let fd = open(url.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY,0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                let out = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
                defer { try? out.close() }
                try copy(entry.length,from:stream,to:out)
            }
        }
        guard remaining.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
    }
}
