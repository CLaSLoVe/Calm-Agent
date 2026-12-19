import Combine
import AppKit
import AVFoundation
import Carbon
import EventKit
import SwiftUI

enum AccessReadiness: Equatable {
    case unchecked, checking, ready, off, permissionNeeded, blocked
    case calendarDataNeeded, calendarDataBlocked
    case unavailable(String)
    var ready: Bool { self == .ready || self == .off }
    var label: String {
        switch self {
        case .unchecked: return "Not checked"
        case .checking: return "Checking…"
        case .ready: return "Ready"
        case .off: return "Off"
        case .permissionNeeded: return "Permission needed"
        case .calendarDataNeeded: return "Calendar full access required"
        case .calendarDataBlocked: return "Allow full access in System Settings → Calendars"
        case .blocked: return "Allow access in System Settings"
        case .unavailable(let reason): return reason
        }
    }
}

extension CalendarService {
    private func dataAuthorization(request: Bool) async throws -> EKAuthorizationStatus {
        #if DEBUG
        if let dataAuthorizationOverride { return await dataAuthorizationOverride(request) }
        #endif
        let status = EKEventStore.authorizationStatus(for: .event)
        guard request, status == .notDetermined else { return status }
        _ = try await EKEventStore().requestFullAccessToEvents()
        return EKEventStore.authorizationStatus(for: .event)
    }

    private func missingPermission(interactive: Bool) async throws -> AccessReadiness? {
        var permission = try await calendarPermission(false)
        try Task.checkCancellation()
        if interactive && permission == OSStatus(errAEEventWouldRequireUserConsent) {
            permission = try await calendarPermission(true)
            try Task.checkCancellation()
        }
        switch permission {
        case noErr: break
        case OSStatus(errAEEventWouldRequireUserConsent): return .permissionNeeded
        case OSStatus(errAEEventNotPermitted): return .blocked
        default: return .unavailable("Open Calendar, then check again")
        }
        switch try await dataAuthorization(request: interactive) {
        case .fullAccess: return nil
        case .notDetermined: return .calendarDataNeeded
        default: return .calendarDataBlocked
        }
    }

    func checkAccess(requestPermission: Bool) async -> AccessReadiness {
        do {
            if let missing = try await missingPermission(interactive: requestPermission) { return missing }
            try Task.checkCancellation()
            let data = Data(try await run(["list"]).utf8)
            try Task.checkCancellation()
            guard let calendars = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return .unavailable("Calendar access could not be verified")
            }
            return calendars.contains(where: { $0["writable"] as? Bool == true })
                ? .ready : .unavailable("Add a writable calendar in Calendar")
        } catch {
            #if DEBUG
                lastAccessIssue = error.localizedDescription
            #endif
            if error is CancellationError { return .unchecked }
            let failure = error as NSError
            if failure.domain == NSOSStatusErrorDomain,
               failure.code == Int(errAEEventNotPermitted) || failure.code == Int(errAEEventWouldRequireUserConsent) {
                if let changed = try? await missingPermission(interactive: false) { return changed }
                return .unavailable("Calendar refused the read (\(failure.code))")
            }
            return .unavailable("Calendar is not responding. Check again")
        }
    }

    func accessDiagnostic() async -> String {
        let state = await checkAccess(requestPermission: false)
        let automation = try? await calendarPermission(false)
        return JSONText.encode([
            "automation": automation.map { String($0) } ?? "unavailable",
            "calendarData": String(EKEventStore.authorizationStatus(for: .event).rawValue),
            "status": state.label
        ])
    }

    private func calendarPermission(_ prompt: Bool) async throws -> OSStatus {
        #if DEBUG
        if let permissionOverride { return await permissionOverride(prompt) }
        #endif
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iCal").isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") else {
                return OSStatus(procNotFound)
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.hides = true
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        return await Task.detached(priority: .userInitiated) {
            let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.iCal")
            return AEDeterminePermissionToAutomateTarget(
                target.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), prompt)
        }.value
    }
}

extension AppModel {
    func savePreferences() {
        if !isLiveTest || preferences !== UserDefaults.standard { settings.save(to: preferences) }
    }

    var needsPermissionSetup: Bool { !preferences.bool(forKey: AppSettings.permissionsReviewed) }

    func markPermissionsReviewed() {
        if needsPermissionSetup, preferences.object(forKey: "modelSettings") == nil {
            savePreferences()
        }
        preferences.set(true, forKey: AppSettings.permissionsReviewed)
    }

    var routineAccess: Bool {
        get { preferences.bool(forKey: "permissions.applicationsAndWindows") }
        set {
            preferences.set(newValue, forKey: "permissions.applicationsAndWindows")
            if !newValue, case .approval(let operation) = dialogue, !operation.action.requiresTakeover {
                cancelDialogue()
            }
            objectWillChange.send()
        }
    }

