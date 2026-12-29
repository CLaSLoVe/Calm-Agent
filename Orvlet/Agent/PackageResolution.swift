import CryptoKit
import Foundation

@MainActor enum PackageResolution {
    typealias Fetch = @MainActor (URL) async throws -> Data

    // Public registry hosts only. Reuse transport, never response bytes or
    // version choices. Each read still checks the address and current proxy.
    private static let connections = PublicDataClient.Connections()

    // A calculation and the project that saves it must see the same bytes.
    // New requests get a fresh set of pins. Never cache an incomplete result.
    final class Pins {
        private struct Key: Hashable {
            let python:Bool
            let rules:[String:String]
        }
        private var saved = [Key:[ProgramDependency]]()

        func resolve(_ rules:[String:String], python:Bool, fetch:Fetch? = nil) async throws -> [ProgramDependency] {
            let key = Key(python:python,rules:rules)
            if let previous = saved[key] {
                try await DecisionLimit.run(seconds:45) {
                    try await ProgramDependency.restore(previous,fetch:fetch ?? download)
                }
                return previous
            }
            let locks = try await PackageResolution.resolve(rules,python:python,fetch:fetch)
            try Task.checkCancellation()
            saved[key] = locks
            return locks
        }
    }

    static func download(_ url:URL) async throws -> Data {
        try await PublicDataClient.body(url,accept:"*/*",limit:PublicDataClient.resourceLimit).0
    }

    // The deadline covers the whole operation, including the final downloads.
    static func resolve(_ rules:[String:String], python:Bool, fetch:Fetch? = nil) async throws -> [ProgramDependency] {
        guard let file = Bundle.main.url(forResource:"PackageResolver",withExtension:"txt"),
              !rules.isEmpty, rules.allSatisfy({ valid($0.key) && $0.value.utf8.count <= 120 }) else {
            throw ToolArgumentError(path:"$.dependencies",issue:"Supply public registry package names and compatible versions.",reasonCode:"invalid_registry_requirement")
        }
        return try await DecisionLimit.run(seconds:45) {
            let read:Fetch = fetch ?? { url in
                try await PublicDataClient.window(url,accept:"*/*",limit:PublicDataClient.resourceLimit,redirects:0,connections:connections).data
            }
            return try await solve(rules, python:python, code:String(contentsOf:file,encoding:.utf8), fetch:read)
        }
    }

