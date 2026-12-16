import Foundation

/// A program may fill a declared data slot. Destination, method, credentials,
/// policy, delivery and operation identity are never supplied by its output.
struct ProgramLink: Codable, Equatable, Sendable {
    let source:String
    let pointer:String
    let target:String

    static var schema:[String:Any] {
        ["type":"array","minItems":1,"maxItems":64,
         "description":"Bind input, a preceding successful operation ID, or the program's submitted data object to missing fields by JSON pointer. Slots: /segments/0 (append path segments in order) or /query/name on the fixed URL, /json/... or /parts/0/text, /query (public search), /arguments/... (MCP), /link (read_tool_resource), /upload or /parts/0/resource (resource handle), /saveResources/filename (handle). Calendar data fields and a prior calendar_events /event can be delegated under separate review. GET /url can follow an earlier HTTP /location only. Sending dynamic values requires a fresh review.",
         "items":["type":"object","additionalProperties":false,"required":["source","pointer","target"],"properties":[
            "source":["type":"string","minLength":1,"maxLength":64],
            "pointer":["type":"string","maxLength":512],
            "target":["type":"string","minLength":2,"maxLength":512]
         ]] as [String:Any]]
    }

    private var keys:[String] {
        target.dropFirst().split(separator:"/",omittingEmptySubsequences:false).map {
            String($0).replacingOccurrences(of:"~1",with:"/").replacingOccurrences(of:"~0",with:"~")
        }
    }

    private var invalid:ToolArgumentError {
        ToolArgumentError(path:"$.hostCalls.links",issue:"Bind a declared data field once. Use a successful receipt, named input or program data. Keep the operation and destination fixed.")
    }

    func check(_ tool:AgentToolName, arguments:[String:Any], previous:AgentToolName?) throws {
        let keys = self.keys
        guard target.hasPrefix("/"), !keys.isEmpty, keys.count <= 32,
              (source == "input" || source == "data") ? pointer.hasPrefix("/") : previous != nil,
              pointer.isEmpty || pointer.hasPrefix("/") else { throw invalid }
        switch tool {
        case .httpRequest:
            if keys == ["url"] {
                guard previous == .httpRequest, pointer == "/location", arguments["method"] as? String == "GET" else { throw invalid }
            } else if keys.first == "segments" {
                guard keys.count == 2, let index = Int(keys[1]), index >= 0 else { throw invalid }
            } else if keys.first == "query" {
                guard keys.count == 2, !keys[1].isEmpty else { throw invalid }
            } else if keys.first == "parts" {
                guard keys.count == 3, ["text","resource"].contains(keys[2]), Int(keys[1]) != nil else { throw invalid }
            } else if keys.first != "json", keys != ["upload"] { throw invalid }
        case .searchPublic: guard keys == ["query"] else { throw invalid }
        case .calendarEvents:
            let op = arguments["operation"] as? String
            if keys == ["event"] {
                guard previous == .calendarEvents, op == "update" || op == "delete" else { throw invalid }
            } else if keys == ["start"] || keys == ["end"] {
                guard op == "query" else { throw invalid }
            } else if op != "update" || keys.first != "changes" || keys.count != 2 { throw invalid }
        case .calendarCreate:
            guard keys.count == 1, ["title","notes","location","start","end","url"].contains(keys[0]) else { throw invalid }
        case .readToolResource: guard keys == ["link"], previous == .callTool else { throw invalid }
        case .callTool: guard keys.first == "arguments" else { throw invalid }
        case .workspaceFiles: guard keys.first == "saveResources", keys.count == 2 else { throw invalid }
        default: throw invalid
        }
    }

    func apply(to arguments:inout [String:Any], input:[String:Any], data:Any?, receipts:[String:[String:Any]]) throws {
        let origin:Any?
        switch source {
        case "data": origin = data
        case "input": origin = input
        default: origin = receipts[source]
        }
        guard let origin, let value = APIDataSpec.value(pointer,in:origin), !(value is NSNull) else { throw invalid }
        if keys.first == "segments" {
            guard var segments = (arguments["segments"] ?? [String]()) as? [String], keys.count == 2,
                  Int(keys[1]) == segments.count, let segment = value as? String else { throw invalid }
            segments.append(segment)
            arguments["segments"] = segments
            return
        }
        func adding(_ path:ArraySlice<String>, into node:Any?) throws -> Any {
            guard let key = path.first else {
                guard node == nil else { throw invalid }
                return value
            }
            if var list = node as? [Any], let i = Int(key), list.indices.contains(i) {
                list[i] = try adding(path.dropFirst(),into:list[i])
                return list
            }
            guard node == nil || node is [String:Any] else { throw invalid }
            var object = node as? [String:Any] ?? [:]
            object[key] = try adding(path.dropFirst(),into:object[key])
            return object
        }
        guard let result = try adding(keys[...],into:arguments) as? [String:Any] else { throw invalid }
        arguments = result
    }
}

/// Applies to one dispatched call, including the time spent waiting for consent.
/// No saved card or nested program inherits a grant from the surrounding task.
@MainActor enum ProgramAuthority {
    struct Context:Sendable {
        let purpose:String
        let freshConsent:Bool
        let current:@MainActor @Sendable () -> Bool
        var invocation = UUID()
    }
    @TaskLocal static var context:Context?
    static var requiresReview:Bool { context?.freshConsent == true }
    static func check() throws {
        try Task.checkCancellation()
        if context?.current() == false { throw CancellationError() }
    }
}
