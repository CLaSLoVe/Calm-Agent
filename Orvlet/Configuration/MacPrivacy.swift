import AppKit
import Combine
import Contacts
import CoreBluetooth
import CoreLocation
import EventKit
import MusicKit
import Photos
import Speech
import UserNotifications
import SwiftUI

// An authorization is independent of what a project can do with the resource.
// A settings pane, a scoped picker and a runtime grant are different contracts.
@MainActor
enum MacPrivacy: String, CaseIterable {
    case screen, contacts, reminders, photos, speech, music, notifications, location, bluetooth, input
    case files, disks, localNetwork, network, clipboard, usb, printing, fullDisk, management, development
    case home, motion, focus, remoteDesktop, passkeys

    enum Route: String { case prompt, scoped, settings, hardware, entitlement }
    var info: (zh:String, en:String, pane:String, route:Route) {
        switch self {
        case .screen: ("屏幕与系统音频录制","Screen & system audio","ScreenCapture",.prompt)
        case .contacts: ("通讯录","Contacts","Contacts",.prompt)
        case .reminders: ("提醒事项","Reminders","Reminders",.prompt)
        case .photos: ("照片","Photos","Photos",.prompt)
        case .speech: ("语音识别","Speech recognition","SpeechRecognition",.prompt)
        case .music: ("媒体与 Apple Music","Media & Apple Music","Media",.prompt)
        case .notifications: ("通知","Notifications","",.prompt)
        case .location: ("定位服务","Location services","LocationServices",.prompt)
        case .bluetooth: ("蓝牙","Bluetooth","Bluetooth",.prompt)
        case .input: ("输入监控","Input monitoring","ListenEvent",.prompt)
        case .files: ("文件与文件夹","Files & folders","FilesAndFolders",.scoped)
        case .disks: ("外接盘与网络卷","External & network volumes","FilesAndFolders",.scoped)
        case .localNetwork: ("本地网络","Local network","LocalNetwork",.scoped)
        case .network: ("网络连接","Network connections","",.entitlement)
        case .clipboard: ("剪贴板","Clipboard","Pasteboard",.scoped)
        case .usb: ("USB 设备","USB devices","",.hardware)
        case .printing: ("打印","Printing","",.entitlement)
        case .fullDisk: ("完全磁盘访问","Full disk access","AllFiles",.settings)
        case .management: ("应用管理","App management","AppBundles",.settings)
        case .development: ("开发者工具","Developer tools","DevTools",.settings)
        case .home: ("家庭","HomeKit","HomeKit",.settings)
        case .motion: ("运动与健身","Motion & fitness","Motion",.settings)
        case .focus: ("专注模式","Focus","Focus",.settings)
        case .remoteDesktop: ("远程桌面","Remote Desktop","RemoteDesktop",.settings)
        case .passkeys: ("浏览器通行密钥","Browser passkeys","PasskeyAccess",.settings)
        }
    }

    private static let locationManager = CLLocationManager()
    private static var central: CBCentralManager?

    func state(_ model: AppModel) -> AccessReadiness {
        guard info.route == .prompt else { return .unchecked }
        #if DEBUG
        if model.isLiveTest || MemoryDatabase.runsChecks { return model.simulatedPrivacy[self] ?? .permissionNeeded }
        #endif
        switch self {
        case .screen: return CGPreflightScreenCaptureAccess() ? .ready : .permissionNeeded
        case .input: return CGPreflightListenEventAccess() ? .ready : .permissionNeeded
        case .contacts:
            let status = CNContactStore.authorizationStatus(for:.contacts)
            return status == .authorized ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .reminders:
            let status = EKEventStore.authorizationStatus(for:.reminder)
            return status == .fullAccess ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .photos:
            let status = PHPhotoLibrary.authorizationStatus(for:.readWrite)
            if status == .limited { return .unavailable(model.userText("部分允许","Limited")) }
            return status == .authorized ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .speech:
            let status = SFSpeechRecognizer.authorizationStatus()
            return status == .authorized ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .music:
            let status = MusicAuthorization.currentStatus
            return status == .authorized ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .location:
            let status = Self.locationManager.authorizationStatus
            return status == .authorizedAlways ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .bluetooth:
            let status = CBManager.authorization
            return status == .allowedAlways ? .ready : status == .notDetermined ? .permissionNeeded : .blocked
        case .notifications: return model.notificationAccess
        default: return .unchecked
        }
    }

    static func refresh(_ model: AppModel) async {
        guard !model.isLiveTest, !MemoryDatabase.runsChecks else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: model.notificationAccess = .ready
        case .notDetermined: model.notificationAccess = .permissionNeeded
        default: model.notificationAccess = .blocked
        }
    }

    func request(_ model: AppModel) async {
        guard info.route == .prompt, !Task.isCancelled else { return }
        if self == .notifications { await Self.refresh(model) }
        guard state(model) == .permissionNeeded else { return }
        defer { model.objectWillChange.send() }
        #if DEBUG
        if model.isLiveTest || MemoryDatabase.runsChecks {
            model.simulatedPrivacy[self] = .ready
            return
        }
        #endif
        switch self {
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .input: _ = CGRequestListenEventAccess()
        case .contacts: _ = try? await CNContactStore().requestAccess(for:.contacts)
        case .reminders: _ = try? await EKEventStore().requestFullAccessToReminders()
        case .photos: _ = await PHPhotoLibrary.requestAuthorization(for:.readWrite)
        case .speech:
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        case .music: _ = await MusicAuthorization.request()
        case .notifications:
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound,.badge])
            await Self.refresh(model)
        case .location, .bluetooth:
            if self == .location { Self.locationManager.requestWhenInUseAuthorization() }
            else { Self.central = CBCentralManager(delegate:nil,queue:.main,options:[CBCentralManagerOptionShowPowerAlertKey:false]) }
            let deadline = ContinuousClock.now + .seconds(60)
            while !Task.isCancelled, state(model) == .permissionNeeded, ContinuousClock.now < deadline {
                try? await Task.sleep(for:.milliseconds(250))
            }
            if self == .bluetooth { Self.central = nil }
        default: break
        }
    }

    func openSettings() {
        let url = self == .notifications ? "x-apple.systempreferences:com.apple.Notifications-Settings.extension" :
            "x-apple.systempreferences:com.apple.preference.security?Privacy_" + info.pane
        if let link = URL(string:url) { NSWorkspace.shared.open(link) }
    }
}

struct PrivacyRows: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let text = model.settings.commandBarLanguage.text
        ForEach(MacPrivacy.allCases, id: \.self) { item in
            let info = item.info
            let state = item.state(model)
            HStack {
                Text(text(info.zh,info.en))
                Spacer()
                switch info.route {
                case .prompt:
                    if state == .ready { Text(text("已允许","Allowed")).foregroundStyle(.secondary) }
                    else if state == .permissionNeeded {
                        Button(text("申请","Request")) { Task { await item.request(model) } }
                            .disabled(model.configuringPermissions)
                    } else if case .unavailable(let reason) = state { Text(reason) }
                    else if state == .blocked { Text(text("未允许","Not allowed")) }
                case .hardware: Text(text("按设备","Per device"))
                case .entitlement: Text(text("应用声明","App entitlement"))
                case .scoped: Text(text("使用时授权","On use"))
                case .settings: Text(text("系统管理","System managed"))
                }
                if !info.pane.isEmpty || item == .notifications {
                    Button(text("系统设置…","System Settings…")) { item.openSettings() }
                        .accessibilityIdentifier("privacy-" + item.rawValue)
                }
            }.controlSize(.small)
        }
    }
}