    // Fetch independent records together. Keep order independent of network timing.
    private static func read(_ urls:[URL], fetch:@escaping Fetch) async throws -> [Result<Data,Error>] {
        try Task.checkCancellation()
        precondition(urls.count <= PublicDataClient.batchWidth)
        return await withTaskGroup(of:(Int,Result<Data,Error>).self) { group in
            for (index,url) in urls.enumerated() {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        return (index,.success(try await fetch(url)))
                    } catch { return (index,.failure(error)) }
                }
            }
            var results = [Result<Data,Error>](repeating:.failure(CancellationError()),count:urls.count)
            for await (index,result) in group { results[index] = result }
            return results
        }
    }

    // Decode a registry response once off the UI thread. Only the resolver's
    // fields cross into the isolated interpreter, in stable key order.
    private actor Registry {
        private var records = [String:[String:Any]]()

        func insert(_ bytes:Data, key:String, python:Bool) throws {
            try Task.checkCancellation()
            guard let record = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
            if python {
                records[key] = record.filter { $0.key == "info" || $0.key == "releases" }
            } else {
                guard let versions = record["versions"] as? [String:[String:Any]] else { throw CocoaError(.fileReadCorruptFile) }
                let fields:Set<String> = ["type","main","dependencies","peerDependencies","optionalDependencies"]
                records[key] = ["versions":versions.mapValues { $0.filter { fields.contains($0.key) } }]
            }
        }

        func prepare(_ input:URL, rules:[String:String], python:Bool) throws {
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject:["python":python,"records":records,"requirements":rules],options:.sortedKeys)
            guard data.count <= PublicDataClient.resourceLimit else { throw CocoaError(.fileReadTooLarge) }
            try Task.checkCancellation()
            try data.write(to:input,options:.atomic)
        }
    }

    private static func solve(_ rules:[String:String], python:Bool, code:String, fetch:@escaping Fetch) async throws -> [ProgramDependency] {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:input) }
        let registry = Registry()
        var attempted = Set<String>(), failures = [String:Error]()
        var budget = TemporaryResources.capacity
        let width = PublicDataClient.batchWidth
        while true {
            try await registry.prepare(input,rules:rules,python:python)
            try Task.checkCancellation()
            let worker = try LocalProgram()
            _ = try await worker.run(code:code,attachments:[input])
            try Task.checkCancellation()
            guard worker.passed, let result = try JSONSerialization.jsonObject(with:Data(contentsOf:worker.outputs(["resolution.json"])[0])) as? [String:Any] else {
                throw ToolArgumentError(path:"$.dependencies",issue:"The bundled resolver could not parse the package requirements or registry metadata.",reasonCode:"dependency_resolution_failed")
            }
            if let needs = result["needs"] as? [[String]], let first = needs.first {
                let required = first.joined(separator:"@")
                if let failure = failures[required] { throw failure }
                guard !attempted.contains(required) else { throw PipelineFailure.execution }
                var pending = [(key:String,url:URL)]()
                for need in needs {
                    let key = need.joined(separator:"@")
                    if !attempted.insert(key).inserted { continue }
                    do {
                        guard need.count == 2, valid(need[0]), need[1].wholeMatch(of:/[a-zA-Z0-9.+!_-]*/) != nil else {
                            throw PipelineFailure.targetUnavailable
                        }
                        let name = need[0], version = need[1]
                        let address = python ? "https://pypi.org/pypi/" + name + (version.isEmpty ? "" : "/" + version) + "/json"
                            : "https://registry.npmjs.org/" + name.replacingOccurrences(of:"/",with:"%2F")
                        pending.append((key,try PublicDataClient.url(address)))
                    } catch { failures[key] = error }
                }
                // A sibling may become irrelevant after version backtracking. Only
                // report a failed read if the solver actually requests that record.
                for base in stride(from:0,to:pending.count,by:width) {
                    if let failure = failures[required] { throw failure }
                    let batch = pending[base..<min(base+width,pending.count)]
                    let responses = try await read(batch.map(\.url),fetch:fetch)
                    try Task.checkCancellation()
                    for (entry,response) in zip(batch,responses) {
                        switch response {
                        case .failure(let error): failures[entry.key] = error
                        case .success(let bytes):
                            budget -= bytes.count
                            guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                            do { try await registry.insert(bytes,key:entry.key,python:python) }
                            catch { failures[entry.key] = error }
                        }
                    }
                }
                if let failure = failures[required] { throw failure }
                continue
            }
            guard let rows = result["locks"] as? [[String:String]], !rows.isEmpty else {
                throw ToolArgumentError(path:"$.dependencies",issue:"No compatible binary or common set of versions. Use pure or macOS wheels, or single-file CommonJS packages.",reasonCode:"no_compatible_dependency")
            }
            var locks = [ProgramDependency]()
            for base in stride(from:0,to:rows.count,by:width) {
                let batch = rows[base..<min(base+width,rows.count)]
                let urls = try batch.map { row -> URL in
                    guard let address = row["url"], let name = row["package"], valid(name), row["version"] != nil else { throw PipelineFailure.execution }
                    let url = try PublicDataClient.url(address)
                    guard url.host == (python ? "files.pythonhosted.org":"cdn.jsdelivr.net"), !python || row["sha256"] != nil else { throw PipelineFailure.targetUnavailable }
                    return url
                }
                let responses = try await read(urls,fetch:fetch)
                for ((row,url),response) in zip(zip(batch,urls),responses) {
                    try Task.checkCancellation()
                    let bytes = try response.get()
                    budget -= bytes.count
                    guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
                    let digest = row["sha256"] ?? SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
                    let lock = ProgramDependency(url:url.absoluteString,sha256:digest,package:row["package"],version:row["version"])
                    try lock.install(bytes)
                    locks.append(lock)
                }
            }
            return locks
        }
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
        return try await packagePins.resolve(Self.packageRequirements(entries),python:python)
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
