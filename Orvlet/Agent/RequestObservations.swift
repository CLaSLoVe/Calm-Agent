import Foundation
import CryptoKit

nonisolated struct BoundResource: Hashable, Sendable {
    let data: Data
    let mime: String
    let digest: String
    var dataURL: String { "data:\(mime);base64," + data.base64EncodedString() }

    init(data: Data, mime: String?) throws {
        guard !data.isEmpty else { throw ToolArgumentError(path:"$.resourceBindings",issue:"The source returned no bytes.") }
        self.data = data
        digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        let type = mime?.lowercased() ?? ""
        self.mime = type.wholeMatch(of: /[a-z0-9.+_-]+\/[a-z0-9.+_-]+/) == nil ? "application/octet-stream" : type
    }
}

struct RequestObservations {
    let packagePins = PackageResolution.Pins()
    // Keep complete bounded responses for a change of representation within this request.
    private var responses = [String:PublicDataClient.Window]()
    private var responseBytes = 0
    mutating func remember(_ window:PublicDataClient.Window, address:String) {
        let key = SourceReadFailure.route(address)
        guard responses[key] == nil, !window.partial, !window.data.isEmpty,
              (window.response as? HTTPURLResponse)?.statusCode != 206,
              responseBytes + window.data.count <= PublicDataClient.resourceLimit else { return }
        responses[key] = window
        responseBytes += window.data.count
    }
    func response(_ address:String, raw:Bool) -> PublicDataClient.Window? {
        guard let window = responses[SourceReadFailure.route(address)],
              window.data.count <= PublicDataClient.readLimit(window.response,raw:raw) else { return nil }
        return window
    }

    // The server's URI is private to this request. Charge link metadata to
    // the same budget as other tool receipts and keep a handle stable on reread.
    private struct ServerLink: Hashable {
        let registration:UUID
        let uri:String
    }
    private var links = [String:ServerLink]()
    private var handles = [ServerLink:String]()

    mutating func retainLinks(_ values:[String], registration:UUID) throws -> [[String:String]] {
        var rows = [[String:String]]()
        for uri in values {
            let link = ServerLink(registration:registration,uri:uri)
            let key = handles[link] ?? UUID().uuidString
            if links[key] == nil {
                try reserve([key,registration.uuidString,uri])
                links[key] = link
                handles[link] = key
            }
            rows.append(["link":key])
        }
        try reserve(rows)
        return rows
    }

    func serverURI(_ handle:String, registration:UUID) -> String? {
        guard let entry = links[handle], entry.registration == registration else { return nil }
        return entry.uri
    }

    private var retainedBytes = 0
    private var storage: TemporaryResources?
    enum ResourceUse: String, Hashable { case read, preview, save, dependency, upload, requestTransfer }
    private var materials: [(handle:String, resource:BoundResource, metadata:[String:Any], uses:Set<ResourceUse>)] = []

    /// This lookup only prepares the one-time transfer review. It never
    /// upgrades a resource or admits material from a local-only workspace.
    func transferCandidate(_ handle:String) -> (file:BoundResource, origin:String)? {
        guard let item = materials.first(where:{ $0.handle == handle }),
              item.uses.contains(.upload) || item.uses.contains(.requestTransfer),
              let source = item.metadata["source"] as? String else { return nil }
        return (item.resource,source)
    }

    mutating func retainPublicFile(_ resource:BoundResource, source:String) throws -> [String:Any] {
        _ = try PublicDataClient.url(source)
        return try retainResource(resource,source:source,uses:[.read,.save,.preview,.dependency,.upload])
    }

    mutating func retainResource(_ resource: BoundResource, source: String, uses:Set<ResourceUse> = [.read,.preview,.save,.upload]) throws -> [String:Any] {
        let digest = resource.digest
        if let existing = materials.first(where: { $0.metadata["sha256"] as? String == digest && $0.resource.mime == resource.mime && $0.uses == uses && $0.metadata["source"] as? String == source }) {
            return existing.metadata.merging(["source":source]) { _, new in new }
        }
        let handle = "resource-" + UUID().uuidString
        let metadata: [String:Any] = ["resource":handle,"contentType":resource.mime,"bytes":resource.data.count,
                                     "sha256":digest,"source":String(source.prefix(2048))]
        guard resource.data.count <= TemporaryResources.capacity - retainedBytes else {
            throw ToolArgumentError(path:"$.resourceBindings",issue:"Resource exceeds remaining request storage. Use a smaller representation.")
        }
        let files = try storage ?? TemporaryResources()
        storage = files
        let saved = try files.snapshot(resource)
        try reserve(metadata)
        retainedBytes += resource.data.count
        materials.append((handle,saved,metadata,uses))
        return metadata
    }

