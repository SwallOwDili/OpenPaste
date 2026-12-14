import Foundation

func runLaunchAtLoginTests() {
    var checks = 0
    func check(_ value: Bool, _ label: String) {
        guard value else { print("FAIL: \(label)"); exit(1) }
        checks += 1
    }
    func settle(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // Availability: only a real, non-translocated App outside acceptance and test modes may touch login items.
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Applications/OpenPaste.app", acceptanceMode: false, testing: false) == .available, "installed App is available")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Users/u/Applications/OpenPaste.app", acceptanceMode: false, testing: false) == .available, "per-user Applications folder is available")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/private/var/folders/xy/T/AppTranslocation/0A1B/d/OpenPaste.app", acceptanceMode: false, testing: false) == .translocated, "translocated copy is refused")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Users/u/code/OpenPaste/.build/release", acceptanceMode: false, testing: false) == .notBundle, "bare executable is refused")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Applications/OpenPaste.app", acceptanceMode: true, testing: false) == .acceptanceMode, "acceptance profile is refused")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Applications/OpenPaste.app", acceptanceMode: true, testing: true) == .testing, "test mode is refused")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Volumes/OpenPaste/OpenPaste.app", acceptanceMode: false, testing: false, readOnlyVolume: true) == .readOnlyVolume, "copy on a mounted disk image is refused")
    check(LaunchAtLoginAvailability.resolve(bundlePath: "/Volumes/External/Applications/OpenPaste.app", acceptanceMode: false, testing: false, readOnlyVolume: false) == .available, "writable external volume is available")
    check(!LaunchAtLoginAvailability.isOnReadOnlyVolume(NSTemporaryDirectory()), "temporary directory is on a writable volume")
    check(LaunchAtLoginAvailability.isOnReadOnlyVolume("/System/Library/CoreServices/Finder.app"), "sealed system volume reads as read-only")
    for availability in [LaunchAtLoginAvailability.acceptanceMode, .testing, .translocated, .readOnlyVolume, .notBundle] { check(availability.reason?.isEmpty == false, "\(availability) explains itself") }
    check(LaunchAtLoginAvailability.available.reason == nil, "available has no reason")

    final class Fake {
        let lock = NSLock()
        var status: LoginItemStatus = .notRegistered
        var registerCalls = 0, unregisterCalls = 0, statusCalls = 0
        var offMain = true
        var registerError: Error?
        var statusAfterFailedRegister: LoginItemStatus?
        var gate: DispatchSemaphore? {
            get { lock.lock(); defer { lock.unlock() }; return storedGate }
            set { lock.lock(); storedGate = newValue; lock.unlock() }
        }
        private var storedGate: DispatchSemaphore?
        var service: LoginItemService {
            LoginItemService(
                status: { [self] in
                    gate?.wait()
                    lock.lock(); defer { lock.unlock() }
                    statusCalls += 1; offMain = offMain && !Thread.isMainThread
                    return status
                },
                register: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    registerCalls += 1; offMain = offMain && !Thread.isMainThread
                    if let registerError { if let next = statusAfterFailedRegister { status = next }; throw registerError }
                    status = .enabled
                },
                unregister: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    unregisterCalls += 1; offMain = offMain && !Thread.isMainThread
                    status = .notRegistered
                })
        }
    }

    // Refused copies never call ServiceManagement.
    do {
        let fake = Fake()
        let model = LaunchAtLogin(service: fake.service, availability: .translocated, record: { _, _ in })
        model.refresh(); model.setEnabled(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(fake.statusCalls == 0 && fake.registerCalls == 0 && model.status == nil && !model.canChange, "unavailable copy makes no system calls and stays disabled")
    }

    // Normal enable and disable, all off the main thread.
    do {
        let fake = Fake()
        let model = LaunchAtLogin(service: fake.service, availability: .available, record: { _, _ in })
        check(!model.canChange, "switch is disabled until the first status arrives")
        model.setEnabled(true)
        check(fake.registerCalls == 0 && !model.busy, "change before first status is ignored")
        model.refresh(); settle { model.status != nil }
        check(model.status == .notRegistered && !model.isOn && model.canChange, "first status shows off")
        model.setEnabled(true)
        check(model.busy && model.isOn && !model.canChange, "requested value shows at once and switch locks while busy")
        model.setEnabled(false)
        settle { !model.busy }
        check(fake.registerCalls == 1 && fake.unregisterCalls == 0, "second change while busy is ignored")
        check(model.status == .enabled && model.isOn && model.failure.isEmpty, "enable publishes enabled")
        model.setEnabled(true); settle { !model.busy }
        check(fake.registerCalls == 1, "enabling an enabled item does not register again")
        model.setEnabled(false); settle { !model.busy }
        check(fake.unregisterCalls == 1 && model.status == .notRegistered && !model.isOn, "disable unregisters")
        model.setEnabled(false); settle { !model.busy }
        check(fake.unregisterCalls == 1, "disabling an unregistered item does not unregister")
        check(fake.offMain, "every ServiceManagement call runs off main")
    }

    // Changes made in System Settings show after a refresh.
    do {
        let fake = Fake(); fake.status = .enabled
        let model = LaunchAtLogin(service: fake.service, availability: .available, record: { _, _ in })
        model.refresh(); settle { model.status != nil }
        check(model.isOn, "existing login item shows on")
        fake.lock.lock(); fake.status = .requiresApproval; fake.lock.unlock()
        model.refresh(); settle { model.status == .requiresApproval }
        check(!model.isOn && model.canChange, "item switched off in System Settings shows off")
        fake.lock.lock(); fake.status = .notRegistered; fake.lock.unlock()
        model.refresh(); settle { model.status == .notRegistered }
        check(!model.isOn, "item removed in System Settings shows off")
    }

    // Failures: the switch returns to the system's real state.
    do {
        let fake = Fake()
        fake.registerError = NSError(domain: "SMAppServiceErrorDomain", code: 22, userInfo: [NSLocalizedDescriptionKey: "Invalid argument"])
        var recorded: [(String, [String: String])] = []
        let model = LaunchAtLogin(service: fake.service, availability: .available, record: { recorded.append(($0, $1)) })
        model.refresh(); settle { model.status != nil }
        model.setEnabled(true); settle { !model.busy }
        let enables = recorded.filter { $0.0 == "login-item.enable" }
        check(enables.count == 1 && enables[0].1 == ["status": "notRegistered", "error": "SMAppServiceErrorDomain:22"], "diagnostics carry only the event, status and error code")
        check(recorded.first.map { $0.0 == "login-item.refresh" && $0.1 == ["status": "notRegistered", "changed": "true"] } == true, "refresh records only the status and whether it changed")
        check(!model.isOn && model.status == .notRegistered && model.failure.contains("未能开启") && model.canChange, "failed register reverts and explains")
        model.setEnabled(true)
        check(model.failure.isEmpty, "a new attempt clears the old failure")
        settle { !model.busy }
        check(!model.failure.isEmpty, "repeated failure explains again")
        model.refresh(); RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(!model.failure.isEmpty, "refresh with an unchanged status keeps the failure")
        fake.lock.lock(); fake.status = .enabled; fake.lock.unlock()
        model.refresh(); settle { model.status == .enabled }
        check(model.isOn && model.failure.isEmpty, "fixing it in System Settings clears the stale failure")
    }
    do {
        let fake = Fake()
        fake.registerError = NSError(domain: "SMAppServiceErrorDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        fake.statusAfterFailedRegister = .requiresApproval
        let model = LaunchAtLogin(service: fake.service, availability: .available, record: { _, _ in })
        model.refresh(); settle { model.status != nil }
        model.setEnabled(true); settle { !model.busy }
        check(model.status == .requiresApproval && !model.isOn && model.failure.isEmpty, "needs approval shows the approval hint, not a raw error")
        model.setEnabled(false); settle { !model.busy }
        check(fake.unregisterCalls == 1 && model.status == .notRegistered && model.failure.isEmpty, "a pending item can be removed")
        fake.lock.lock(); fake.status = .requiresApproval; fake.lock.unlock()
        model.refresh(); settle { model.status == .requiresApproval }
        fake.lock.lock(); fake.status = .enabled; fake.lock.unlock()
        model.refresh(); settle { model.status == .enabled }
        check(model.isOn, "approval in System Settings turns the switch on")
    }

    // A slow system service never blocks the main thread, and waiting refreshes coalesce.
    do {
        let fake = Fake()
        let gate = DispatchSemaphore(value: 0)
        fake.gate = gate
        let model = LaunchAtLogin(service: fake.service, availability: .available, record: { _, _ in })
        let began = ProcessInfo.processInfo.systemUptime
        model.refresh()
        for _ in 0..<50 { model.refresh() }
        check(ProcessInfo.processInfo.systemUptime - began < 0.05, "refresh returns at once while the service is slow")
        var mainTurnRan = false
        DispatchQueue.main.async { mainTurnRan = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(mainTurnRan, "main queue keeps running during a slow query")
        for _ in 0..<3 { gate.signal() }
        settle { model.status != nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        fake.lock.lock(); let calls = fake.statusCalls; fake.lock.unlock()
        check(calls <= 2, "51 refreshes during one slow query coalesce to at most one follow-up (\(calls))")
        fake.gate = nil
        for _ in 0..<3 { gate.signal() }
    }

    print("Launch at login: \(checks) checks passed")
}
