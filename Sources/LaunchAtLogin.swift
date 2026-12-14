import Foundation
import ServiceManagement
import SwiftUI
import AppKit

/// The system's view of OpenPaste's login item, as `SMAppService.mainApp` reports it.
enum LoginItemStatus: Equatable { case enabled, notRegistered, requiresApproval, notFound }

/// The calls into ServiceManagement, replaceable in tests. Every call may block on a system service.
struct LoginItemService {
    var status: () -> LoginItemStatus
    var register: () throws -> Void
    var unregister: () throws -> Void

    static let system = LoginItemService(
        status: {
            switch SMAppService.mainApp.status {
            case .enabled: return .enabled
            case .requiresApproval: return .requiresApproval
            case .notRegistered: return .notRegistered
            default: return .notFound
            }
        },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() })
}

/// Whether this copy of OpenPaste may change the user's login items at all.
enum LaunchAtLoginAvailability: Equatable {
    case available, acceptanceMode, testing, translocated, readOnlyVolume, notBundle

    static func resolve(bundlePath: String, acceptanceMode: Bool, testing: Bool, readOnlyVolume: Bool = false) -> Self {
        if testing { return .testing }
        if acceptanceMode { return .acceptanceMode }
        guard (bundlePath as NSString).pathExtension == "app" else { return .notBundle }
        // Gatekeeper runs a quarantined App from a random read-only copy; registering it would point at a path that goes away.
        if bundlePath.contains("/AppTranslocation/") { return .translocated }
        // An App opened straight from a mounted disk image disappears once the image is ejected.
        if readOnlyVolume { return .readOnlyVolume }
        return .available
    }

    /// `statfs` rather than `URLResourceKey.volumeIsReadOnlyKey`, which reports the sealed read-only system volume as writable.
    static func isOnReadOnlyVolume(_ bundlePath: String) -> Bool {
        var info = statfs()
        guard statfs(bundlePath, &info) == 0 else { return false }
        return info.f_flags & UInt32(MNT_RDONLY) != 0
    }

    var reason: String? {
        switch self {
        case .available: return nil
        case .acceptanceMode: return "验收模式不修改系统登录项。"
        case .testing: return "测试模式不修改系统登录项。"
        case .translocated: return "OpenPaste 正从临时位置运行。请先把它移到「应用程序」文件夹并重新打开，再开启此项。"
        case .readOnlyVolume: return "OpenPaste 正从磁盘映像或只读位置运行。请先把它拖到「应用程序」文件夹并重新打开，再开启此项。"
        case .notBundle: return "只有 OpenPaste.app 可以设为登录时打开。"
        }
    }
}

/// The "open at login" switch. Shows the system's real state (no separate preference), and does every
/// ServiceManagement call on a serial background queue so the settings window never waits on it.
final class LaunchAtLogin: ObservableObject {
    static let shared = LaunchAtLogin(
        service: .system,
        availability: .resolve(bundlePath: Bundle.main.bundlePath, acceptanceMode: AppEnvironment.current.acceptanceMode, testing: TestMode.active || Controller.shared?.preview == true,
                                readOnlyVolume: LaunchAtLoginAvailability.isOnReadOnlyVolume(Bundle.main.bundlePath)))

    /// `nil` until the first query finishes.
    @Published private(set) var status: LoginItemStatus?
    /// The value the user just chose, shown while the change is in progress.
    @Published private(set) var requested: Bool?
    @Published private(set) var failure = ""
    let availability: LaunchAtLoginAvailability
    private let service: LoginItemService
    private let queue: DispatchQueue
    private let record: (String, [String: String]) -> Void
    private let lock = NSLock()
    private var refreshPending = false

    init(service: LoginItemService, availability: LaunchAtLoginAvailability,
         queue: DispatchQueue = DispatchQueue(label: "openpaste.launch-at-login", qos: .userInitiated),
         record: @escaping (String, [String: String]) -> Void = { AppDiagnostics.record($0, $1) }) {
        self.service = service
        self.availability = availability
        self.queue = queue
        self.record = record
    }

    var busy: Bool { requested != nil }
    var isOn: Bool { requested ?? (status == .enabled) }
    var canChange: Bool { availability == .available && status != nil && !busy }

    /// Re-reads the system state. Calls made while a query is still waiting to run share it.
    func refresh() {
        guard availability == .available else { return }
        lock.lock()
        if refreshPending { lock.unlock(); return }
        refreshPending = true
        lock.unlock()
        queue.async { [self] in
            lock.lock(); refreshPending = false; lock.unlock()
            let current = service.status()
            DispatchQueue.main.async { [self] in
                record("login-item.refresh", ["status": "\(current)", "changed": status != current ? "true" : "false"])
                guard status != current else { return }
                status = current
                // The system state moved on (fixed or approved in System Settings), so an old failure no longer applies.
                if !busy { failure = "" }
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard canChange else { return }
        requested = enabled
        failure = ""
        queue.async { [self] in
            var error: Error?
            let before = service.status()
            do {
                if enabled, before != .enabled { try service.register() }
                if !enabled, before != .notRegistered, before != .notFound { try service.unregister() }
            } catch let thrown { error = thrown }
            let after = service.status()
            DispatchQueue.main.async { [self] in
                status = after
                requested = nil
                // When the system needs the user's approval the switch explains that itself; a raw error would only repeat it.
                if let error, !(enabled && after == .requiresApproval) {
                    failure = "未能\(enabled ? "开启" : "关闭")登录时打开：\(error.localizedDescription)"
                }
                record(enabled ? "login-item.enable" : "login-item.disable",
                       ["status": "\(after)", "error": error.map { "\(($0 as NSError).domain):\(($0 as NSError).code)" } ?? "none"])
            }
        }
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// The "启动" group in General settings. Observes the model on its own so a status change redraws only this row.
struct LaunchAtLoginSettings: View {
    @ObservedObject var model: LaunchAtLogin
    private func note(_ text: String, color: Color = .secondary) -> some View { Text(text).font(.system(size: 11)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("登录时打开")
                    note("登录 Mac 后自动在菜单栏运行，不打开窗口。也可在「系统设置 → 通用 → 登录项与扩展」中管理。")
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Toggle("登录时打开", isOn: Binding(get: { model.isOn }, set: { model.setEnabled($0) }))
                    .labelsHidden().toggleStyle(.switch).disabled(!model.canChange)
            }
            if let reason = model.availability.reason { note(reason) }
            else if model.status == .requiresApproval, !model.busy {
                HStack {
                    note("系统设置中尚未允许 OpenPaste 在登录时打开。", color: .orange)
                    Spacer()
                    Button("打开登录项设置…") { model.openSystemSettings() }.buttonStyle(.link).font(.caption)
                    // The switch reads off here, so it can only ask to enable; this removes the pending item instead.
                    Button("移除") { model.setEnabled(false) }.buttonStyle(.link).font(.caption)
                }
            }
            if !model.failure.isEmpty { note(model.failure, color: .orange) }
        }
        .onAppear { model.refresh() }
        // Coming back from System Settings makes the settings window key again; pick up any change made there.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === Controller.shared?.settingsWindow { model.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if Controller.shared?.settingsWindow?.isVisible == true { model.refresh() }
        }
    }
}