    func dependencies(_ raw:Any?) throws -> [ProgramDependency] {
        guard let raw else { return [] }
        let locks = try JSONDecoder().decode([ProgramDependency].self,from:JSONSerialization.data(withJSONObject:raw))
        guard try JSONEncoder().encode(locks).count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
        for item in locks {
            try item.validate()
            if let match = materials.first(where:{ $0.uses.contains(.dependency) && $0.resource.digest == item.sha256 && $0.metadata["source"] as? String == item.url }) {
                try item.install(match.resource.data)
            } else { _ = try item.bytes() }
        }
        return locks
    }

    static let resourceRangesSchema: [String:Any] = [
        "type":"object", "description":"Optional byte slices keyed by resourceBindings name. JS receives each slice as a data URL in input.resources. Use nonnegative offsets, up to 128 KiB per slice, and stay within the worker input budget.",
        "additionalProperties":["type":"object","required":["offset","length"],"additionalProperties":false,
            "properties":["offset":["type":"integer","minimum":0],"length":["type":"integer","minimum":1,"maximum":131072]]] as [String:Any]
    ]

    func workerResources(_ arguments:[String:Any]) throws -> [String:BoundResource] {
        let files = try resources(arguments)
        var slices = files
        if let raw = arguments["resourceRanges"] {
            guard let ranges = raw as? [String:[String:Int]] else {
                throw ToolArgumentError(path:"$.resourceRanges",issue:"Supply integer offset and length for each resource name.")
            }
            for (name,range) in ranges {
                guard let file = files[name], let offset = range["offset"], let length = range["length"],
                      offset >= 0, (1...131072).contains(length), offset <= file.data.count - length else {
                    throw ToolArgumentError(path:"$.resourceRanges",issue:"Use a bound resource and a byte slice within its size, at most 128 KiB.")
                }
                let start = file.data.startIndex + offset
                slices[name] = try BoundResource(data:file.data.subdata(in:start..<(start + length)),mime:file.mime)
            }
        }
        guard slices.values.reduce(0, { $0 + (($1.data.count + 2) / 3) * 4 }) <= 262144 else {
            throw ToolArgumentError(path:"$.resourceRanges",issue:"Use smaller byte slices to fit the JS worker input budget or read the complete file in Python.")
        }
        return slices
    }

    func resources(_ arguments: [String:Any], use:ResourceUse = .read, local:[String:BoundResource] = [:]) throws -> [String:BoundResource] {
        guard let raw = arguments["resourceBindings"] else { return [:] }
        guard let names = raw as? [String:String], Set(names.values).count == names.count else {
            throw ToolArgumentError(path:"$.resourceBindings",issue:"Map each distinct resource handle to one local name as {name:handle}.")
        }
        var resolved = [String:BoundResource]()
        for (name,handle) in names {
            guard !name.isEmpty, name.utf8.count <= 64, name != "__proto__",
                  let file = local[handle] ?? materials.first(where:{ $0.handle == handle && $0.uses.contains(use) })?.resource else {
                throw ToolArgumentError(path:"$.resourceBindings",issue:"Use local names of 1–64 bytes and exact resource handles from this request.")
            }
            resolved[name] = file
        }
        return resolved
    }

    struct Calculation {
        let id = UUID().uuidString
        let result: [String: Any]
        let sourceValues: [String]?
        let sourceNotes: String
        // Only a run_code output from the current instruction may directly seed a UI.
        var runCodeRevision: Int?
    }
    private var calculations: [Calculation] = []
    private var remainingBytes = 12 * (524_288 + 131_072)
    private mutating func reserve(_ value: Any) throws {
        let bytes = try JSONSerialization.data(withJSONObject:value,options:[.withoutEscapingSlashes]).count
        guard bytes <= remainingBytes else {
            throw ToolArgumentError(path:"$.bindings",issue:"The request's observation storage is full. Earlier references remain usable. Reduce the new result or finish this part before continuing.")
        }
        remainingBytes -= bytes
    }

    mutating func retainCalculation(_ value: Calculation) throws {
        try reserve([value.id, value.result, value.sourceNotes, value.sourceValues ?? []] as [Any])
        calculations.append(value)
    }

    func calculation(_ id: String) -> Calculation? {
        calculations.first { $0.id == id }
    }

    static let runBindingSchema: [String: Any] = [
        "type": "array", "maxItems": 24,
        "description": "Use exact outputs from previous successful run_code or JSON run_python steps in this turn. Bind each run_id and a JSON pointer into its result (e.g. /state/total) to input[name]. Do not transcribe values.",
        "items": ["type": "object", "properties": [
            "name": ["type": "string"], "run_id": ["type": "string"], "pointer": ["type": "string"]
        ], "required": ["name", "run_id", "pointer"]]
    ]

