import AppKit

@main
@MainActor
enum CurtainMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        Log.openFile(at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Curtain/curtain.log"))
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--input-probe") {
            let seconds = args.dropFirst(index + 1).first.flatMap(Double.init) ?? 120
            InputProbe.verbose = args.contains("--verbose")
            InputProbe.run(seconds: min(max(seconds, 5), 600))
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = CurtainController()
        app.delegate = controller
        app.run()
        withExtendedLifetime(controller) {}
    }
}

/// Menu bar controller and curtain state machine.
///
///   open --close--> closed (gamma zero, sleep guard) --hardware input / menu--> unlocking
///   unlocking --auth ok--> open;  unlocking --20 s idle--> closed
///   any state --system lock / sleep / quit / signal / safety timeout--> open
///   cleanup refused after guardian F --> recovering --guardian exit--> open / process exit
@MainActor
final class CurtainController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum State: String { case open, closed, unlocking, recovering }

    private static let unlockIdleTimeout: TimeInterval = 20
    /// After the user cancels Touch ID, ignore hand movement for a while: cancelling means "not now".
    private static let cancelCooldown: TimeInterval = 3
    /// Right after closing, the hand that clicked the menu is still on the trackpad: input is
    /// swallowed but does not open the unlock screen yet.
    private static let closeGrace: TimeInterval = 2
    private var ignoreHardwareUntil = Date.distantPast
    /// Opened from the menu (e.g. over UU): synthetic input then also counts as activity,
    /// because remote keystrokes may not come from a hardware source.
    private var unlockFromMenuSession = false

    private enum SessionInput { case blocking, visualOnly, requiresUnlock }
    private var sessionInput = SessionInput.blocking

    private let blackout = GammaBlackout()
    private let sleepGuard = SleepGuard()
    private let unlockUI = UnlockUI()
    private var hardwareMonitor: HardwareActivityMonitor!
    /// Swallows physical input in protected sessions. Visual-only sessions use the passive monitor.
    private let inputGuard = InputGuard()
    private let recoveryWatchdog = RecoveryWatchdog()
    private let updater = Updater()
    private let permissionGuide = PermissionGuide()
    private let permissions = AccessibilityPermissionMonitor()
    private var lastIdleRestart = Date.distantPast
    private var sessionWatcher: SessionWatcher?
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var statusItem: NSStatusItem!
    private var closeItem: NSMenuItem!
    private var unlockItem: NSMenuItem!
    private var guardWarningItem: NSMenuItem!
    private var updateItem: NSMenuItem!
    private var aboutItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private weak var aboutPanel: NSWindow?
    private var safetyTimer: Timer?
    private var idleTimer: Timer?
    private var signals: [DispatchSourceSignal] = []
    private(set) var state = State.open

    /// Development-only upper bound for a closed curtain; `defaults write local.zjf.curtain devSafetyTimeoutSeconds 0` disables it.
    private var safetyTimeout: TimeInterval {
        UserDefaults.standard.object(forKey: "devSafetyTimeoutSeconds") as? Double ?? 0
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGHUP, SIG_IGN)
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    guard self.forceOpen(reason: "signal \(number)") else { return }
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signals.append(source)
        }
        hardwareMonitor = HardwareActivityMonitor { [weak self] type in
            self?.hardwareActivity(kind: "\(type.rawValue)",
                                   isClick: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type))
        }
        inputGuard.onGaveUp = { [weak self] in self?.inputBlockingLost() }
        inputGuard.onHardwareEvent = { [weak self] type in
            self?.hardwareActivity(kind: "\(type.rawValue)",
                                   isClick: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type))
        }
        unlockUI.onSuccess = { [weak self] method in self?.unlocked(method: method) }
        unlockUI.onActivity = { [weak self] fromHardware in
            // Agent input reaching the panel must not keep the screen lit past the idle timeout.
            guard let self, fromHardware || self.unlockFromMenuSession else { return }
            self.restartIdleTimer()
        }
        unlockUI.onCancel = { [weak self] reason in
            guard let self else { return }
            self.ignoreHardwareUntil = Date().addingTimeInterval(Self.cancelCooldown)
            self.relock(reason: "\(reason) cooldown=\(Self.cancelCooldown)s")
        }
        sessionWatcher = SessionWatcher { [weak self] reason in
            self?.forceOpen(reason: reason)
        }
        recoveryWatchdog.onFailure = { [weak self] in self?.forceOpen(reason: "watchdog-lost") }
        blackout.onFailure = { [weak self] in self?.forceOpen(reason: "gamma-protection-lost") }
        updater.canUpdate = { [weak self] in self?.state == .open }
        updater.onStateChange = { [weak self] in self?.refreshMenu() }
        permissionGuide.canPresent = { [weak self] in self?.state == .open && self?.updater.isBusy == false }
        permissions.onChange = { [weak self] trusted in
            guard let self else { return }
            self.refreshMenu()
            if self.state == .open { self.permissionGuide.refresh(trusted: trusted) }
            else if !trusted { self.inputBlockingLost() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.environmentChanged(reason: "display-configuration-changed", displaysChanged: true) }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.environmentChanged(reason: "active-space-changed", displaysChanged: false) }
        }
        buildStatusItem()
        permissions.start()
        if !permissions.isTrusted, !UserDefaults.standard.bool(forKey: "didShowAccessibilityGuide") {
            UserDefaults.standard.set(true, forKey: "didShowAccessibilityGuide")
            permissionGuide.show(trusted: false)
        }
        log("launched pid=\(getpid()) safetyTimeout=\(safetyTimeout)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        forceOpen(reason: "terminate")
        sessionWatcher?.invalidate()
        permissions.stop()
        permissionGuide.dismiss()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        log("terminated")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard forceOpen(reason: "terminate-request") else { return .terminateCancel }
        if updater.cancelForTermination({ NSApp.reply(toApplicationShouldTerminate: true) }) { return .terminateLater }
        return .terminateNow
    }

    // MARK: Menu

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        closeItem = NSMenuItem(title: String(localized: "Enable Privacy Screen"), action: #selector(closeFromMenu), keyEquivalent: "")
        unlockItem = NSMenuItem(title: String(localized: "Unlock…"), action: #selector(unlockFromMenu), keyEquivalent: "")
        [closeItem, unlockItem].forEach { $0.target = self; menu.addItem($0) }
        guardWarningItem = NSMenuItem(title: String(localized: "Local input blocking is unavailable"), action: nil, keyEquivalent: "")
        guardWarningItem.isEnabled = false
        menu.addItem(guardWarningItem)
        permissionItem = NSMenuItem(title: String(localized: "Allow Input Blocking…"), action: #selector(showPermissionGuide), keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)
        menu.addItem(.separator())
        aboutItem = NSMenuItem(title: String(localized: "About Curtain"), action: #selector(showAbout), keyEquivalent: "")
        updateItem = NSMenuItem(title: String(localized: "Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "")
        [aboutItem, updateItem].forEach { $0.target = self; menu.addItem($0) }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: String(localized: "Quit Curtain"), action: #selector(quit), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        closeItem.isEnabled = state == .open && !updater.isBusy
        unlockItem.isEnabled = state == .closed
        aboutItem.isEnabled = state == .open && !updater.isBusy
        permissionItem.isHidden = permissions.isTrusted
        permissionItem.isEnabled = !permissions.isTrusted && state == .open && !updater.isBusy
        updateItem.isEnabled = state == .open
        updateItem.title = updater.isBusy ? String(localized: "Show Update Window…") : String(localized: "Check for Updates…")
        guardWarningItem.isHidden = state == .open || inputGuard.isActive
        // Quitting restores the screen, so it needs the same authentication as unlocking.
        statusItem.menu?.items.last?.isEnabled = state == .open
        let symbol = state == .open ? "curtains.open" : "curtains.closed"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Curtain") {
            image.isTemplate = true
            statusItem.button?.image = image
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = state == .open ? "○" : "●"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        permissions.refresh()
        refreshMenu()
    }

    @objc private func closeFromMenu() {
        log("close-requested menu")
        close()
    }

    @objc private func unlockFromMenu() { beginUnlock(trigger: "menu") }

    @objc private func showAbout() {
        guard state == .open, !updater.isBusy else { return }
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let commit = Bundle.main.object(forInfoDictionaryKey: "CurtainCommit") as? String {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            options[.credits] = NSAttributedString(string: String(localized: "Commit \(commit)"), attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
            ])
        }
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options)
        // AppKit owns/reuses the standard panel. Retain only its identity; never iterate
        // NSApp.windows to hide utility UI, since that also contains NSStatusBarWindow.
        // Becoming key is asynchronous: capture the NSPanel created by this call instead.
        if aboutPanel == nil {
            aboutPanel = NSApp.windows.first { $0 is NSPanel && !existingWindows.contains(ObjectIdentifier($0)) }
        }
    }

    @objc private func checkForUpdates() {
        guard state == .open else { return }
        permissionGuide.dismiss()
        updater.checkForUpdates()
    }

    @objc private func showPermissionGuide() {
        permissions.refresh()
        guard !permissions.isTrusted else { return }
        permissionGuide.show(trusted: false)
    }

    @objc private func quit() {
        guard forceOpen(reason: "quit") else { return }
        NSApp.terminate(nil)
    }

    // MARK: Transitions

    private func setState(_ new: State, _ detail: String) {
        log("state \(state.rawValue) -> \(new.rawValue) \(detail)")
        state = new
        refreshMenu()
    }

    private func close() {
        guard state == .open, !updater.isBusy else { return }
        permissions.refresh()
        if permissions.isTrusted {
            startSession(visualOnly: false)
        } else if confirmVisualOnlySession() {
            startSession(visualOnly: true)
        }
    }

    private func startSession(visualOnly: Bool) {
        guard state == .open, !updater.isBusy else { return }
        permissionGuide.dismiss()
        aboutPanel?.orderOut(nil)
        BackdropArt.prepare() // render the unlock-screen wallpaper while nobody is waiting for it
        guard recoveryWatchdog.start() else {
            guard forceOpen(reason: "watchdog-start-failed") else { return }
            showCloseFailure(String(localized: "Recovery protection could not start. Reinstall Curtain and try again."))
            return
        }
        guard sleepGuard.acquire() else {
            guard forceOpen(reason: "sleep-guard-start-failed") else { return }
            showCloseFailure(String(localized: "Could not prevent display sleep. Try again later."))
            return
        }
        if visualOnly {
            guard hardwareMonitor.start() else {
                guard forceOpen(reason: "hardware-monitor-start-failed") else { return }
                showCloseFailure(String(localized: "Physical mouse wake is unavailable. Try again later."))
                return
            }
        } else if !inputGuard.setMode(.block) {
            guard forceOpen(reason: "input-guard-start-failed") else { return }
            if confirmVisualOnlySession() { startSession(visualOnly: true) }
            return
        }
        sessionInput = visualOnly ? .visualOnly : .blocking
        guard blackout.start() else {
            guard forceOpen(reason: "gamma-start-failed") else { return }
            if blackout.startFailure == .ownershipUnavailable {
                showCloseFailure(String(localized: "Another Curtain app or experiment may be controlling the displays. Close it and try again."))
            } else {
                showCloseFailure(String(localized: "Could not confirm that all displays are hidden. Display output has been restored. Check your external displays or display drivers."))
            }
            return
        }
        if safetyTimeout > 0 {
            safetyTimer = Timer.scheduledTimer(withTimeInterval: safetyTimeout, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.forceOpen(reason: "dev-safety-timeout") }
            }
        }
        ignoreHardwareUntil = Date().addingTimeInterval(Self.closeGrace)
        setState(.closed, "menu grace=\(Self.closeGrace)s")
    }

    private func confirmVisualOnlySession() -> Bool {
        permissions.refresh()
        let needsPermission = !permissions.isTrusted
        let alert = NSAlert()
        alert.messageText = String(localized: "Local input blocking is unavailable")
        alert.informativeText = String(localized: "Keys can reach the active app while the screen is black. To unlock a visual-only session, move the physical mouse or use Unlock in the Curtain menu.")
        if needsPermission { alert.addButton(withTitle: String(localized: "Allow Input Blocking…")) }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "Hide Screen Only"))
        NSApp.activate()
        let choice = alert.runModal()
        if needsPermission && choice == .alertFirstButtonReturn { showPermissionGuide() }
        let hideOnly: NSApplication.ModalResponse = needsPermission ? .alertThirdButtonReturn : .alertSecondButtonReturn
        guard choice == hideOnly else { return false }
        log("input-guard visual-only selected")
        return true
    }

    private func hardwareActivity(kind: String, isClick: Bool) {
        switch state {
        case .closed:
            guard Date() >= ignoreHardwareUntil else { return }
            beginUnlock(trigger: "hardware type=\(kind)")
        case .unlocking:
            if Date().timeIntervalSince(lastIdleRestart) > 1 { restartIdleTimer() }
            // The tap also sees clicks on Curtain's own controls; only clicks elsewhere retry Touch ID.
            if isClick, !unlockUI.controlsContainMouse() { unlockUI.hardwareClick() }
        case .open, .recovering:
            break
        }
    }

    private func inputBlockingLost() {
        guard sessionInput == .blocking, state == .closed || state == .unlocking else { return }
        sessionInput = .requiresUnlock
        idleTimer?.invalidate()
        idleTimer = nil
        inputGuard.stop()
        log("input-guard lost; authentication required")
        if state == .closed { beginUnlock(trigger: "input-guard-lost") }
        unlockUI.showInputBlockingWarning()
        refreshMenu()
    }

    private func beginUnlock(trigger: String) {
        guard state == .closed, !blackout.isProtectionFailed else { return }
        unlockFromMenuSession = trigger == "menu" || sessionInput == .requiresUnlock
        setState(.unlocking, trigger)
        let shown = unlockUI.show(autoBiometrics: !unlockFromMenuSession) { [weak self] in
            guard let self, self.state == .unlocking else { return false }
            guard self.unlockUI.displayLayoutIsCurrent else {
                self.ignoreHardwareUntil = Date().addingTimeInterval(Self.closeGrace)
                self.relock(reason: "display-configuration-changed-before-show", coverageChanged: true)
                return false
            }
            guard self.recoveryWatchdog.permitsUnlockPresentation() else {
                self.forceOpen(reason: "watchdog-presentation-denied")
                return false
            }
            self.blackout.stop() // backdrop already covers the desktop
            // Physical input reaches the unlock screen from now on; until here it stays swallowed,
            // so the waking click cannot land on an app hidden behind the backdrop.
            if self.sessionInput == .blocking, !self.inputGuard.setMode(.observe) { self.inputBlockingLost() }
            return true
        }
        if shown {
            restartIdleTimer()
        } else if state == .unlocking {
            if sessionInput == .requiresUnlock { recoverWithoutUnlockUI() }
            else { setState(.closed, "unlock-ui-unavailable") }
        }
    }

    private func restartIdleTimer() {
        guard state == .unlocking, sessionInput != .requiresUnlock else { return }
        lastIdleRestart = Date()
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.unlockIdleTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.relock(reason: "unlock-idle-timeout") }
        }
    }

    private func relock(reason: String, coverageChanged: Bool = false) {
        guard state == .unlocking else { return }
        idleTimer?.invalidate()
        idleTimer = nil
        if sessionInput == .blocking, !inputGuard.setMode(.block) { inputBlockingLost() }
        if sessionInput == .requiresUnlock {
            if coverageChanged { recoverWithoutUnlockUI() }
            return
        }
        guard blackout.start() else { // zero gamma before removing the backdrop
            forceOpen(reason: "gamma-relock-failed")
            return
        }
        unlockUI.hide()
        setState(.closed, reason)
    }

    /// The current backdrop cannot safely host authentication. Keep coverage during fault recovery.
    private func recoverWithoutUnlockUI() {
        setState(.recovering, "input-guard-lost unlock-coverage-unavailable")
        recoveryWatchdog.requestRecovery()
        if state == .recovering { _ = blackout.start() }
    }

    private func environmentChanged(reason: String, displaysChanged: Bool) {
        log("environment-change reason=\(reason) state=\(state.rawValue)")
        if state == .unlocking {
            // AppKit may also notify for a color/profile change; unchanged geometry still covers.
            if displaysChanged, unlockUI.displayLayoutIsCurrent { return }
            // Old frames/Space membership no longer prove coverage. Return to the display pipeline
            // before removing old windows; next wake builds the UI from a fresh screen snapshot.
            ignoreHardwareUntil = Date().addingTimeInterval(Self.closeGrace)
            relock(reason: reason, coverageChanged: true)
        } else if state == .closed, displaysChanged {
            blackout.refresh(reason: reason)
        }
    }

    private func showCloseFailure(_ detail: String) {
        log("close-failed \(detail)")
        let alert = NSAlert()
        alert.messageText = String(localized: "Could Not Enable Privacy Screen")
        alert.informativeText = detail
        alert.runModal()
    }

    private func unlocked(method: String) {
        guard state == .unlocking else { return }
        guard finishOpen() else { return }
        setState(.open, "unlocked method=\(method)")
    }

    @discardableResult
    private func forceOpen(reason: String) -> Bool {
        let wasOpen = state == .open
        guard finishOpen() else { return false }
        if !wasOpen { setState(.open, "forced reason=\(reason)") }
        return true
    }

    private func finishOpen() -> Bool {
        guard recoveryWatchdog.stop() else {
            idleTimer?.invalidate()
            idleTimer = nil
            safetyTimer?.invalidate()
            safetyTimer = nil
            if inputGuard.isActive { inputGuard.setMode(.block) }
            if state != .recovering { setState(.recovering, "watchdog-recovery-committed") }
            return false
        }
        idleTimer?.invalidate()
        idleTimer = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
        inputGuard.stop()
        hardwareMonitor?.stop()
        blackout.stop()
        if unlockUI.isShowing { unlockUI.hide() }
        BackdropArt.clear()
        sleepGuard.release()
        return true
    }
}
