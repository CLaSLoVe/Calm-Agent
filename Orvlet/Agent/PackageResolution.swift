import CryptoKit
import Foundation

@MainActor enum PackageResolution {
    typealias Fetch = (URL) async throws -> Data
    static func download(_ url:URL) async throws -> Data {
        try await PublicDataClient.body(url,accept:"*/*",limit:PublicDataClient.resourceLimit).0
    }

    static func resolve(_ rules:[String:String], python:Bool, fetch:Fetch = download) async throws -> [ProgramDependency] {
        guard let file = Bundle.main.url(forResource:"PackageResolver",withExtension:"txt"),
              !rules.isEmpty, rules.allSatisfy({ valid($0.key) && $0.value.utf8.count <= 120 }) else {
            throw ToolArgumentError(path:"$.dependencies",issue:"Supply public registry package names and compatible versions.",reasonCode:"invalid_registry_requirement")
        }
        let code = try String(contentsOf:file,encoding:.utf8)
        var records = [String:Any]()
        let start = ContinuousClock.now
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:input) }
        var budget = TemporaryResources.capacity
        while ContinuousClock.now < start + .seconds(45) {
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject:["python":python,"records":records,"requirements":rules])
            guard data.count <= PublicDataClient.resourceLimit else { throw CocoaError(.fileReadTooLarge) }
            try data.write(to:input,options:.atomic)
            let worker = try LocalProgram()
            _ = try await worker.run(code:code,attachments:[input])
            guard worker.passed, let result = try JSONSerialization.jsonObject(with:Data(contentsOf:worker.outputs(["resolution.json"])[0])) as? [String:Any] else {
                throw ToolArgumentError(path:"$.dependencies",issue:"The bundled resolver could not parse the package requirements or registry metadata.",reasonCode:"dependency_resolution_failed")
            }
            if let need = result["need"] as? [String], need.count == 2, valid(need[0]), need[1].wholeMatch(of:/[a-zA-Z0-9.+!_-]*/) != nil {
                let name = need[0], version = need[1], key = name + "@" + version
                guard records[key] == nil else { throw PipelineFailure.execution }
                let address = python ? "https://pypi.org/pypi/" + name + (version.isEmpty ? "" : "/" + version) + "/json"
                    : "https://registry.npmjs.org/" + name.replacingOccurrences(of:"/",with:"%2F")
                let bytes = try await fetch(PublicDataClient.url(address))
                budget -= bytes.count
                guard budget >= 0, let json = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
                records[key] = json.filter { ["info","releases","versions"].contains($0.key) }
                continue
            }
            guard let rows = result["locks"] as? [[String:String]], !rows.isEmpty else {
                throw ToolArgumentError(path:"$.dependencies",issue:"No compatible binary or common set of versions. Use pure or macOS wheels, or single-file CommonJS packages.",reasonCode:"no_compatible_dependency")
            }
            var locks = [ProgramDependency]()
            for row in rows {
                try Task.checkCancellation()
                guard let address = row["url"], let name = row["package"], valid(name), let version = row["version"] else { throw PipelineFailure.execution }
                let url = try PublicDataClient.url(address)
                guard url.host == (python ? "files.pythonhosted.org":"cdn.jsdelivr.net"), !python || row["sha256"] != nil else { throw PipelineFailure.targetUnavailable }
                let bytes = try await fetch(url)
                budget -= bytes.count
                guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                let digest = row["sha256"] ?? SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
                let lock = ProgramDependency(url:address,sha256:digest,package:name,version:version)
                try lock.install(bytes)
                locks.append(lock)
            }
            return locks
        }
        throw URLError(.timedOut)
    }

    private static func valid(_ name:String) -> Bool {
        name.utf8.count <= 128 && name.wholeMatch(of:/(?:@[A-Za-z0-9_-]+\/)?[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
    }
}

extension RequestObservations {
    @MainActor func resolveDependencies(_ raw:Any?,python:Bool) async throws -> [ProgramDependency] {
        guard let entries = raw as? [[String:Any]], entries.contains(where: { $0["name"] != nil }) else {
            return try dependencies(raw)
        }
        return try await PackageResolution.resolve(Self.packageRequirements(entries),python:python)
    }

    static func packageRequirements(_ entries:[[String:Any]]) throws -> [String:String] {
        var rules = [String:String]()
        for entry in entries {
            guard let name = entry["name"] as? String, rules[name] == nil,
                  entry.keys.allSatisfy({ $0 == "name" || $0 == "constraint" }),
                  entry["constraint"] == nil || entry["constraint"] is String || entry["constraint"] is NSNull else {
                throw ToolArgumentError(path:"$.dependencies",issue:"Use distinct names with optional constraints or an exact lock list.",reasonCode:"invalid_dependency_list")
            }
            rules[name] = entry["constraint"] as? String ?? ""
        }
        return rules
    }
}
