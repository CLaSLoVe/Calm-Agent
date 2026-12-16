import Foundation

enum AgentToolName: String, CaseIterable {
    enum Domain { case data, workspace, native, browser, completion }
    case deviceCapabilities = "device_capabilities"
    case discoverTools = "discover_tools"
    case callTool = "call_tool"
    case readToolResource = "read_tool_resource"
    case loadTools = "load_tools"
    case cardLibrary = "card_library"
    case manageTask = "manage_task"
    case readValue = "read_value"
    case showReadings = "show_readings"
    case httpRequest = "http_request"
    case searchPublic = "search_public"
    case readPublic = "read_public"
    case createTextCard = "create_text_card"
    case inspectApi = "inspect_api"
    case queryApi = "query_api"
    case buildDataTool = "build_data_tool"
    case inspectResults = "inspect_results"
    case presentResults = "present_results"
    case operateResult = "operate_result"
    case writeDocument = "write_document"
    case workspaceFiles = "workspace_files"
    case programLibrary = "program_library"
    case develop
    case runCommand = "run_command"
    case runPython = "run_python"
    case publishFiles = "publish_files"
    case runCode = "run_code"
    case previewCard = "preview_card"
    case presentUi = "present_ui"
    case controlTask = "control_task"
    case reuseSavedUi = "reuse_saved_ui"
    case timerStart = "timer_start"
    case calendarCreate = "calendar_create"
    case calendarEvents = "calendar_events"
    case findMusic = "find_music"
    case observe
    case reuseUi = "reuse_ui"
    case navigate
    case act
    case composeUi = "compose_ui"
    case visibility
    case history
    case restore
    case screenshot
    case finish
    case handoffCodex = "handoff_codex"
    case controlMedia = "control_media"

    enum Effect { case read, write, fileAccess, taskControl, http, server, calendar, pageAction }
    enum Access { case agent, bridge, observedPage, human, humanInstruction }
    enum ProgramAccess { case publicRead, localRead, projectAction, reviewed }
    enum ReferenceKind: String { case publicURL, project }
    struct Export {
        let kind: ReferenceKind
        let rows: String
        let key: String
        var version: String? = nil
    }
    struct Selection {
        let kind: ReferenceKind
        let parameter: String
        var conflicts: Set<String> = []
    }
    struct Capability {
        let export: Export?
        let selection: Selection?
        let programAccess: ProgramAccess?
        let delegatedEvidence: DeliveryGoal.Evidence?
        let domain: Domain
        let effect: Effect
        let access: Access
        let preparesPage: Bool
        let publishesInterface: Bool

        init(_ domain: Domain, _ effect: Effect, _ access: Access = .agent,
             page: Bool = false, interface: Bool = false, program: ProgramAccess? = nil, evidence:DeliveryGoal.Evidence? = nil,
             export:Export? = nil, selection:Selection? = nil) {
            self.export = export
            self.selection = selection
            programAccess = program
            delegatedEvidence = evidence
            self.domain = domain
            self.effect = effect
            self.access = access
            preparesPage = page
            publishesInterface = interface
        }

        var bridgeEnabled: Bool { access == .bridge || access == .observedPage }
    }

    func declaresCompletion(_ input: [String: Any]) -> Bool {
        if capability.domain == .completion { return true }
        if let complete = input["complete"] as? Bool { return complete }
        return self == .runCode && input["replyKey"] is String
    }

    var capability: Capability {
        switch self {
        case .loadTools, .develop, .previewCard: return .init(.workspace, .read)
        case .readToolResource: return .init(.workspace,.read,.humanInstruction,program:.reviewed)
        case .callTool: return .init(.workspace, .server, .humanInstruction, program:.reviewed,evidence:.effect)
        case .deviceCapabilities: return .init(.workspace, .read, .human, program:.localRead)
        case .discoverTools: return .init(.workspace,.read,.human,program:.reviewed)
        case .runPython, .runCommand: return .init(.workspace, .read, .human)
        case .publishFiles: return .init(.workspace, .write, .human)
        case .workspaceFiles: return .init(.workspace, .fileAccess, program:.reviewed,evidence:.file)
        case .programLibrary: return .init(.workspace, .taskControl, .human)
        case .cardLibrary: return .init(.workspace, .taskControl, .humanInstruction)
        case .manageTask: return .init(.workspace, .write, .agent)
        case .controlTask: return .init(.workspace, .taskControl)
        case .runCode: return .init(.workspace, .read)
        case .writeDocument: return .init(.workspace, .write)
        case .presentUi: return .init(.workspace, .write, interface: true)
        case .reuseSavedUi: return .init(.workspace, .write, .agent, interface: true)
        case .createTextCard: return .init(.workspace, .write, .human)
        case .readPublic: return .init(.data, .read, program:.publicRead,
            export:.init(kind:.publicURL,rows:"documents",key:"url"),
            selection:.init(kind:.publicURL,parameter:"urls",conflicts:["observation"]))
        case .httpRequest: return .init(.data,.http,.humanInstruction,program:.reviewed,evidence:.effect)
        case .searchPublic: return .init(.data,.read,program:.publicRead,
            export:.init(kind:.publicURL,rows:"results",key:"url"))
        case .inspectApi: return .init(.data, .read, program: .publicRead)
        case .inspectResults: return .init(.data, .read, program: .localRead,
            export:.init(kind:.project,rows:"results",key:"id",version:"revision"),
            selection:.init(kind:.project,parameter:"valuesFor"))
        case .readValue, .queryApi, .buildDataTool, .presentResults: return .init(.data, .write, .agent)
        case .showReadings: return .init(.data, .write, .agent)
        case .operateResult: return .init(.data, .write, program:.projectAction,evidence:.project)
        case .calendarEvents: return .init(.native,.calendar,.humanInstruction,program:.reviewed,evidence:.effect)
        case .calendarCreate: return .init(.native,.write,.humanInstruction,program:.reviewed,evidence:.effect)
        case .timerStart: return .init(.native, .write, .humanInstruction)
        case .findMusic: return .init(.browser, .write, .agent)
        case .controlMedia: return .init(.browser, .write, page: true)
        case .observe: return .init(.browser, .read, .bridge, page: true)
        case .screenshot: return .init(.browser, .read, .humanInstruction, page: true)
        case .navigate: return .init(.browser, .write, .bridge, page: true)
        case .act: return .init(.browser, .pageAction, .observedPage, page: true)
        case .composeUi, .reuseUi: return .init(.browser, .write, .observedPage, page: true, interface: true)
        case .visibility, .restore: return .init(.browser, .write, .bridge)
        case .history: return .init(.browser, .read, .bridge)
        case .handoffCodex: return .init(.completion, .write, .human)
        case .finish: return .init(.completion, .read, .bridge)
        }
    }
}
