#if DEBUG
    import Foundation

    @MainActor
    enum TaskMemoryCheck {
        static func run() async throws -> [String] {
            var checks: [String] = []
            func require(_ success: Bool, _ name: String) throws {
                guard success else { throw AppError.message(name) }
                checks.append(name)
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("orvlet-task-memory-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let name = "orvlet.task-memory." + UUID().uuidString
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let db = root.appendingPathComponent("memory.sqlite3")
            let model = AppModel(defaults: defaults, memoryURL: db)
            guard model.memoryDB.isAvailable else { throw AppError.message("Could not open the temporary task memory SQLite database") }
            let owner = UUID(), other = UUID()
            let history = (0..<40).map { index -> ChatMessage in
                let text: String = switch index {
                case 0: "只看港股，金额用港币。"
                case 6: "密码 ORVLET_FAKE_CREDENTIAL"
                case 17: "金额改用美元。"
                default: "普通进度 \(index)"
                }
                return ChatMessage(taskID: owner, text: text, isUser: index.isMultiple(of: 2) || index == 17)
            }
            model.messages = Array(history.prefix(18))
            var endpoint = Endpoint(baseURL: "http://127.0.0.1:19244/api-wire/task-memory/v1", model: "fixture")
            endpoint.options.authentication = .none
            let connection = ModelConnection(endpoint: endpoint, keyAccount: "unused")
            let daily = AppModel(defaults: defaults, memoryURL: root.appendingPathComponent("daily.sqlite3"))
            let midnight = Calendar.current.startOfDay(for: Date())
            let yesterday = midnight.addingTimeInterval(-1)
            let legacy = UUID()
            let examples: [(TaskMemoryKind, String)] = [
                (.todo, "打开QQ"), (.todo, "打开打开QQ"), (.goal, "打开微信"), (.goal, "帮我加到日历"),
                (.goal, "倒计时1min"), (.goal, "看看苹果股价"), (.result, "Playback started."),
                (.goal, "Show the current weather"), (.result, "已开始播放"), (.result, "182.30 USD"), (.result, "0700.HK"),
                (.constraint, "以后股价都用港币显示"), (.decision, "决定采用第二版配色"),
                (.todo, "待办：等审稿意见回来后核对表格"), (.goal, "每周汇总港股行情"),
                (.result, "已导出到 weekly-summary.csv")
            ]
            let old = examples.map { kind, text in
                ChatMessage(date: yesterday, taskID: legacy, text: text, isUser: kind != .result, verifiedMemoryResult: kind == .result)
            }
            daily.messages = old
            var legacyLedger = TaskMemoryLedger()
            legacyLedger.processed = Set(old.map(\.id))
            legacyLedger.facts = zip(examples, old).map { item, message in
                TaskMemoryFact(topic: item.1, quote: item.1, kind: item.0, sources: [message.id], updated: yesterday)
            }
            _ = daily.memoryDB.write(legacyLedger, scope: "task", key: legacy.uuidString)
            let expected = Set(examples.suffix(5).map { $0.1 })
            let waiting = JSONText.encode(await daily.recalledTaskConversation(legacy, query: "接下来做什么", excluding: nil))
            try require(!waiting.contains("打开QQ") && !waiting.contains("决定采用第二版配色"),
                        "Unreviewed summaries cannot influence a request before the background model reviews their evidence")
            daily.taskMemoryCompressor = { batch, _ in
                try require(batch.map(\.id) == old.map(\.id), "The same background model reviews all safe legacy evidence in order")
                return zip(examples.suffix(5), old.suffix(5)).map { item, message in
                    TaskMemoryChange(operation: "set", kind: item.0, topic: item.1, source: message.id, quote: item.1)
                }
            }
            _ = try await daily.compactTaskMemory(legacy)
            let recalled = JSONText.encode(await daily.recalledTaskConversation(legacy, query: "接下来做什么", excluding: nil))
            try require(Set(daily.taskMemoryItems.map(\.title)) == expected && expected.allSatisfy { recalled.contains($0) }
                        && examples.dropLast(5).allSatisfy { !recalled.contains($0.1) },
                        "Saved memory and ordinary recall exclude old commands, lookups and receipts while keeping reusable facts")
            let legacyHistory = await daily.recalledTaskConversation(legacy, query: "最早打开QQ的原话", excluding: nil, includeOriginal: true)
            try require(daily.messages.count == old.count && daily.taskMemoryLedger(legacy).processed == legacyLedger.processed
                        && JSONText.encode(legacyHistory).contains("打开QQ"),
                        "Filtering preserves the original history, explicit lookup and compaction checkpoint")
            let oneOff = UUID()
            let commands = old.dropLast(5).map { message in
                var copy = message
                copy.taskID = oneOff
                return copy
            }
            daily.messages = commands
            var reviewed = Set<UUID>()
            daily.taskMemoryCompressor = { batch, _ in
                reviewed.formUnion(batch.map(\.id))
                return []
            }
            let skipped = try await daily.compactTaskMemory(oneOff)
            try require(skipped && reviewed == Set(commands.map(\.id)) && daily.taskMemoryLedger(oneOff).facts.isEmpty
                        && daily.taskMemoryLedger(oneOff).processed == Set(commands.map(\.id)),
                        "The summarizer reviews safe messages, including one-off commands, without a phrase filter")
            let mixed = ChatMessage(date: yesterday, taskID: oneOff, text: "看看苹果股价，以后股价都用港币显示", isUser: true)
            daily.messages.append(mixed)
            daily.taskMemoryCompressor = { _, _ in
                [TaskMemoryChange(operation: "set", kind: .constraint, topic: "币种", source: mixed.id, quote: "以后股价都用港币显示"),
                 TaskMemoryChange(operation: "set", kind: .constraint, topic: "报价单位", source: mixed.id, quote: "以后股价都用港币显示")]
            }
            _ = try await daily.compactTaskMemory(oneOff)
            try require(daily.taskMemoryLedger(oneOff).facts.map(\.quote) == ["以后股价都用港币显示"],
                        "The model-selected standing rule is deduplicated without reinterpreting the request")
            let short = UUID(), offline = UUID()
            let first = ChatMessage(date: yesterday, taskID: short, text: "只看港股，金额用港币。", isUser: true)
            let correction = ChatMessage(date: yesterday, taskID: short, text: "金额改用美元。", isUser: true)
            let today = ChatMessage(date: midnight, taskID: short, text: "今天继续", isUser: true)
            daily.messages = [first, correction,
                ChatMessage(date: yesterday, taskID: short, text: "密码 ORVLET_FAKE_CREDENTIAL", isUser: true),
                ChatMessage(date: yesterday, taskID: short, text: "Unverified suggestion", isUser: false),
                ChatMessage(date: yesterday, taskID: offline, text: "Weather only", isUser: true), today]
            var batches: [[UUID]] = []
            daily.taskMemoryCompressor = { messages, previous in
                batches.append(messages.map(\.id))
                if messages.first?.taskID == offline { throw URLError(.notConnectedToInternet) }
                return try await TaskMemory.summarize(messages, previous: previous, connection: connection)
            }
            daily.startDailyTaskMemory()
            await daily.dailyMemorySweep?.value
            try require(batches.count == 2 && batches.contains([first.id, correction.id])
                        && daily.taskMemoryLedger(short).processed.count == 4,
                        "Startup drains short prior-day tasks independently, excluding sensitive text, suggestions and local midnight")
            let compacted = JSONText.encode(await daily.recalledTaskConversation(short, query: "", excluding: nil))
            try require(compacted.contains("金额改用美元") && compacted.contains("今天继续") && !compacted.contains("港币")
                        && !compacted.contains("Unverified") && daily.messages.count == 6,
                        "Only the current constraint and today's turn travel in ordinary context without deleting history")
            let quoted = JSONText.encode(await daily.recalledTaskConversation(short, query: "最早要求用什么币种？", excluding: nil, includeOriginal: true))
            let offlineContext = await daily.recalledTaskConversation(offline, query: "", excluding: nil)
            try require(quoted.contains("金额用港币") && daily.taskMemoryLedger(offline).processed.isEmpty
                        && JSONText.encode(offlineContext).contains("Weather only"),
                        "Original wording stays searchable and an offline short task retains its fallback")
            daily.taskMemoryCompressor = { messages, _ in batches.append(messages.map(\.id)); return [] }
            daily.scheduleDailyTaskMemory()
            await daily.dailyMemorySweep?.value
            daily.scheduleDailyTaskMemory()
            await daily.dailyMemorySweep?.value
            try require(batches.count == 3 && daily.taskMemoryLedger(offline).processed.count == 1,
                        "Repeated sweeps retry the failed task once without resending successful batches")
            let backlog = (0..<4).map { ChatMessage(date:yesterday,taskID:UUID(),text:"Update record " + String($0),isUser:true) }
            daily.messages = backlog
            var limited = 0
            daily.taskMemoryCompressor = { _,_ in
                limited += 1
                throw ModelServiceFailure(status:429,detail:"Rate limited",retryAfter:true)
            }
            daily.scheduleDailyTaskMemory()
            await daily.dailyMemorySweep?.value
            try require(limited == 1 && backlog.allSatisfy { daily.taskMemoryLedger($0.taskID!).processed.isEmpty },
                        "A provider limit pauses the background sweep without discarding work")
            daily.taskMemoryCompressor = { _,_ in [] }
            daily.scheduleDailyTaskMemory()
            await daily.dailyMemorySweep?.value
            try require(backlog.allSatisfy { daily.taskMemoryLedger($0.taskID!).processed.contains($0.id) },
                        "A later sweep can finish the deferred tasks")
            daily.memoryDayObserver = nil
            defaults.removeObject(forKey: "conversation.v1")
            var requests = 0
            var fixtureError: Error?
            model.taskMemoryCompressor = { messages, existing in
                requests += 1
                do {
                    let changes = try await TaskMemory.summarize(messages, previous: existing, connection: connection)
                    var candidate = TaskMemoryLedger()
                    candidate.facts = existing
                    try TaskMemory.apply(changes, batch: messages, to: &candidate)
                    return changes
                }
                catch { fixtureError = error; throw error }
            }
            model.openTaskConversation(owner)
            await model.taskMemoryJobs[owner]?.job.value
            if let fixtureError { throw fixtureError }
            try require(model.taskMemoryLedger(owner).facts.contains { $0.quote == "金额用港币" },
                        "Initial background compaction preserves the original currency")
            model.messages += Array(history.dropFirst(18)) + [ChatMessage(taskID: other, text: "Weather only", isUser: true)]
            model.openTaskConversation(owner)
            await model.taskMemoryJobs[owner]?.job.value
            if let fixtureError { throw fixtureError }
            let ledger = model.taskMemoryLedger(owner)
            guard requests == 2 && ledger.processed.count == 28 && ledger.facts.count == 2 else {
                throw AppError.message("Task memory fixture made \(requests) requests, recorded \(ledger.processed.count) messages and \(ledger.facts.count) facts")
            }
            try require(model.taskMemoryJobs[owner] == nil,
                        "Opening an old task compacts the first 28 messages through the background model in two bounded batches")
            try require(ledger.facts.contains { $0.quote == "只看港股" } && ledger.facts.contains {
                $0.quote == "金额改用美元" && $0.sources == [history[0].id, history[17].id]
            }, "Currency correction preserves source order and the unrelated market constraint")
            let drained = try await model.compactTaskMemory(owner)
            try require(!drained && requests == 2, "A retry at the committed boundary makes no additional summary request")
            let reopened = AppModel(defaults: defaults, memoryURL: db)
            endpoint.options.authentication = .bearer
            endpoint.model = AcceptanceModel.name
            endpoint.options.parameters = #"{"service_tier":"default"}"#
            reopened.settings.main = endpoint
            reopened.settings.useFast = false
            let credentials = LocalCredentials(directory: root.appendingPathComponent("credentials"))
            reopened.testCredentials = credentials
            try credentials.save("fixture-verified", account: reopened.settings.mainConnection.keyAccount)
            reopened.checkModelConnections()
            await reopened.connectionCheckTask?.value
            try require(reopened.hasVerifiedModelKey, "The reopened memory executor verifies its local model credential")
            reopened.sideTasks = [SideTask(id: owner, kind: .result, title: "持仓")]
            let reply = try await reopened.agent.run("导出时用什么币种？只回复币种。", taskID: owner)
            try require(reply == "美元", "Reopened executor sends corrected currency and original market on the wire and delivers the USD answer")
            try require(!JSONText.encode(await reopened.taskConversation(other)).contains("只看港股"),
                        "Unrelated task cannot recall the market constraint")
            let original = JSONText.encode(await reopened.recalledTaskConversation(owner, query: "最早要求用什么币种？", excluding: nil, includeOriginal: true))
            try require(original.contains("金额用港币"), "An explicit historical question can retrieve the original wording")
            reopened.selectChat(true, conversation: owner)
            let historyTarget = CommandSnapshot(reopened, owner: owner, forced: false)
            try require(historyTarget.targets["t0"]?.id == owner, "An open conversation remains addressable after its result card closes")
            guard let currency = reopened.memoryChoices(for: owner).first(where: { $0.value.contains("金额改用美元") })?.key else {
                throw AppError.message("Missing scoped currency handle")
            }
            try require(reopened.memoryChoices(for: other)[currency] == nil,
                        "Another conversation cannot address this task's memory")
            reopened.commandUnderstandingCheck = { _ in
                JSONText.encode(["action": "forget", "target": "t0", "memoryHandle": currency])
            }
            reopened.command = "请撤销之前有关结算单位的偏好"
            reopened.sendCommand()
            await reopened.dialogueJob?.value
            reopened.commandUnderstandingCheck = nil
            try require(reopened.command.isEmpty && reopened.taskMemoryLedger(owner).facts.map(\.topic) == ["市场"],
                        "The scoped forget operation removes only the confirmed currency fact")
            let forgotten = JSONText.encode(await reopened.recalledTaskConversation(owner, query: "最早要求用什么币种？", excluding: nil, includeOriginal: true))
            try require(!forgotten.contains("港币") && !forgotten.contains("金额改用美元") && forgotten.contains("只看港股"),
                        "Chat forgetting suppresses relevant old originals and preserves the separate market fact")
            _ = reopened.appendMessage("金额重新用港币。", isUser: true, taskID: owner)
            try require(JSONText.encode(await reopened.taskConversation(owner)).contains("金额重新用港币"),
                        "An explicit new instruction can establish the forgotten preference again")
            let lookup = UUID()
            var notebook = TaskMemoryLedger()
            let medical = TaskMemoryFact(topic: "Caring for dogs", quote: "An ill canine should visit a veterinarian.", kind: .decision,
                                         sources: [UUID()], updated: yesterday, reviewedForReuse: true)
            notebook.facts = [medical]
            let unrelated = TaskMemoryFact(topic: "Astronomy", quote: "The telescope observes galaxies in outer space.", kind: .decision,
                                           sources: [UUID()], updated: midnight, reviewedForReuse: true)
            notebook.facts.append(unrelated)
            try require(reopened.saveTaskMemory(notebook, task: lookup), "A small set of memories was saved")
            let small = JSONText.encode(await reopened.recalledTaskConversation(lookup, query: "How can I help my sick puppy?", excluding: nil))
            try require(small.contains(medical.quote) && small.contains(unrelated.quote), "All safe facts fit without filtering a small memory")
            for index in 1...30 {
                var distractor = unrelated
                distractor.id = UUID()
                distractor.topic += " " + String(index)
                notebook.facts.append(distractor)
            }
            try require(reopened.saveTaskMemory(notebook, task: lookup), "A larger set of memories was saved")
            let selected = await reopened.recalledTaskConversation(lookup, query: "How can I help my sick puppy?", excluding: nil)
            try require((selected.first?["content"] as? String)?.contains(medical.quote) == true && selected.count < notebook.facts.count,
                        "Local sentence embeddings retrieve a semantically related older fact without shared words")
            let trial = FreshExperiment.newSuite()
            let many = AppModel(defaults: UserDefaults(suiteName:trial)!)
            defer { many.preferences.removePersistentDomain(forName:trial) }
            many.persistHistory = false
            for count in [40, 400] {
                many.messages = (0..<count).map { ChatMessage(taskID: owner, text: "普通进度 \($0)", isUser: true) }
                let output = await many.recalledTaskConversation(owner, query: "", excluding: nil)
                let recent = output.filter { $0[ModelWire.contextPriorityKey] as? Int == 2 }
                let old = output.filter { $0[ModelWire.contextPriorityKey] as? Int != 2 }
                let tokens = old.reduce(0) { $0 + ModelContextBudget.tokens($1["content"] as? String ?? "") + 8 }
                try require(recent.count == 12 && tokens <= 800, "\(count)-message history keeps twelve recent turns and at most 800 estimated old-memory tokens")
            }
            let unsafe = [TaskMemoryChange(operation: "set", kind: .constraint, topic: "币种", source: UUID(), quote: "美元")]
            var invalid = TaskMemoryLedger()
            do {
                try TaskMemory.apply(unsafe, batch: history, to: &invalid)
                throw AppError.message("Unsupported memory evidence accepted")
            } catch is PipelineFailure {
                checks.append("A fabricated source is rejected")
            }
            many.taskMemoryCompressor = { _, _ in throw URLError(.notConnectedToInternet) }
            do {
                _ = try await many.compactTaskMemory(owner)
                throw AppError.message("Offline compaction advanced")
            } catch is URLError {
                let fallback = await many.taskConversation(owner)
                try require(many.taskMemoryLedger(owner).processed.isEmpty && !fallback.isEmpty,
                            "Offline compression preserves the cursor and the next request retains bounded fallback context")
            }
            many.taskMemoryCompressor = { _, _ in
                _ = many.forgetTaskMemory(owner)
                many.messages.removeAll { $0.taskID == owner }
                return []
            }
            let stale = try await many.compactTaskMemory(owner)
            try require(!stale && many.taskMemoryLedger(owner).processed.isEmpty,
                        "An in-flight compression cannot recreate a cleared conversation")
            let promoted = UUID()
            _ = reopened.restoreHistoryTask(owner, showCard: false)
            reopened.beginAmbientRequest("Promote to a card", taskID: owner)
            reopened.adoptRequestTask(.workspace(promoted))
            try require(reopened.taskMemoryLedger(owner).facts.isEmpty && reopened.taskMemoryLedger(promoted).facts.contains {
                $0.quote == "只看港股" && $0.sources.contains(history[0].id)
            } && !reopened.recallableMessages(promoted).contains { $0.id == history[17].id },
                        "Promoting a conversation transfers its facts, source evidence and forgotten-message markers")
            try require(reopened.eraseConversationData(promoted) && reopened.taskMemoryLedger(promoted).facts.isEmpty,
                        "Deleting a promoted task removes its transferred memory")
            return checks
        }
    }
#endif
