import AppKit
import Combine
@preconcurrency import AVFoundation
import IOKit.ps

@MainActor
enum DeviceCapability: String, CaseIterable {
    case power, thermal, display, camera, microphone, screen

    var nativeActions: [String] {
        switch self {
        case .camera: ["capture_photo","retake","save_photo"]
        case .microphone: ["record_audio","play","save"]
        case .screen: ["screenshot","record_screen","include_system_audio","play","save"]
        default: []
        }
    }
    var previewAction: String? { nativeActions.isEmpty ? nil : "$preview." + rawValue }

    nonisolated static let previewContract = "In an app, await device.read(id) for status and available measurements. Native views provide local capture, review and save. camera takes photos, microphone records audio without transcription, screen offers a screenshot or video of a user-selected window or display with optional system sound. For local_preview use a button with data-device-preview set to the device id. For camera, optional data-preview-transform accepts a CSS 2D transform about the center of the original image (unitless or px distances). Check the binding with a selector-only check. Permission and hardware are checked at use time. No raw media is returned."

    static let schema = ToolSchema.function("device_capabilities",
        "List device operations and system permission status across features, or read a device by exact id. Permissions can be requested together in Settings under System permissions. Automation is per target and file access follows user selection. A permission entry alone does not imply a callable operation. See nativeActions and the tool catalog. " + previewContract,
        ["operation":["type":"string","enum":["list","read"]], "id":["type":"string","maxLength":80]],required:["operation"])

    static func execute(_ input: [String:Any], model: AppModel) throws -> [String:Any] {
        switch input["operation"] as? String {
        case "list":
            let catalog = model.featureCatalog
            let permissions = catalog.permissions.map { access -> [String:Any] in
                let state = access.state(in: model)
                let status: String
                switch (access, state) {
                case (.automation, _): status = "per_target"
                case (_, .unavailable): status = "unavailable"
                default: status = state.label
                }
                return ["id": access.rawValue, "status": status, "settings": access.pane(for: state),
                        "features": catalog.features.filter { $0.permissions.contains(access) }.map(\.id)]
            }
            let privacy = MacPrivacy.allCases.map { item -> [String:String] in
                let state = item.state(model)
                return ["id":item.rawValue, "title":item.info.en, "access":item.info.route.rawValue,
                        "status":item.info.route == .prompt ? state.label : item.info.route.rawValue]
            }
            return ["capabilities":allCases.map { $0.describe(model) }, "permissions":permissions + privacy,
                    "scope":["files":"User-selected files or folders and the project workspace",
                             "network":"Host network tools, no direct network in generated pages",
                             "clipboard":"Native copy actions after a user gesture"]]
        case "read":
            guard let name = input["id"] as? String, !name.isEmpty else { throw PipelineFailure.interpretation }
            guard let capability = Self(rawValue:name) else {
                return ["status":"not_exposed","reason":"No measurement is exposed by this host. Permission alone cannot provide it."]
            }
            return capability.describe(model, read:true)
        default: throw PipelineFailure.interpretation
        }
    }

    private var units: [String:String] {
        switch self {
        case .power: ["charge":"percent","charging":"boolean"]
        case .thermal: ["pressure":"nominal/fair/serious/critical","lowPower":"boolean"]
        case .display: ["width":"points","height":"points","scale":"pixels per point"]
        case .camera, .microphone, .screen: [:]
        }
    }

    private func describe(_ model: AppModel, read:Bool = false) -> [String:Any] {
        var result: [String:Any] = ["id":rawValue,"units":units,"parameters":[String]()]
        if previewAction != nil {
            result["operation"] = "local_preview"
            result["nativeActions"] = nativeActions
            if self == .camera { result["parameters"] = ["data-preview-transform"] }
            result["binding"] = Self.previewContract
            result["confirmation"] = "User starts capture in a visible native panel. Saved files stay local. Media is never returned to the script."
            switch self {
            case .camera: result["status"] = model.cameraStatus.rawValue
            case .microphone: result["status"] = model.microphoneReadiness.label
            case .screen: result["status"] = "system_content_picker"
            default: break
            }
        } else {
            result["operation"] = "read"
            result["confirmation"] = "none"
            switch measurement() {
            case .available(let values):
                result["status"] = "available"
                if read { result["values"] = values }
            case .noHardware: result["status"] = "no_hardware"
            case .unavailable: result["status"] = "unavailable"
            }
        }
        return result
    }

    private enum Sample {
        case available([String:Any]), noHardware, unavailable
    }

    private func measurement() -> Sample {
        switch self {
        case .thermal:
            let process = ProcessInfo.processInfo
            let pressure: String
            switch process.thermalState {
            case .nominal: pressure = "nominal"
            case .fair: pressure = "fair"
            case .serious: pressure = "serious"
            case .critical: pressure = "critical"
            @unknown default: return .unavailable
            }
            return .available(["pressure":pressure,"lowPower":process.isLowPowerModeEnabled])
        case .display:
            guard let screen = NSScreen.main else { return .unavailable }
            return .available(["width":screen.frame.width, "height":screen.frame.height,"scale":screen.backingScaleFactor])
        case .power:
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return .unavailable }
            for source in sources {
                guard let data = IOPSGetPowerSourceDescription(info,source)?.takeUnretainedValue() as? [String:Any],
                      let type = data[kIOPSTypeKey] as? String else { return .unavailable }
                guard type == kIOPSInternalBatteryType else { continue }
                guard let current = data[kIOPSCurrentCapacityKey] as? Double, let max = data[kIOPSMaxCapacityKey] as? Double,
                      max > 0, (0...max).contains(current), let charging = data[kIOPSIsChargingKey] as? Bool else { return .unavailable }
                return .available(["charge":100 * current / max,"charging":charging])
            }
            return .noHardware
        case .camera, .microphone, .screen: return .unavailable
        }
    }
}

enum CameraStatus: String {
    case permissionNeeded = "system_permission_needed", projectApproval = "project_confirmation_needed"
    case denied, restricted, noHardware = "no_hardware", unavailable
}

extension AppModel {
    var cameraStatus: CameraStatus {
        #if DEBUG
        if isLiveTest || MemoryDatabase.runsChecks { return simulatedCameraStatus ?? .unavailable }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorized, .notDetermined:
            guard let device = AVCaptureDevice.default(for:.video) else { return .noHardware }
            guard device.isConnected, !device.isSuspended, !device.isInUseByAnotherApplication else { return .unavailable }
            return AVCaptureDevice.authorizationStatus(for:.video) == .authorized ? .projectApproval : .permissionNeeded
        @unknown default: return .unavailable
        }
    }

    func requestCameraAccess() async {
        guard cameraStatus == .permissionNeeded else { return }
        #if DEBUG
        if isLiveTest || MemoryDatabase.runsChecks {
            simulatedCameraStatus = .projectApproval
            return
        }
        #endif
        _ = await AVCaptureDevice.requestAccess(for:.video)
        objectWillChange.send()
    }
}
