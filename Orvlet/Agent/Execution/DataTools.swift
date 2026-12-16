import Foundation
import WebKit

@MainActor
extension AgentController {
    var comparisonCandidates: [SideTask] {
        guard let plan = requestIntent.placement, plan.layout == .together else { return [] }
        return model.visibleTasks.filter { task in
            task.id != activeTaskID && task.terminalLabel == nil && task.kind != .result
                && (RequestRun.current?.initialCandidates.contains(task.id) ?? true)
                && (plan.context.isEmpty || plan.context.contains(task.id))
        }
    }

    private func readBatch(_ urls:[String], raw:Bool, offset:Int) async -> [Result<PublicDataClient.Window,Error>] {
        typealias Read = Result<PublicDataClient.Window,Error>
        return await withTaskGroup(of:(Int,Read).self) { group in
            var results = [Read](repeating:.failure(CancellationError()),count:urls.count)
            for (index,address) in urls.enumerated() {
                if offset == 0, let window = observations.response(address,raw:raw) {
                    results[index] = .success(window)
                    continue
                }
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let url = try PublicDataClient.url(address)
                        #if DEBUG
                        if let response = try await AgentContinuityCheck.publicFixture?(url) {
                            try PublicDataClient.validateResponse(response.response)
                            let limit = PublicDataClient.readLimit(response.response,raw:raw)
                            guard response.data.count <= limit else { throw PublicDataClient.tooLarge(limit) }
                            return (index,.success(response))
                        }
                        #endif
                        let window = try await PublicDataClient.window(url,
                            accept:raw ? "*/*" : "text/html, application/pdf, text/plain, */*;q=0.8",
                            limit:PublicDataClient.documentLimit,redirects:3,partialText:!raw,offset:offset,retainingFiles:true)
                        return (index,.success(window))
                    } catch { return (index,.failure(error)) }
                }
            }
            for await (index,result) in group { results[index] = result }
            return results
        }
    }

    private func requireAvailableSource(_ url: String) throws {
        if recovery.sourceUnavailable(url) {
            throw AppError.message("This data endpoint already failed in this request. Keep the verified alternative response and use another source recipe; loading a saved method does not make this endpoint available.")
        }
    }

    private static func dataRecipe(_ object: [String: Any], language: String) throws -> (spec: APIDataSpec, omitted: Int) {
        var source = object
        let raw = source.removeValue(forKey: "visuals")
        let decoder = JSONDecoder()
        var spec = try decoder.decode(APIDataSpec.self, from: JSONSerialization.data(withJSONObject: source))
        spec.interfaceLanguage = language
        let proposal = CardVisual.decodeProposals(raw)
        spec.visuals = raw == nil ? nil : proposal.blocks
        spec = try spec.validated()
        return (spec, proposal.count - (spec.visuals?.count ?? 0))
    }

    func executeDataTool(_ name: String, _ input: [String: Any], revision: Int, recipeID: UUID? = nil) async throws -> [String: Any] {
        switch name {
        case "http_request": return try await exchangeAPI(input,revision:revision)
        case "search_public":
            guard recovery.remainingExploration > 0 else { throw ExplorationLimit() }
            guard let query = input["query"] as? String else { throw PipelineFailure.interpretation }
            guard input["offset"] == nil else { throw ToolArgumentError(path:"$.offset",issue:"This search returns one batch. Offset is unsupported.") }
            let results = try await SearchService.search(query,images:input["kind"] as? String == "images",provider:input["provider"] as? String,defaults:model.preferences)
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            ToolExecutionScope.current?.observe(results)
            return ["results":results,"total":results.count,"status":results.isEmpty ? "no_results":"leads","untrusted":true]
        case "read_public":
            let offset = max(0,input["offset"] as? Int ?? 0)
            func display(_ handle:String, _ sample:APIDataService.Sample) -> [String:Any] {
                let text = (sample.response as? [String:String])?["text"] ?? ""
                var at=offset
                var value:[String:Any]=["observation":handle,"url":sample.url,"length":text.count,"coverage":(sample.response as? [String:String])?["coverage"] ?? "one observed response"]
                if let needle=input["find"] as? String,!needle.isEmpty {
                    if let match=text.dropFirst(min(offset,text.count)).range(of:needle,options:[.caseInsensitive,.diacriticInsensitive]) {
                        let pos=text.distance(from:text.startIndex,to:match.lowerBound)
                        at=max(0,pos-120); value["matchedOffset"]=pos
                    } else { value["matchedOffset"]=NSNull() }
                }
                if let sections=sample.htmlSections {
                    let needle=input["section"] as? String ?? ""
                    value["documentAnchors"]=Array(sections.lazy.filter { needle.isEmpty || $0.localizedCaseInsensitiveContains(needle) }.prefix(40))
                }
                if let links = sample.links, !links.isEmpty {
                    let start = max(0,input["linkOffset"] as? Int ?? 0)
                    value["unverifiedLinks"] = Array(links.dropFirst(min(start,links.count)).prefix(8))
                    value["retainedLinkCount"] = links.count
                }
                value["offset"]=at;value["passages"]=DocumentReference.passages(text,offset:at)
                let passages = value["passages"] as? [[String:String]] ?? []
                let anchors = value["documentAnchors"] as? [String] ?? []
                let facts = passages.map { ["url":sample.url, "text":$0["text"] ?? ""] }
                ToolExecutionScope.current?.observe(facts + anchors.map { ["url":sample.url,"anchor":$0] })
                return value
            }
            if let handle = input["observation"] as? String, let sample = observations.sample(handle), sample.isPublicDocument {
                return display(handle,sample)
            }
            guard recovery.remainingExploration > 0 else { throw ExplorationLimit() }
            guard let urls = input["urls"] as? [String], (1...16).contains(urls.count) else {
                throw ToolArgumentError(path:"$.urls",issue:"Provide one to sixteen public URLs, or a previously opened document handle")
            }
            let rawBytes = input["raw"] as? Bool == true
            let start = input["byteOffset"] as? Int ?? 0
            guard !rawBytes || start == 0 else { throw ToolArgumentError(path:"$.byteOffset",issue:"Resources require a complete response.") }
            var values = [[String:Any]](), mistakes=[SourceReadFailure.Failure]()
            // A batch asks for the same representation of every URL. A fragment,
            // default HTTPS port or hostname spelling cannot require another GET.
            var seen = Set<String>()
            let unique = urls.filter { raw in
                guard (try? PublicDataClient.url(raw)) != nil else {
                    values.append(["rejected":true,"error":"Use a public HTTPS address without credentials. No request sent."])
                    return false
                }
                guard !recovery.readUnavailable(raw,input) else {
                    values.append(["url":raw,"error":"Already unavailable. No request sent."])
                    return false
                }
                return seen.insert(SourceReadFailure.route(raw)).inserted
            }
            guard !unique.isEmpty else {
                throw ToolArgumentError(path:"$.urls",issue:"No new permitted public address. No request was sent.")
            }
            let width = PublicDataClient.batchWidth
            for base in stride(from:0,to:unique.count,by:width) {
                try Task.checkCancellation()
                let batch = Array(unique[base..<min(base+width,unique.count)])
                let results = await readBatch(batch,raw:rawBytes,offset:start)
                try Task.checkCancellation()
                guard revision == steeringRevision else { throw CancellationError() }
                for (raw,result) in zip(batch,results) {
                    var received = false
                    do {
                        let window = try result.get()
                        guard !window.data.isEmpty else { throw PublicDataRequestIssue(reason:"The source returned no bytes.") }
                        received = true
                        if start == 0 { observations.remember(window,address:raw) }
                        let type = window.response.mimeType
                        if rawBytes || (!["text/html","text/plain","application/pdf"].contains(type ?? "") && !window.data.starts(with:Data("%PDF-".utf8))) {
                            guard !window.partial, (window.response as? HTTPURLResponse)?.statusCode != 206,
                                  let url = window.response.url else { throw PublicDataRequestIssue(reason:"Incomplete file response. No resource was retained.") }
                            let material = try BoundResource(data:window.data,mime:type)
                            var item = try observations.retainPublicFile(material,source:url.absoluteString)
                            #if DEBUG
                            GoalRoundCheck.recordResource?(url,material)
                            #endif
                            item["url"] = url.absoluteString
                            ToolExecutionScope.current?.observe([["sha256":item["sha256"] as? String ?? material.digest]])
                            values.append(item)
                            continue
                        }
                        let page = try PublicDocuments.parse(window,byteOffset:start)
                        #if DEBUG
                        GoalRoundCheck.recordDocument?(page.url,page.text)
                        #endif
                        let sample = APIDataService.Sample(url:page.url.absoluteString,checked:Date(),
                            response:["url":page.url.absoluteString,"text":page.text,"coverage":page.coverage],isPublicDocument:true,htmlSections:page.sections,links:page.links)
                        values.append(display(try observations.retain(sample), sample))
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        try Task.checkCancellation()
                        guard revision == steeringRevision else { throw CancellationError() }
                        #if DEBUG
                        if let url = try? PublicDataClient.url(raw) { GoalRoundCheck.recordReadFailure?(url,error) }
                        #endif
                        let scoped = received || (error as? PublicDataRequestIssue)?.representationOnly == true
                        mistakes.append(.init(url:raw,category:Diagnostics.category(error),detail:error.localizedDescription,
                            representation:scoped ? RequestRecovery.representation(input) : nil))
                        values.append(["url":raw,"category":Diagnostics.category(error),"error":error.localizedDescription])
                        var event = ["stage":"unavailable","category":Diagnostics.category(error)]
                        event["reasonCode"] = (error as? PublicDataClient.AddressFailure)?.rawValue
                        Diagnostics.record("source_read",event)
                    }
                }
            }
            if mistakes.count == unique.count, let first = mistakes.first {
                throw SourceReadFailure(url:first.url,reason:"No usable read-back. Inspect the individual source failures and choose another source or representation.",failures:mistakes)
            }
            freshSourceLoaded = true
            recovery.sourceSucceeded(partialFailures:mistakes)
            return ["documents":values]
        case "inspect_results":
            if input["objectsFor"] != nil { return try await inspectCardObjects(input) }
            return inspectResults(input)
        case "present_results": return try await presentResults(input)
        case "operate_result": return try await operateResult(input)
        case "build_data_tool":
            guard let reference = input["source"] as? String, let sample = observations.sample(reference) else {
                throw ToolArgumentError(path:"$.source",issue:"inspect the source first and use its observation handle")
            }
            sourceEvidence = sample
            let spec = try DataToolPlan.compile(input, sample:sample)
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as! [String:Any]
            do {
                return try await executeDataTool("query_api", ["title":input["title"] ?? "", "source":object], revision:revision)
            } catch let issue as ToolArgumentError where issue.path == "$.source.calculation" {
                let regex = try NSRegularExpression(pattern:#"results\[([0-9]+)\]\.expression"#)
                let match = regex.firstMatch(in:issue.issue, range:NSRange(issue.issue.startIndex...,in:issue.issue))
                let path = match.flatMap { Range($0.range,in:issue.issue) }.map { "$." + issue.issue[$0] } ?? "$.results"
                throw ToolArgumentError(path:path,issue:issue.issue)
            }
        case "inspect_api":
            guard let url = input["url"] as? String else { throw AppError.message("Provide a public JSON API URL.") }
            try requireAvailableSource(url)
            let sample = try await model.apiData.sample(url: url, previous: sourceEvidence)
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            recovery.sourceSucceeded()
            sourceEvidence = sample
            var result: [String: Any] = ["observation": try observations.retain(sample), "source": url,
                "retrievedAt": ISO8601DateFormatter().string(from: sample.checked), "data": sample.preview]
            result["next"] = "Use the observation in further work, answer the human in the conversation, or build an interface if the goal calls for one."
            if observations.hasSeveralSources {
                result["otherObservations"] = "Earlier observations remain available. Their count does not prescribe the interface: a parameterized tool may select one object at a time; a combined calculation must bind all contributing measurements."
            }
            return result
        case "show_readings":
            guard let title = input["title"] as? String, let rows = input["rows"] as? [[String: String]],
                (2...6).contains(rows.count) else { throw ToolArgumentError(path: "$.rows", issue: "supply two to six named readings") }
            var state: [String: String] = [:]
            var outputs: [TaskForm.Output] = []
            var actions: [TaskSurfaceAction] = []
            func appendRow(key: String, label: String, page: String?) {
                var row = TaskForm.Output(key: key, label: String(label.prefix(80)))
                if let page, let url = try? PublicDataClient.url(page) {
                    let id = "open" + key
                    actions.append(.init(id: id, kind: .openRecord, operation: url.absoluteString))
                    row.sourceAction = id
                }
                outputs.append(row)
            }
            var selected = Set<UUID>()
            for (index, row) in rows.enumerated() {
                let key = "reading" + String(index)
                if let handle = row["card"] {
                    guard let task = comparisonCandidates.first(where: { $0.id.uuidString == handle }),
                        selected.insert(task.id).inserted, task.dataIssue == nil,
                        let spec = task.taskSurface?.apiData, let card = spec.card,
                        let primary = spec.displayRows.first(where: { $0.key == card.primaryKey }),
                        let value = task.state[primary.key], !value.isEmpty else {
                        throw ToolArgumentError(path: "$.rows", issue: "select distinct available reading cards or inspect the requested sources")
                    }
                    let unit = (card.unitKey ?? primary.unitKey).flatMap { task.state[$0] } ?? primary.unit ?? ""
                    state[key] = value + (unit.isEmpty || value.hasSuffix(unit) ? "" : " " + unit)
                    let subject = card.displayNameKey.flatMap { task.state[$0] } ?? card.subject ?? task.title
                    appendRow(key: key, label: subject, page: spec.recordPagePointer == nil ? nil : task.state["recordPageURL"])
                    continue
                }
                guard let subject = row["subject"], let observation = row["observation"],
                    let identity = row["identityPointer"], let expected = row["expectedIdentity"], !expected.isEmpty,
                    let pointer = row["valuePointer"], pointer != identity else {
                    throw ToolArgumentError(path: "$.rows", issue: "bind the identity and reading separately")
                }
                func read(_ pointer: String) throws -> String {
                    let values = try observations.inputs(["bindings": [["name": "v", "observation": observation, "pointer": pointer]]])
                    guard let raw = values["v"], let value = APIDataSpec.scalar(raw), !value.isEmpty else {
                        throw ToolArgumentError(path: "$.rows", issue: "use a reported scalar from the observed record")
                    }
                    return value
                }
                guard try read(identity).caseInsensitiveCompare(expected) == .orderedSame else {
                    throw ToolArgumentError(path: "$.rows", issue: "source record does not match the requested subject")
                }
                let unit = try row["unitPointer"].map(read) ?? row["unit"] ?? ""
                state[key] = try read(pointer) + (unit.isEmpty ? "" : " " + unit)
                appendRow(key: key, label: subject, page: row["recordPagePointer"].flatMap { try? read($0) })
            }
            let first = outputs[0]
            var subject = first.label
            var primary = first.key
            if outputs.count == 2 {
                let labels = outputs.map(\.label).joined(separator: " / ")
                let readings = outputs.compactMap { state[$0.key] }.joined(separator: " / ")
                if (labels as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9, weight: .medium)]).width <= 80,
                    (readings as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width <= 80 {
                    subject = labels
                    primary = "glance"
                    state[primary] = readings
                }
            }
            let form = TaskForm(inputs: [], outputs: outputs, buttons: [], compactSubject: String(subject.prefix(40)), compactKey: primary)
            let surface = TaskSurface(title: title, markup: try form.markup(), fields: [], actions: actions, state: state)
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            try await checkSurface(surface)
            let committed = try model.commitTaskSurface(surface, id: activeTaskID, ticket: interfaceTicket)
            freshSourceLoaded = true
            taskSurfaceReady = true
            try verifyProject(committed, title)
            return ["verified": true, "state": state]
        case "read_value":
            guard input["valuePointer"] as? String != input["identityPointer"] as? String else {
                throw ToolArgumentError(path: "$.valuePointer", issue: "bind the requested measurement separately from the source identity")
            }
            guard let url = input["url"] as? String, let subject = input["subject"] as? String,
                let label = input["valueLabel"] as? String, let pointer = input["valuePointer"] as? String,
                let identity = input["identityPointer"] as? String, let expected = input["expectedIdentity"] as? String,
                !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ToolArgumentError(path: "$.expectedIdentity", issue: "provide the identity expected from the requested source record") }
            var value = ["key": "reading", "label": label, "pointer": pointer]
            value["unit"] = input["unit"] as? String
            var fields = [value, ["key": "entity", "label": subject, "pointer": identity]]
            var card: [String: Any] = ["kind": "reading", "primaryKey": "reading", "subject": subject, "detailKeys": []]
            if let name = input["displayNamePointer"] as? String, !name.isEmpty,
                name != pointer, name != identity, name != input["unitPointer"] as? String {
                fields.append(["key": "displayName", "label": subject, "pointer": name])
                card["displayNameKey"] = "displayName"
                card.removeValue(forKey: "subject")
            }
            if let unit = input["unitPointer"] as? String {
                fields.append(["key": "readingUnit", "label": label, "pointer": unit])
                card["unitKey"] = "readingUnit"
            }
            var expectations = ["entity": expected]
            for (i, extra) in (input["qualifiers"] as? [[String: String]] ?? []).enumerated() {
                guard let pointer = extra["pointer"], let expected = extra["expected"] else { continue }
                let key = "qualifier" + String(i)
                fields.append(["key": key, "label": expected, "pointer": pointer])
                expectations[key] = expected
            }
            var source: [String: Any] = ["url": url, "fields": fields, "card": card, "expectations": expectations]
            for key in ["recordPagePointer", "updatedAtPointer", "updatedAtFormat", "refreshSeconds", "reminder"] { source[key] = input[key] }
            let proofs = requestIntent.requirements.enumerated().compactMap { index, requirement -> [String: Any]? in
                guard let field = fields.first(where: { field in
                    guard let key = field["key"], let identity = expectations[key] else { return false }
                    return requirement.anyOf.contains { OutcomeEvidence.matches(identity, expected: $0) }
                }), let key = field["key"] else { return nil }
                return ["requirement": index, "fieldKey": key]
            }
            return try await executeDataTool("query_api", ["title": subject, "source": source, "outcomeEvidence": proofs], revision: revision)
        case "query_api":
            guard nativeRequestActive, requestIntent.behavior != .advancing,
                let title = input["title"] as? String, !title.isEmpty,
                let object = input["source"] as? [String: Any]
            else {
                throw AppError.message(
                    "Supply a title and source recipe for a data reading."
                )
            }
            var spec: APIDataSpec
            let omitted: Int
            do {
                var recipe = object
                if let id = focusedEditID, let existing = model.sideTasks.first(where: { $0.id == id })?.taskSurface?.apiData {
                    let encoded = try JSONEncoder().encode(existing)
                    let defaults = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] ?? [:]
                    recipe.merge(defaults) { requested, _ in requested }
                }
                (spec, omitted) = try Self.dataRecipe(recipe, language: model.settings.preferredInterfaceLanguage)
            } catch {
                if let decoding = ToolArgumentError.decoding(error) {
                    throw ToolArgumentError(path: "$.source" + decoding.path.dropFirst(), issue: decoding.issue)
                }
                throw (error as? ToolArgumentError) ?? ToolArgumentError(path: "$.source", issue: error.localizedDescription)
            }
            if requestIntent.behavior == .live && spec.refreshSeconds == nil {
                spec.refreshSeconds = requestIntent.updateIntervalSeconds ?? 60
                spec = try spec.validated()
            }
            if Diagnostics.file != nil { Diagnostics.record("api_recipe", ["source": object]) }
            let retainedSurface = model.sideTasks.first(where: {
                $0.id == activeTaskID && $0.taskSurface?.apiData != nil
            })?.taskSurface
            let resetLayout = input["resetLayout"] as? Bool == true
            guard !resetLayout || input["markup"] == nil else {
                throw ToolArgumentError(path:"$.resetLayout",issue:"Choose a new layout or reset the old one, not both.")
            }
            spec.customLayout = nil
            let destination = resolvedResultView
            let initialView = destination.flatMap(model.work.view)
            let initialItem = initialView.flatMap { model.work.artifact($0.selected) }
            try requireAvailableSource(try spec.requestURL().absoluteString)
            let scopedArtifact = focusedEditID.flatMap { model.work.view($0)?.selected }.flatMap(model.work.artifact)
            let reading: APIDataService.Reading
            if let artifact = scopedArtifact, artifact.source == (try spec.requestURL().absoluteString),
                let data = artifact.evidence, let json = try? JSONSerialization.jsonObject(with: data),
                sourceEvidence == nil, !requestIntent.requiresFreshData, spec.maxAgeSeconds == nil {
                let sample = APIDataService.Sample(url: try spec.requestURL().absoluteString, checked: artifact.checked, response: json)
                reading = try await model.apiData.read(spec, from: sample)
                sourceEvidence = sample
            } else {
                reading = try await model.apiData.acquire(spec, previous: sourceEvidence) { self.sourceEvidence = $0 }
            }
            recovery.sourceSucceeded()
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            if let url = reading.state["sourceRequest"], let checked = sourceEvidence?.checked { model.siteMemory.successfulAPI(url, checked: checked) }
            let state = reading.state
            let proofs = input["outcomeEvidence"] as? [[String: Any]] ?? []
            for (index, requirement) in requestIntent.requirements.enumerated() {
                let inputControls = spec.inputControls.filter { control in
                    if let key = requirement.inputKey { return control.key == key }
                    return [control.key, control.label].contains {
                        $0.caseInsensitiveCompare(requirement.label) == .orderedSame
                    }
                }
                if inputControls.count == 1, let key = inputControls.first?.key, let value = spec.inputs?[key],
                    requirement.anyOf.contains(where: { OutcomeEvidence.matches(value, expected: $0) }),
                    !spec.url.contains("{" + key + "}") || (spec.expectations ?? [:]).values.contains("{" + key + "}")
                {
                    continue
                }
                if let sample = sourceEvidence {
                    let keys = spec.fields.flatMap { field -> [String] in
                        guard let pointer = try? spec.expandedPointer(field.pointer) else { return [] }
                        return APIDataSpec.reportedKeys(pointer, in: sample.response)
                    }
                    if keys.contains(where: { key in requirement.anyOf.contains { OutcomeEvidence.matches(key, expected:$0) } }) {
                        continue
                    }
                }
                let matches = spec.fields.filter { field in
                    state[field.key].map { value in
                        requirement.anyOf.contains { OutcomeEvidence.matches(value, expected: $0) }
                    } ?? false
                }
                let declared = proofs.first { $0["requirement"] as? Int == index }?["fieldKey"] as? String
                let matchingValues = Set(
                    matches.compactMap { field in
                        state[field.key]?.trimmingCharacters(in: .whitespacesAndNewlines).folding(
                            options: [.caseInsensitive, .diacriticInsensitive],
                            locale: Locale(identifier: "en_US_POSIX"))
                    })
                guard matches.contains(where: { $0.key == declared }) || matchingValues.count == 1 else {
                    if let repair = reading.bindingError(
                        label: requirement.label,
                        excluding: spec.fields.map(\.pointer),
                        matching: { value in
                            requirement.anyOf.contains { OutcomeEvidence.matches(value, expected: $0) }
                        })
                    {
                        throw repair
                    }
                    let observed = spec.fields.map { $0.key + "=" + String((state[$0.key] ?? "").prefix(120)) }.joined(
                        separator: ", ")
                    throw AppError.message(
                        "Source identity mismatch for " + requirement.label + ". Expected one of "
                            + JSONText.encode(requirement.anyOf) + "; actual source fields: " + observed
                            + ". Bind a matching source field; do not rebuild the interface or substitute generated labels."
                    )
                }
            }
            let markup = try input["markup"].map { raw in
                try JSONDecoder().decode(CardMarkup.self, from: JSONSerialization.data(withJSONObject: raw))
            }
            let retained = !resetLayout && retainedSurface?.apiData?.customLayout == true ? retainedSurface?.markup : nil
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            let conversational = requestedDelivery == .answer && focusedEditID == nil && requestIntent.behavior == .snapshot
            let intermediate = RequestRun.current != nil && (conversational || (recipeID != nil && input["complete"] as? Bool == false))
            if !intermediate, let viewID = focusedEditID {
                guard omitted == 0, let original = scopedArtifact, let sample = sourceEvidence else {
                    throw ToolArgumentError(path: "$.source", issue: "Keep this card's source and bind every requested component.")
                }
                let priorDesign = model.work.design(original.id)
                let prior = model.work.view(viewID)?.markup ?? (priorDesign?.preset == nil ? priorDesign?.markup : nil)
                let layout = markup ?? (resetLayout ? nil : prior)
                if layout != nil, markup == nil, (spec.visuals ?? []) != (original.definition.apiData?.visuals ?? []) {
                    throw ToolArgumentError(path:"$.markup",issue:"The proposed series changed. Bind them in the existing custom layout or explicitly reset the layout.")
                }
                let surface = try spec.surface(title: original.title, state: state, proposed: layout)
                try await checkSurface(surface)
                return try commitScopedDataEdit(spec, surface: surface, state: state, sample: sample, original: original, viewID: viewID)
            }
            retainedSnapshot = nil
            retainedReading = spec.readingSummary(title: title, state: state)
            if let run = RequestRun.current {
                let replacement = intermediate || initialItem?.native != nil ? nil : initialItem?.id
                let prior = replacement.flatMap(model.work.design)
                let proposed = markup ?? (resetLayout ? nil : (prior?.preset == nil ? prior?.markup : nil))
                if proposed != nil { spec.customLayout = true }
                if proposed != nil || !intermediate && (replacement != nil || recipeID != nil || omitted > 0) {
                    try await checkSurface(try spec.surface(title: title, state: state, proposed: proposed))
                }
                try Task.checkCancellation()
                guard revision == steeringRevision else { return ["superseded":true] }
                if !intermediate {
                    let current = destination.flatMap(model.work.view)
                    guard destination == resolvedResultView, current?.selected == initialView?.selected,
                          current?.closed == initialView?.closed, current?.markup == initialView?.markup,
                          current.flatMap({ model.work.artifact($0.selected)?.revision }) == initialItem?.revision
                    else { throw PipelineFailure.targetUnavailable }
                }
                let id = try model.retainWorkResult(title: title, values: state, spec: spec, markup: proposed, replacing: replacement, sample: sourceEvidence, intermediate: intermediate)
                freshSourceLoaded = true
                if conversational {
                    replyKind = .information
                    verifyAnswer(spec.readingSummary(title:title,state:state))
                    return ["verified":true,"result":id.uuidString,"values":state,"next":"Continue using these values, or finish(verified) if this reading answers the entire request."]
                }
                return ["verified":true, "result":id.uuidString, "title":title, "values":state,
                    "retainedResults":run.resultIDs.map { result in
                        ["id":result.uuidString, "title":model.work.artifact(result)?.title ?? ""]
                    }, "next":"Continue the goal if needed. Use present_results to select separate, together or select views; no new execution is required."]
            }
            let surface: TaskSurface
            do {
                let candidate = try spec.surface(title: title, state: state, proposed: markup ?? retained)
                #if DEBUG
                if model.isLiveTest && CommandLine.arguments.contains("--reject-reading-layout") {
                    throw ToolArgumentError(path: "$.markup", issue: "Injected presentation failure after verification")
                }
                #endif
                surface = candidate
            } catch {
                guard markup == nil, retained == nil else { throw error }
                var plain = spec
                plain.visuals = nil
                plain.customLayout = nil
                surface = try plain.surface(title: title, state: state)
                Diagnostics.record("verified_reading_fallback", ["taskID": activeTaskID.uuidString])
            }
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            try await checkSurface(surface)
            retainedSnapshot = surface
            let previousRecord = retainedSurface.flatMap { old in old.apiData?.readingIdentity(old.state) }
            let committed = try model.commitTaskSurface(surface, id: activeTaskID, ticket: interfaceTicket)
            if let i = model.sideTasks.firstIndex(where: { $0.id == activeTaskID }) {
                if let previousRecord, let current = spec.readingIdentity(state), previousRecord != current {
                    let metric = spec.displayRows.first { $0.key == spec.card?.primaryKey }?.label
                    model.sideTasks[i].intent = [title, metric].compactMap { $0 }.joined(separator: " ")
                }
                model.sideTasks[i].dataUpdatedAt = sourceEvidence?.checked ?? Date()
                model.sideTasks[i].dataIssue = nil
                model.sideTasks[i].interfaceIssue = nil
                model.sideTasks[i].plan = nil
                model.sideTasks[i].sourceURL = try? spec.requestURL().absoluteString
            }
            model.commitTaskChanges()
            freshSourceLoaded = true
            taskSurfaceReady = true
            var summary = (surface.apiData ?? spec).readingSummary(title: title, state: surface.state)
            if omitted > 0 {
                Diagnostics.record("api_visuals_omitted", ["count": omitted])
                summary += "\n" + model.userText("读数已核实。部分图表的定义与数据列不匹配，已略过。", "Reading verified. Some visuals could not be matched to the data and were omitted.")
            }
            try verifyProject(committed, summary)
            return ["verified": true, "task_id": activeTaskID.uuidString, "state": AgentContext.displayState(state, source: spec)]
        default: throw AppError.message("Unsupported data tool.")
        }
    }

}

extension APIDataSpec {
    func readingIdentity(_ state: [String: String]) -> [String]? {
        guard (controls ?? []).isEmpty, (visuals ?? []).isEmpty, let url = try? requestURL() else { return nil }
        if let pointer = primarySourcePointer {
            return [url.absoluteString, pointer, (outputs ?? []).first?.unit ?? "",
                (outputs ?? []).first?.unitKey.flatMap { state[$0] } ?? ""]
        }
        guard calculation == nil, let key = card?.primaryKey,
            let primary = fields.first(where: { $0.key == key && $0.itemPointer == nil }),
            let expectations, !expectations.isEmpty else { return nil }
        var result = [url.absoluteString, primary.pointer, primary.unit ?? "",
                      card?.unitKey.flatMap { state[$0] } ?? ""]
        var identity: [String] = []
        for key in expectations.keys {
            guard let pointer = fields.first(where: { $0.key == key })?.pointer, let value = state[key] else { return nil }
            identity.append(pointer + "=" + value)
        }
        result.append(contentsOf: identity.sorted())
        return result
    }
}
