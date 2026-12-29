import CryptoKit
import Foundation

// Only bytes observed through the public reader may enter the cross-project cache.
// Project definitions retain the immutable lock. Execution never fetches a newer version.
struct ProgramDependency: Codable, Hashable, Sendable {
    let url:String
    let sha256:String
    var package:String?
    var version:String?

    @MainActor static var schema:[String:Any] {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let named: [String:Any] = ["type":"object","required":["name"],
            "properties":["name":["type":"string","minLength":1,"maxLength":128] as [String:Any],
                          "constraint":["type":"string","maxLength":120] as [String:Any]]]
        let locked: [String:Any] = ["type":"object","required":["url","sha256"],
            "properties":["url":["type":"string"],"sha256":["type":"string","minLength":64,"maxLength":64] as [String:Any],
                          "package":["type":"string"],"version":["type":"string"]]]
        return ["type":"array","description":"Omit for standard libraries. Use objects with name and optional constraint for PyPI (PEP 440) or npm (single-file CommonJS via require(name), no global or relative files). Empty constraint selects the latest compatible version. Transitive dependencies pin on save. Alternatively supply only observed HTTPS url and sha256 pairs for macOS \(arch) CPython 3.13 wheels or ordered global JS scripts.",
                "items":["anyOf":[named,locked]]]
    }

    private var file:URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] {
            return URL(fileURLWithPath:path).appendingPathComponent("Packages").appendingPathComponent(sha256)
        }
        #endif
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("Orvlet/Packages/v1").appendingPathComponent(sha256)
    }

    func validate() throws {
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (try? PublicDataClient.url(url)) != nil else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func verified(_ data:Data) throws -> Data {
        guard !data.isEmpty, data.count <= PublicDataClient.resourceLimit,
              SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == sha256 else {
            throw ToolArgumentError(path:"$.dependencies",issue:"Dependency integrity check failed.",reasonCode:"dependency_digest_mismatch")
        }
        return data
    }

    func bytes() throws -> Data {
        try validate()
        guard let data = try? Data(contentsOf:file,options:.mappedIfSafe) else {
            throw ToolArgumentError(path:"$.dependencies",issue:"Read the missing dependency as a public file and verify the locked version again.",reasonCode:"dependency_not_cached")
        }
        return try verified(data)
    }

    func install(_ data:Data) throws {
        try validate()
        let bytes = try verified(data)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try bytes.write(to:file,options:.atomic)
    }

    @MainActor static func restore(_ dependencies:[Self],fetch:PackageResolution.Fetch = PackageResolution.download) async throws {
        var budget = TemporaryResources.capacity
        for lock in dependencies {
            try Task.checkCancellation()
            try lock.validate()
            if let data = try? lock.bytes() { budget -= data.count }
            else {
                let bytes = try await fetch(PublicDataClient.url(lock.url))
                budget -= bytes.count
                guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                try Task.checkCancellation()
                try lock.install(bytes)
            }
            guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
        }
    }

    static func scripts(_ dependencies:[Self]) throws -> [String] {
        var budget = 8 * 1024 * 1024
        var scripts = [String]()
        var factories = [String]()
        for lock in dependencies {
            let data = try lock.bytes()
            budget -= data.count
            guard budget >= 0, let script = String(data:data,encoding:.utf8) else { throw CocoaError(.fileReadCorruptFile) }
            if let name = lock.package {
                let quoted = String(decoding:try JSONEncoder().encode(name),as:UTF8.self)
                factories.append("[\(quoted), function(module,exports,require){\n\(script)\n}]")
            } else { scripts.append(script) }
        }
        if !factories.isEmpty {
            scripts.insert("""
                (()=>{const loaders=new Map([\(factories.joined(separator:","))]),cache=new Map();
                globalThis.require=function require(name){
                  if(cache.has(name))return cache.get(name).exports;
                  if(!loaders.has(name)){
                    if(typeof name==='string'&&(name.startsWith('./')||name.startsWith('../')))require.missingRelative=true;
                    throw Error('Unavailable module: '+name);
                  }
                  const module={exports:{}};cache.set(name,module);
                  try{loaders.get(name)(module,module.exports,require);return module.exports}
                  catch(error){cache.delete(name);throw error}
                }})();
                """,at:0)
        }
        return scripts
    }
}
