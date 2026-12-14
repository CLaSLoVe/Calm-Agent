import Darwin
import Foundation

// Keep an immutable copy even if the producing program edits or deletes its output.
nonisolated final class TemporaryResources {
    static let capacity = 64 * 1024 * 1024
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("bound-" + UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    }

    deinit { try? FileManager.default.removeItem(at:folder) }

    func stream<S:AsyncSequence>(_ bytes:S,limit:Int) async throws -> Data where S.Element == UInt8 {
        let file = folder.appendingPathComponent(UUID().uuidString)
        try Data().write(to:file,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:file) }
        let output = try FileHandle(forWritingTo:file)
        defer { try? output.close() }
        var chunk = Data()
        var count = 0
        for try await byte in bytes {
            guard count < min(limit,Self.capacity) else { throw PublicDataClient.tooLarge(limit) }
            chunk.append(byte)
            count += 1
            if chunk.count == 65536 {
                try Task.checkCancellation()
                try output.write(contentsOf:chunk)
                chunk.removeAll(keepingCapacity:true)
            }
        }
        try Task.checkCancellation()
        try output.write(contentsOf:chunk)
        try output.close()
        return count == 0 ? Data() : try Data(contentsOf:file,options:.alwaysMapped)
    }

    func snapshot(_ resource: BoundResource) throws -> BoundResource {
        let file = folder.appendingPathComponent(UUID().uuidString)
        try resource.data.write(to:file,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:file) }
        let copy = try BoundResource(data:Data(contentsOf:file,options:.alwaysMapped),mime:resource.mime)
        guard copy.digest == resource.digest else { throw CocoaError(.fileWriteUnknown) }
        return copy
    }
}

// Only the repository supplies a file store. Wire and tool decoders cannot open stored digests.
nonisolated final class ResourceArchive: @unchecked Sendable {
    static let key = CodingUserInfoKey(rawValue:"app.orvlet.project-resources")!
    private let lock = NSLock()
    private var contents = [String:Data]()

    func register(_ resource:BoundResource) {
        lock.withLock { contents[resource.digest] = resource.data }
    }

    func encoder() -> JSONEncoder {
        let result = JSONEncoder()
        result.userInfo[Self.key] = self
        return result
    }

    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(file:URL, expected:Int) throws {
            var info = stat()
            guard lstat(file.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_size == expected else { throw CocoaError(.fileReadCorruptFile) }
            device = info.st_dev
            inode = info.st_ino
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    func save(in folder:URL, verified:[String:FileIdentity]) throws -> [String:FileIdentity] {
        let files = lock.withLock { contents }
        if files.isEmpty { return [:] }
        var current = [String:FileIdentity]()
        let fm = FileManager.default
        for url in [folder.deletingLastPathComponent(),folder] {
            try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try Self.checkDirectory(url)
        }
        for (digest,bytes) in files {
            let file = folder.appendingPathComponent(digest)
            if !fm.fileExists(atPath:file.path) { try bytes.write(to:file,options:.atomic) }
            let identity = try FileIdentity(file:file,expected:bytes.count)
            if verified[digest] != identity {
                let copy = try BoundResource(data:Self.read(digest,from:folder),mime:nil)
                guard copy.digest == digest else { throw CocoaError(.fileWriteUnknown) }
            }
            current[digest] = identity
        }
        return current
    }

    static func decoder(folder:URL) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[key] = folder
        return decoder
    }

    private static func checkDirectory(_ directory:URL) throws {
        let values = try directory.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
    }

    static func read(_ digest:String, from folder:URL) throws -> Data {
        guard digest.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw CocoaError(.fileReadCorruptFile) }
        try checkDirectory(folder.deletingLastPathComponent())
        try checkDirectory(folder)
        let file = folder.appendingPathComponent(digest)
        let values = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let count = values.fileSize, (1...TemporaryResources.capacity).contains(count) else { throw CocoaError(.fileReadCorruptFile) }
        return try Data(contentsOf:file,options:.mappedIfSafe)
    }

    // The writer calls this only after durable publication of a fully readable snapshot.
    static func prune(_ folder:URL, keeping active:Set<String>) {
        guard (try? checkDirectory(folder.deletingLastPathComponent())) != nil,
              (try? checkDirectory(folder)) != nil,
              let files = try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) else { return }
        for file in files where !active.contains(file.lastPathComponent) {
            guard file.lastPathComponent.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  let values = try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at:file)
        }
    }
}

extension BoundResource: Codable {
    private enum Keys:String,CodingKey { case data, mime, digest }

    nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy:Keys.self)
        let mime = try values.decode(String.self,forKey:.mime)
        if let digest = try values.decodeIfPresent(String.self,forKey:.digest) {
            guard let folder = decoder.userInfo[ResourceArchive.key] as? URL, !values.contains(.data) else {
                throw CocoaError(.fileReadNoPermission)
            }
            try self.init(data:ResourceArchive.read(digest,from:folder),mime:mime)
            guard self.digest == digest else { throw CocoaError(.fileReadCorruptFile) }
        } else {
            try self.init(data:values.decode(Data.self,forKey:.data),mime:mime)
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy:Keys.self)
        try values.encode(mime,forKey:.mime)
        if let archive = encoder.userInfo[ResourceArchive.key] as? ResourceArchive {
            archive.register(self)
            try values.encode(digest,forKey:.digest)
        } else {
            try values.encode(data,forKey:.data)
        }
    }
}
