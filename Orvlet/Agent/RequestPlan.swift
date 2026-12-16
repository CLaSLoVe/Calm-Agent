import Foundation

#if DEBUG
    @MainActor
    enum RequestPlanning {
        static func actions(_ capability: RequestCapability) -> [[String: Any]] {
            guard capability != .general else { return [] }
            return AgentToolRegistry.definitions.compactMap { tool in
                guard let function = tool["function"] as? [String: Any],
                    let name = function["name"] as? String, capability.planningTools.contains(name),
                    !["reuse_saved_ui", "run_code"].contains(name),
                    let parameters = function["parameters"] as? [String: Any],
                    JSONText.encode(parameters).utf8.count + (function["description"] as? String ?? "").utf8.count
                        <= 3500
                else { return nil }
                return function
            }
        }

        static func discovery(_ capability: RequestCapability) -> [[String: Any]] {
            let inline = Set(actions(capability).compactMap { $0["name"] as? String })
            return AgentToolRegistry.definitions.compactMap { tool in
                guard let function = tool["function"] as? [String: Any], let name = function["name"] as? String,
                    capability.planningTools.contains(name), !inline.contains(name), name != "reuse_saved_ui"
                else { return nil }
                return ["name": name, "description": String((function["description"] as? String ?? "").prefix(160))]
            }
        }
    }
#endif

struct RequestStep: Codable {
    enum CodingKeys: String, CodingKey { case tool, arguments, goal }
    let tool: String
    let arguments: String
    var goal: Int? = nil

    init(tool: String, arguments: String, goal: Int? = nil) {
        self.tool = tool
        self.arguments = arguments
        self.goal = goal
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decode(String.self, forKey: .tool)
        goal = try c.decodeIfPresent(Int.self, forKey: .goal)
        let object = try c.decode([String: PlanJSON].self, forKey: .arguments)
        arguments = String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tool, forKey: .tool)
        try c.encodeIfPresent(goal, forKey: .goal)
        try c.encode(JSONDecoder().decode([String: PlanJSON].self, from: Data(arguments.utf8)), forKey: .arguments)
    }

    func input() throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else {
            throw AppError.message("An action needs a JSON object of arguments.")
        }
        return value
    }

    var call: [String: Any] {
        [
            "id": "plan_" + UUID().uuidString, "type": "function",
            "function": ["name": tool, "arguments": arguments],
        ]
    }

    @MainActor static func schema(actions: [[String: Any]]) -> [String: Any] {
        let variants: [[String: Any]] = actions.map { function in
            [
                "type": "object", "description": function["description"] ?? "",
                "properties": [
                    "tool": ["type": "string", "enum": [function["name"]!]],
                    "goal": ["type": "integer", "minimum": 0, "description": "Index in goals."],
                    "arguments": function["parameters"]!,
                ], "required": ["tool", "arguments", "goal"], "additionalProperties": false,
            ]
        }
        let items: [String: Any] =
            variants.isEmpty
            ? ["type": "object", "additionalProperties": false] : ["anyOf": variants]
        return [
            "type": "array",
            "description": variants.isEmpty
                ? "No action schemas are supplied in this stage. Return [] and stepsComplete:false for work requiring execution; the executor loads the needed schema next. Do not invent steps from discovery summaries."
                : "Start known work NOW. Include the first executable action with object arguments when its inputs are supplied. A discovery tool performs its own search: do not wait for its results to plan invoking it. Empty only for an answer, clarification, saved-method reuse, or when no supplied action can start without new evidence. Never invent page IDs or external results.",
            "items": items,
            "maxItems": variants.isEmpty ? 0 : 4,
        ]
    }
}

private indirect enum PlanJSON: Codable {
    case object([String: PlanJSON])
    case array([PlanJSON])
    case string(String)
    case number(Decimal)
    case boolean(Bool)
    case null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .boolean(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode(Decimal.self) {
            self = .number(v)
        } else if let v = try? c.decode([PlanJSON].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: PlanJSON].self))
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .boolean(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

enum RequestCapability: String, CaseIterable {
    case control, music, timer, calendar, data, workspace, browser, answer, general

    var defaultRoute: RequestIntent.Route {
        switch self {
        case .data: return .api
        case .workspace: return .local
        case .music, .browser: return .web
        default: return .auto
        }
    }

    var tools: Set<String> {
        switch self {
        case .control: return ["control_media", "control_task", "observe"]
        case .music: return ["find_music", "control_media", "observe"]
        case .timer: return ["timer_start", "control_task"]
        case .calendar: return ["calendar_create","calendar_events"]
        case .data: return ["build_data_tool", "read_value", "inspect_api", "reuse_saved_ui"]
        case .workspace: return ["present_ui", "run_code", "reuse_saved_ui", "control_task"]
        case .browser: return ["navigate", "observe", "act", "control_media"]
        case .answer: return []
        case .general:
            return Set(AgentToolName.allCases.map(\.rawValue)).subtracting([
                "finish", "screenshot", "restore", "visibility", "compose_ui", "reuse_ui",
            ])
        }
    }

    var planningTools: Set<String> {
        switch self {
        case .control: return ["control_media", "control_task"]
        case .music: return ["find_music"]
        case .timer: return ["timer_start"]
        case .calendar: return ["calendar_create","calendar_events"]
        case .data: return ["build_data_tool", "read_value", "inspect_api", "reuse_saved_ui"]
        case .workspace: return ["present_ui", "run_code", "reuse_saved_ui"]
        case .browser: return ["navigate", "observe", "act"]
        case .answer: return []
        case .general: return tools
        }
    }

    static let criteria: [String: String] = [
        "control":
            "Operate an existing task using its controls, including changing form input values, pause, resume, next, volume, repeat, refresh or restart. Preserve its method, source and layout.",
        "music": "Play, replace or queue a new music selection on YouTube or without a specified service.",
        "timer": "Start or control a countdown with a requested duration.",
        "calendar": "Query a calendar, create, update or delete an event, or clarify the target.",
        "data": "Look up public records, structured facts, lists and comparisons using a public API, including when the human names the service. Prefer this for readings if the human does not require interacting with a specific webpage.",
        "workspace":
            "Create or transform a file, run a local calculation, or create or change the behavior or design of a tool, clock, form or task interface. Existing input/control changes belong to control.",
        "browser": "Browse a website, search for versions without playing, or play a result on a named website. Preserve the requested service.",
        "answer": "Answer or explain without external lookup or changing any task.",
        "general": "Mixed, ambiguous or other requests needing a wider capability catalogue.",
    ]
}