    var microphoneReadiness: AccessReadiness {
        #if DEBUG
        if isLiveTest { return testMicrophoneReadiness }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .ready
        case .notDetermined: return .permissionNeeded
        default: return .blocked
        }
    }

    func requestMicrophone() async -> Bool {
        switch microphoneReadiness {
        case .ready: return true
        case .permissionNeeded:
            #if DEBUG
            if isLiveTest {
                testMicrophoneReadiness = .ready
                return true
            }
            #endif
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            objectWillChange.send()
            return allowed
        default: return false
        }
    }

    var supportsCloudPrediction: Bool {
        if settings.main == Endpoint() && settings.profiles.allSatisfy({ $0.endpoint == Endpoint() }) { return true }
        return settings.modelProvider == .gpt && ModelProvider.provider(for: settings.mainConnection.endpoint) == .gpt
    }

    var calendarAccessEnabled: Bool { preferences.object(forKey: "setup.calendar.enabled") as? Bool ?? true }
    var setupReady: Bool {
        mainServiceState == "ready" && fastServiceState == "ready"
            && storageReadiness == .ready && shortcutStatus == "Ready"
            && (!settings.allowAgents || connectionReadiness == .ready)
    }
    func enableCalendarOnNextUse() {
        preferences.removeObject(forKey: "setup.calendar.enabled")
        calendarReadiness = .unchecked
    }
    func requestCalendarAccess(interactive: Bool = false) async -> Bool {
        guard calendarAccessEnabled else {
            calendarReadiness = .off
            return false
        }
        #if DEBUG
        if isLiveTest && calendarService.permissionOverride == nil { calendarReadiness = .ready; return true }
        #endif
        if interactive { preferences.set(true, forKey: "permissions.calendar.reviewed") }
        calendarReadiness = .checking
        let state = await calendarService.checkAccess(requestPermission: interactive)
        calendarReadiness = calendarAccessEnabled ? state : .off
        return calendarReadiness == .ready
    }
    func refreshSystemPermissions() async {
        await MacPrivacy.refresh(self)
        objectWillChange.send()
        await refreshSelectionAccess()
        guard !isLiveTest, !configuringPermissions, calendarAccessEnabled, calendarReadiness != .checking,
              preferences.bool(forKey: "permissions.calendar.reviewed") else { return }
        _ = await requestCalendarAccess()
    }

    func setAgentConnections(_ enabled: Bool) {
        settings.allowAgents = enabled
        if !isLiveTest {
            savePreferences()
            if enabled { bridge.start() } else { bridge.stop() }
        }
        checkStartupReadiness()
    }
    func checkStartupReadiness() {
        #if DEBUG
            if isLiveTest && readinessConnectionsOverride == nil { return }
        #else
            guard !isLiveTest else { return }
        #endif
        guard !setupChecking else {
            readinessRecheckPending = true
            return
        }
        setupChecking = true
        storageReadiness = .checking
        connectionReadiness = settings.allowAgents ? .checking : .off
        readinessTask = Task {
            defer { finishReadinessCheck() }
            do {
                #if DEBUG
                    if let readinessStorageOverride {
                        try readinessStorageOverride()
                    } else {
                        try Self.verifyLocalStorage()
                    }
                #else
                    try Self.verifyLocalStorage()
                #endif
                storageReadiness = .ready
            } catch { storageReadiness = .unavailable("Local saves need attention") }
            #if DEBUG
                if let readinessConnectionsOverride {
                    await readinessConnectionsOverride()
                } else {
                    checkModelConnections(notify: false)
                    await connectionCheckTask?.value
                }
            #else
                checkModelConnections(notify: false)
                await connectionCheckTask?.value
            #endif
            guard !Task.isCancelled else { return }
            if settings.allowAgents {
                if !isLiveTest { bridge.start() }
                for _ in 0..<20 {
                    if bridgeStatus == "127.0.0.1:\(bridge.port)" { break }
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                }
                connectionReadiness =
                    bridgeStatus == "127.0.0.1:\(bridge.port)"
                    ? .ready : .unavailable("Local connections need attention")
            }
            preferences.set(setupReady, forKey: "setup.verified.v1")
        }
    }
    private func finishReadinessCheck() {
        setupChecking = false
        readinessTask = nil
        if readinessRecheckPending {
            readinessRecheckPending = false
            checkStartupReadiness()
        }
    }
    static func verifyLocalStorage(
        at directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orvlet")
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent(".access-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let data = Data("Orvlet storage check".utf8)
        try data.write(to: marker, options: [.atomic])
        guard try Data(contentsOf: marker) == data else { throw AppError.message("Local storage read-back failed") }
    }
}