    struct WorkerInput {
        var values: [String: Any]
        var sourceValues: [String]?
        var sourceNotes: String
        var requiredReads: [String]
    }

    func workerInput(_ arguments: [String: Any]) throws -> WorkerInput {
        var values = try inputs(arguments)
        let bindings = arguments["bindings"] as? [[String: String]] ?? []
        var evidence = Set(bindings.compactMap { $0["name"].flatMap { APIDataSpec.scalar(values[$0]) } })
        var observed = !bindings.isEmpty
        var notes = Set([sourceNotes(for: bindings)])
        let references = arguments["runBindings"] as? [[String: String]] ?? []
        for (i, binding) in references.enumerated() {
            let path = "$.runBindings[\(i)]"
            guard let name = binding["name"], !name.isEmpty, name.utf8.count <= 64,
                  name != "files", values[name] == nil else {
                throw ToolArgumentError(path: path + ".name", issue: "Choose a unique input distinct from files, bindings and literal inputs.")
            }
            guard let id = binding["run_id"], let receipt = calculation(id) else {
                throw ToolArgumentError(path: path + ".run_id", issue: "Use a retained successful calculation from the current request.")
            }
            guard let pointer = binding["pointer"], pointer.utf8.count <= 512,
                  let value = APIDataSpec.value(pointer, in: receipt.result), !(value is NSNull) else {
                throw ToolArgumentError(path: path + ".pointer", issue: "Choose an existing field relative to the returned result.")
            }
            values[name] = value
            if let originals = receipt.sourceValues {
                observed = true
                evidence.formUnion(originals)
                notes.formUnion(receipt.sourceNotes.components(separatedBy: " / "))
            }
        }
        if !references.isEmpty, try JSONSerialization.data(withJSONObject: values).count > 128 * 1024 {
            throw ToolArgumentError(path: "$.runBindings", issue: "Select smaller fields from earlier calculations.")
        }
        return WorkerInput(values: values, sourceValues: observed ? evidence.sorted() : nil,
                           sourceNotes: notes.filter { !$0.isEmpty }.sorted().joined(separator: " / "),
                           requiredReads: references.compactMap { $0["name"] })
    }

    private var samples: [(id: String, sample: APIDataService.Sample)] = []
    private let namespace = String(UUID().uuidString.prefix(8))
    private var sequence = 0

    mutating func retain(_ sample: APIDataService.Sample) throws -> String {
        if let last = samples.last, last.sample.url == sample.url, last.sample.checked == sample.checked { return last.id }
        try reserve([sample.url,sample.response,sample.htmlSections ?? [],sample.links ?? []] as [Any])
        sequence += 1
        let id = namespace + "-" + String(sequence)
        samples.append((id, sample))
        return id
    }

    func sourceNotes(for bindings: [[String: String]]) -> String {
        let references = Set(bindings.compactMap { $0["observation"] })
        let notes = samples.compactMap { entry -> String? in
            guard references.contains(entry.id) || references.contains(entry.sample.url),
                let host = URL(string: entry.sample.url)?.host else { return nil }
            return host + ", " + entry.sample.checked.formatted(date: .abbreviated, time: .shortened)
        }
        return Set(notes).sorted().joined(separator: " / ")
    }

    func references(_ rows: [[String:String]]) throws -> [DocumentReference] {
        try rows.map { row in
            guard let handle = row["observation"], let opened = sample(handle) else {
                throw ToolArgumentError(path:"$.references",issue:"Use the handle of a document opened in this request")
            }
            var excerpt = row["excerpt"]
            if let handle=row["passage"] {
                let pieces=handle.split(separator:"+",omittingEmptySubsequences:false)
                guard pieces.count==2, let offset=Int(pieces[0]), let length=Int(pieces[1]),
                      offset>=0, length>0, length<=640, let text=(opened.response as? [String:String])?["text"],
                      offset<=text.count-length else {
                    throw ToolArgumentError(path:"$.references.passage",issue:"Use a slice of the same opened source.")
                }
                let slice=String(text.dropFirst(offset).prefix(length))
                if let excerpt, !slice.contains(excerpt) { throw ToolArgumentError(path:"$.references.excerpt",issue:"Quotation not present in this passage.") }
                if excerpt==nil { excerpt=slice }
            }
            let id=samples.last(where:{$0.id==handle || $0.sample.url==handle})?.id
            return try DocumentReference(sample:opened,excerpt:excerpt,observationID:id)
        }
    }

