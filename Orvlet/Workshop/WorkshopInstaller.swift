import CryptoKit
import Foundation

actor WorkshopInstaller {
    private nonisolated struct Envelope: Codable {
        let payload: Data
        let signature: Data
    }

    private let directory: URL
    private let reviewKey: Curve25519.Signing.PublicKey
    private let limit = 64 * 1024

    init(reviewKey: Curve25519.Signing.PublicKey, directory: URL = URL.applicationSupportDirectory
        .appending(path: "Orvlet/Workshop", directoryHint: .isDirectory)) {
        self.reviewKey = reviewKey
        self.directory = directory
    }

    private func file(_ id: String) throws -> URL {
        guard WorkshopPackage.validID(id) else { throw WorkshopError.invalidPackage }
        return directory.appendingPathComponent(id).appendingPathExtension("orvlet")
    }

    private func verify(_ bytes: Data) throws -> WorkshopPackage {
        guard bytes.count <= limit else { throw WorkshopError.invalidPackage }
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard reviewKey.isValidSignature(envelope.signature, for: envelope.payload) else {
            throw WorkshopError.untrustedPackage
        }
        return try WorkshopPackage.parse(envelope.payload)
    }

    private func read(_ url: URL) throws -> WorkshopPackage {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= limit
        else { throw WorkshopError.invalidPackage }
        let package = try verify(Data(contentsOf: url))
        guard package.id == url.deletingPathExtension().lastPathComponent else { throw WorkshopError.invalidPackage }
        return package
    }

    @discardableResult
    func install(_ bytes: Data) throws -> WorkshopPackage {
        let package = try verify(bytes)
        let destination = try file(package.id)
        if FileManager.default.fileExists(atPath: destination.path) {
            let current = try read(destination)
            if current == package { return current }
            guard package.version > current.version else { throw WorkshopError.conflictingVersion }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: destination, options: .atomic)
        return package
    }

    func installed() throws -> [WorkshopPackage] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return urls.filter { $0.pathExtension == "orvlet" }.compactMap { try? read($0) }.sorted { $0.id < $1.id }
    }

    func uninstall(_ id: String) throws {
        let url = try file(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