    func citedDocuments(in reply:String, declared:[[String:String]], authored:[String] = []) throws -> [DocumentReference] {
        var refs = try references(declared)
        let urls=AnswerLinks.destinations(reply)
        for url in urls {
            guard let fragment=url.fragment?.removingPercentEncoding,!fragment.isEmpty,
                  !fragment.contains(":~:"), !authored.contains(url.absoluteString),
                  let sample=samples.last(where:{ entry in URL(string:entry.sample.url).map(AnswerLinks.key)==AnswerLinks.key(url) })?.sample,
                  let sections=sample.htmlSections, sections.count<2048, !sections.contains(fragment) else { continue }
            throw ToolArgumentError(path:"$.references",issue:"This fragment does not identify a section in the opened document. Inspect its section IDs on the retained observation or use the original document URL without a fragment if the request permits it.")
        }
        let destinations = Set(urls.map(AnswerLinks.key))
        for entry in samples where entry.sample.isPublicDocument && (reply.contains(entry.sample.url) ||
            URL(string:entry.sample.url).map({ destinations.contains(AnswerLinks.key($0)) }) == true)
            && !refs.contains(where:{ $0.url == entry.sample.url }) {
            refs.append(try DocumentReference(sample:entry.sample,excerpt:nil,observationID:entry.id))
        }
        guard AnswerLinks.missing(in:reply,authored:authored,observed:refs.map(\.url)).isEmpty else {
            throw ToolArgumentError(path:"$.references",issue:"A proposed source link has no opened document. Read the material, inspect whether it is the intended source and cite its observed URL. For an authored example or formatting-only link, identify it as authoredLinks instead.")
        }
        return refs
    }

    var index: [[String: Any]] {
        let sources: [[String: Any]] = samples.suffix(12).map { entry in
            ["observation": entry.id, "url": String(entry.sample.url.prefix(512)),
             "document": entry.sample.isPublicDocument, "checked": entry.sample.checked.timeIntervalSince1970]
        }
        let runs: [[String: Any]] = calculations.suffix(12).map {
            ["run_id": $0.id, "resultPreview": String(JSONText.encode($0.result).prefix(512))]
        }
        return sources + runs + materials.suffix(24).map(\.metadata)
    }

    var hasBindings: Bool { !samples.isEmpty || !calculations.isEmpty || !materials.isEmpty }
    var hasSamples: Bool { !samples.isEmpty }
    func sample(_ reference: String) -> APIDataService.Sample? {
        samples.last(where: { $0.id == reference || $0.sample.url == reference })?.sample
    }
    var hasSeveralSources: Bool { Set(samples.map { $0.sample.url }).count > 1 }

    static let bindingSchema: [String: Any] = [
        "type": "array", "maxItems": 24,
        "description": "Bind actual values obtained by inspect_api into named worker inputs. Use the observation handle (or its observed URL for the latest sample) and a JSON pointer relative to the source JSON. Code reads input[name].",
        "items": ["type": "object", "properties": [
            "name": ["type": "string"], "observation": ["type": "string"], "pointer": ["type": "string"]
        ], "required": ["name", "observation", "pointer"]]
    ]

    func inputs(_ arguments: [String: Any]) throws -> [String: Any] {
        var values = arguments["input"] as? [String: Any] ?? [:]
        guard let bindings = arguments["bindings"] as? [[String: String]], !bindings.isEmpty else { return values }
        for (i, binding) in bindings.enumerated() {
            let path = "$.bindings[\(i)]"
            guard let name = binding["name"], !name.isEmpty, name.utf8.count <= 64, values[name] == nil else {
                throw ToolArgumentError(path: path + ".name", issue: "give each binding a unique input name distinct from literal inputs")
            }
            let reference = binding["observation"]
            guard let sample = samples.last(where: { $0.id == reference || $0.sample.url == reference })?.sample else {
                throw ToolArgumentError(path: path + ".observation", issue: "use an observation handle returned in this request, or inspect the source again")
            }
            guard let pointer = binding["pointer"], pointer.utf8.count <= 512 else {
                throw ToolArgumentError(path: path + ".pointer", issue: "use a JSON pointer relative to the source response")
            }
            var resolved = APIDataSpec.value(pointer, in: sample.response)
            if resolved == nil, pointer.hasPrefix("/data/") {
                resolved = APIDataSpec.value(String(pointer.dropFirst(5)), in: sample.response)
            }
            if resolved == nil { resolved = (sample.response as? [String: Any])?[pointer] }
            guard let value = resolved, !(value is NSNull) else {
                let keys = (sample.response as? [String: Any]).map { $0.keys.sorted().prefix(100).joined(separator: ", ") } ?? "[array]"
                throw ToolArgumentError(path: path + ".pointer", issue: "no value at that path in this source. Root fields: " + String(keys.prefix(1800)))
            }
            values[name] = value
        }
        guard try JSONSerialization.data(withJSONObject: values).count <= 128 * 1024 else {
            throw ToolArgumentError(path: "$.input", issue: "select smaller fields or narrow the source window before calculating")
        }
        return values
    }
}
