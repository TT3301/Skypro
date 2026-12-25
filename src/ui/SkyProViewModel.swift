import AppKit
import Combine
import Foundation

enum MenuBarFillState: Equatable {
    case hollow
    case half
    case full
}

@MainActor
final class SkyProViewModel: ObservableObject {
    let appVersion: String = AppVersion.current
    static let currentDisclaimerVersion = 1
    private static let disclaimerAcceptedKey = "SDDisclaimerAcceptedVersion"

    @Published var disclaimerAccepted: Bool = {
        UserDefaults.standard.integer(forKey: "SDDisclaimerAcceptedVersion") >= 1
    }()
    @Published var showingDisclaimer = false

    var isDisclaimerVisible: Bool {
        !disclaimerAccepted || showingDisclaimer
    }

    @Published var screenRecordingReady = false
    @Published var accessibilityReady = false
    @Published var vhidReady = false
    @Published var allReady = false

    @Published var vhidBridgeOnline = false
    @Published var vhidKarabinerConnected = false
    @Published var vhidVersionMismatch = false

    @Published var mirrorEnabled = true
    @Published var vhidInputEnabled = true
    @Published var protectedWindows: Int32 = 0

    @Published var isDriverBusy = false
    @Published var isTestLabRunning = false
    @Published var toastMessage: String?
    @Published var toastTriggersUpdate = false

    @Published var availableUpdateVersion: String?
    @Published var availableUpdateURL: URL?
    @Published var availableUpdateAsset: ReleaseAsset?
    @Published var updateDownloadState: UpdateDownloadState = .idle
    @Published var isCheckingUpdates = false
    @Published var autoCheckUpdates: Bool = {
        let ud = UserDefaults.standard
        if ud.object(forKey: "SDAutoCheckUpdates") == nil { return true }
        return ud.bool(forKey: "SDAutoCheckUpdates")
    }()

    var onSnapshotUpdated: ((SkyProViewModel) -> Void)?
    var onUpdateReadyToPresent: (() -> Void)?
    var onDisclaimerAccepted: (() -> Void)?

    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private var isWindowVisible = true
    private var toastClearTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var testerLaunchObserver: NSObjectProtocol?
    private var testerTerminateObserver: NSObjectProtocol?
    private var didAutoCheckUpdates = false
    private nonisolated static let testerBundleID = "com.skypro.tester"
    private var pollTickCount = 0
    private var screenRecAuthPending = false
    private var tccProbeInFlight = false
    private var autoRestartTriggered = false
    private var hasNotifiedObserverOnce = false
    private let actionQueue = DispatchQueue(label: "com.skypro.ui.actions", qos: .userInitiated)

    private var l10n: L10n { L10n.shared }

    func start() {
        installTestLabObservers()
        refreshNow(forceNotify: true)
        reschedulePollTimerIfNeeded()
        scheduleAutoUpdateCheckIfNeeded()
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0
        toastClearTask?.cancel()
        updateTask?.cancel()
        downloadTask?.cancel()
        downloadTask = nil
        removeTestLabObservers()
        closeTestLab(silent: true)
        PermissionDockController.shared.dismiss()
    }

    private func installTestLabObservers() {
        removeTestLabObservers()
        let nc = NSWorkspace.shared.notificationCenter
        testerLaunchObserver = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.testerBundleID else { return }
            Task { @MainActor [weak self] in
                self?.syncTestLabRunningState()
            }
        }
        testerTerminateObserver = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.testerBundleID else { return }
            Task { @MainActor [weak self] in
                self?.syncTestLabRunningState()
            }
        }
    }

    private func removeTestLabObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = testerLaunchObserver {
            nc.removeObserver(obs)
            testerLaunchObserver = nil
        }
        if let obs = testerTerminateObserver {
            nc.removeObserver(obs)
            testerTerminateObserver = nil
        }
    }

    func syncTestLabRunningState() {
        let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: Self.testerBundleID)
            .contains { !$0.isTerminated }
        if isTestLabRunning != running {
            isTestLabRunning = running
        }
    }

    func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        reschedulePollTimerIfNeeded()
    }

    private func desiredPollInterval() -> TimeInterval {
        if !isWindowVisible {
            return 5.0 // Ultra-low-power background watchdog (0 SwiftUI updates when steady)
        }
        return allReady ? 1.5 : 0.6
    }

    private func reschedulePollTimerIfNeeded() {
        let target = desiredPollInterval()
        if pollTimer != nil && abs(currentPollInterval - target) < 0.05 {
            return
        }
        pollTimer?.invalidate()
        currentPollInterval = target
        let t = Timer.scheduledTimer(withTimeInterval: target, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
        t.tolerance = target * 0.25
        pollTimer = t
    }

    func refreshNow(forceNotify: Bool = false) {
        var snap = SkyProStatusSnapshot()
        sdCorePollSnapshot(&snap)

        let nextSR     = (snap.screenRecordingGranted != 0)
        let nextAX     = (snap.accessibilityGranted != 0)
        let nextOnline = (snap.vhidBridgeOnline != 0)
        let nextConn   = (snap.vhidKarabinerConnected != 0)
        let nextMis    = (snap.vhidVersionMismatch != 0)
        let nextVHID   = (snap.vhidReady != 0)
        let nextAll    = (snap.allPrerequisitesReady != 0)
        let nextMirror   = (snap.mirrorEnabled != 0)
        let nextInput    = (snap.vhidInputEnabled != 0)
        let nextProt     = snap.protectedWindows

        var chromeChanged = false

        // Diff-before-publish: never trigger SwiftUI redraws unless value actually changed
        if screenRecordingReady   != nextSR       { screenRecordingReady   = nextSR }
        if accessibilityReady     != nextAX       { accessibilityReady     = nextAX }
        if vhidBridgeOnline       != nextOnline   { vhidBridgeOnline       = nextOnline }
        if vhidKarabinerConnected != nextConn     { vhidKarabinerConnected = nextConn }
        if vhidVersionMismatch    != nextMis      { vhidVersionMismatch    = nextMis }
        if vhidReady              != nextVHID     { vhidReady              = nextVHID }
        if allReady               != nextAll      { allReady               = nextAll;      chromeChanged = true }
        if mirrorEnabled          != nextMirror   { mirrorEnabled          = nextMirror;   chromeChanged = true }
        if vhidInputEnabled       != nextInput    { vhidInputEnabled       = nextInput;    chromeChanged = true }
        if protectedWindows       != nextProt     { protectedWindows       = nextProt }
        // When hidden, workspace notifications keep the badge up to date.
        // Recheck on display or if either subscription is unavailable.
        if forceNotify || isWindowVisible || testerLaunchObserver == nil || testerTerminateObserver == nil {
            syncTestLabRunningState()
        }

        if chromeChanged {
            reschedulePollTimerIfNeeded()
        }
        if forceNotify || chromeChanged || !hasNotifiedObserverOnce {
            hasNotifiedObserverOnce = true
            onSnapshotUpdated?(self)
        }

        pollTickCount += 1
        if !screenRecordingReady && screenRecAuthPending && !autoRestartTriggered && !tccProbeInFlight && (pollTickCount % 4 == 0) {
            probeFreshScreenRecordingGrant()
        }
    }

    func acceptDisclaimer() {
        UserDefaults.standard.set(Self.currentDisclaimerVersion, forKey: Self.disclaimerAcceptedKey)
        disclaimerAccepted = true
        showingDisclaimer = false
        sdCoreLogMessage("disclaimer v\(Self.currentDisclaimerVersion) accepted")
        onSnapshotUpdated?(self)
        onDisclaimerAccepted?()
    }

    func openDisclaimer() {
        guard !showingDisclaimer else { return }
        showingDisclaimer = true
        onSnapshotUpdated?(self)
    }

    func closeDisclaimer() {
        guard disclaimerAccepted, showingDisclaimer else { return }
        showingDisclaimer = false
        onSnapshotUpdated?(self)
    }

    func manualRefresh() {
        refreshNow(forceNotify: true)
        if !screenRecordingReady && !autoRestartTriggered && !tccProbeInFlight {
            probeFreshScreenRecordingGrant()
        }
    }

    // MARK: - Built-In GitHub Release Checker & Multi-Threaded Downloader

    private func scheduleAutoUpdateCheckIfNeeded() {
        guard !didAutoCheckUpdates, autoCheckUpdates else { return }
        didAutoCheckUpdates = true
        updateTask = Task { @MainActor [weak self] in
            // Wait 2.5s after launch so startup stays instantaneous
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, self?.autoCheckUpdates == true else { return }
            self?.checkForUpdates(userInitiated: false)
        }
    }

    func setAutoCheckUpdates(_ enabled: Bool) {
        guard autoCheckUpdates != enabled else { return }
        autoCheckUpdates = enabled
        UserDefaults.standard.set(enabled, forKey: "SDAutoCheckUpdates")
        if !enabled {
            updateTask?.cancel()
            updateTask = nil
        }
        showToast(enabled
            ? l10n.s("已开启自动检查更新", "Auto update check enabled")
            : l10n.s("已关闭自动检查更新", "Auto update check disabled"))
    }

    func checkForUpdates(userInitiated: Bool) {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        if userInitiated {
            showToast(l10n.s("正在检查更新…", "Checking for updates…"), duration: 4.0)
        }

        let curVer = appVersion
        Task { [weak self] in
            let result = await Self.fetchLatestRelease(currentVersion: curVer)
            await MainActor.run {
                guard let self = self else { return }
                self.isCheckingUpdates = false

                switch result {
                case .updateAvailable(let asset):
                    let changed = (self.availableUpdateVersion != asset.version)
                    self.availableUpdateVersion = asset.version
                    self.availableUpdateURL = asset.releasePageURL
                    self.availableUpdateAsset = asset
                    if changed {
                        self.onSnapshotUpdated?(self)
                    }
                    sdCoreLogMessage("update available: v\(asset.version) (current v\(curVer), asset=\(asset.fileName), size=\(asset.expectedSize))")
                    if userInitiated {
                        self.presentUpdateAlert(asset: asset)
                    } else {
                        self.showToast(
                            self.l10n.s("发现 v\(asset.version)，点此下载", "v\(asset.version) available — download"),
                            duration: 5.0,
                            triggersUpdate: true
                        )
                    }

                case .upToDate:
                    if self.availableUpdateVersion != nil {
                        self.availableUpdateVersion = nil
                        self.availableUpdateURL = nil
                        self.availableUpdateAsset = nil
                        self.onSnapshotUpdated?(self)
                    }
                    if userInitiated {
                        self.showToast(
                            self.l10n.s("当前已是最新版本 (v\(curVer))", "You're up to date (v\(curVer))")
                        )
                    }

                case .failed(let reason):
                    sdCoreLogMessage("update check skipped/failed: \(reason)")
                    if userInitiated {
                        self.showToast(
                            self.l10n.s("检查更新失败，请稍后重试", "Update check failed")
                        )
                    }
                }
            }
        }
    }

    var isInstallingUpdate: Bool {
        if case .installing = updateDownloadState { return true }
        return false
    }

    func openUpdateDownloadPage() {
        let target = availableUpdateURL ?? ReleaseUpdater.releasesFallbackURL
        NSWorkspace.shared.open(target)
    }

    func startUpdateDownload() {
        switch updateDownloadState {
        case .downloading, .verifying, .installing:
            return
        case .downloaded:
            installDownloadedUpdate()
            return
        case .idle, .failed:
            break
        }

        guard let asset = availableUpdateAsset else {
            checkForUpdates(userInitiated: true)
            return
        }

        guard asset.expectedSize > 0,
              ReleaseUpdater.isAllowedAssetDownloadURL(asset.downloadURL) else {
            openUpdateDownloadPage()
            return
        }

        let ver = asset.version
        let initProgress = UpdateDownloadProgress(
            bytesReceived: 0,
            totalBytes: asset.expectedSize,
            bytesPerSecond: 0,
            activeThreads: ReleaseUpdater.defaultWorkerCount
        )
        setUpdateDownloadState(.downloading(version: ver, progress: initProgress))
        sdCoreLogMessage("starting multi-threaded update download: v\(ver) url=\(asset.downloadURL.absoluteString) size=\(asset.expectedSize)")

        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            let vmRef = self
            do {
                let (zipURL, shaVerified) = try await ReleaseUpdater.downloadAsset(
                    asset,
                    onProgress: { [weak vmRef] progress in
                        Task { @MainActor in
                            guard let vm = vmRef else { return }
                            if case .downloading(let activeVer, _) = vm.updateDownloadState, activeVer == ver {
                                vm.updateDownloadState = .downloading(version: ver, progress: progress)
                            }
                        }
                    },
                    onVerifying: { [weak vmRef] in
                        Task { @MainActor in
                            guard let vm = vmRef else { return }
                            if case .downloading(let activeVer, _) = vm.updateDownloadState, activeVer == ver {
                                vm.setUpdateDownloadState(.verifying(version: ver))
                            }
                        }
                    }
                )
                await MainActor.run {
                    guard let self = self else { return }
                    self.downloadTask = nil
                    self.setUpdateDownloadState(.downloaded(version: ver, zipURL: zipURL, sha256Verified: shaVerified))
                    sdCoreLogMessage("update downloaded: v\(ver) path=\(zipURL.path) sha256=\(shaVerified ? 1 : 0)")
                    self.showToast(
                        self.l10n.s("v\(ver) 已下载完成，可一键安装重启", "v\(ver) downloaded — ready to install"),
                        duration: 5.0
                    )
                    self.onUpdateReadyToPresent?()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self = self else { return }
                    self.downloadTask = nil
                    self.setUpdateDownloadState(.idle)
                    self.showToast(self.l10n.s("已取消下载", "Download canceled"))
                }
            } catch {
                let detail = error.localizedDescription
                await MainActor.run {
                    guard let self = self else { return }
                    self.downloadTask = nil
                    sdCoreLogMessage("update download failed v\(ver): \(detail)")
                    self.setUpdateDownloadState(.failed(version: ver, message: detail))
                }
            }
        }
    }

    func cancelUpdateDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        if case .downloading = updateDownloadState {
            setUpdateDownloadState(.idle)
        } else if case .verifying = updateDownloadState {
            setUpdateDownloadState(.idle)
        }
    }

    func dismissUpdateCard() {
        guard !updateDownloadState.isBusy else { return }
        setUpdateDownloadState(.idle)
    }

    func revealDownloadedUpdate() {
        guard case .downloaded(_, let zipURL, _) = updateDownloadState else { return }
        NSWorkspace.shared.activateFileViewerSelecting([zipURL])
    }

    func installDownloadedUpdate() {
        guard case .downloaded(let ver, let zipURL, _) = updateDownloadState else { return }
        setUpdateDownloadState(.installing(version: ver))
        showToast(l10n.s("正在解压并更新到 v\(ver)…", "Installing v\(ver)…"), duration: 10.0)

        actionQueue.async { [weak self] in
            do {
                let outcome = try ReleaseUpdater.installDownloadedZipAndRelaunch(zipURL: zipURL)
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    switch outcome {
                    case .relaunching:
                        sdCoreLogMessage("update v\(ver) staged — terminating to relaunch")
                        self.showToast(self.l10n.s("更新就绪，正在重启 Skypro…", "Restarting Skypro…"), duration: 3.0)
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        NSApp.terminate(nil)
                    case .revealInFinder(let url):
                        self.setUpdateDownloadState(.downloaded(version: ver, zipURL: url, sha256Verified: true))
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        self.showToast(
                            self.l10n.s("无应用目录写权限，已定位安装包请手动拖入 /Applications", "Reveal in Finder — drag Skypro.app to /Applications"),
                            duration: 6.0
                        )
                    }
                }
            } catch {
                let detail = error.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    sdCoreLogMessage("update install failed v\(ver): \(detail)")
                    self.setUpdateDownloadState(.failed(version: ver, message: detail))
                }
            }
        }
    }

    private func setUpdateDownloadState(_ next: UpdateDownloadState) {
        let prevShowsCard = updateDownloadState.showsCard
        let prevCaseChanged: Bool
        switch (updateDownloadState, next) {
        case (.downloading, .downloading):
            prevCaseChanged = false
        default:
            prevCaseChanged = (updateDownloadState != next)
        }
        updateDownloadState = next
        if prevShowsCard != next.showsCard || prevCaseChanged {
            onSnapshotUpdated?(self)
        }
    }

    private func presentUpdateAlert(asset: ReleaseAsset) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.s("发现 Skypro 新版本 v\(asset.version)", "Skypro v\(asset.version) is Available")
        let sizeMB = asset.expectedSize > 0
            ? String(format: " (%.1f MB)", Double(asset.expectedSize) / (1024.0 * 1024.0))
            : ""
        alert.informativeText = l10n.s(
            "当前版本为 v\(appVersion)，将使用内置多线程引擎直接下载安装包\(sizeMB)并校验 SHA-256。",
            "You are running v\(appVersion). Download v\(asset.version)\(sizeMB) directly with the built-in multi-threaded updater."
        )
        alert.addButton(withTitle: l10n.s("立即下载", "Download Now"))
        alert.addButton(withTitle: l10n.s("稍后", "Later"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            onUpdateReadyToPresent?()
            startUpdateDownload()
        }
    }

    private enum UpdateCheckResult: Sendable {
        case updateAvailable(ReleaseAsset)
        case upToDate
        case failed(String)
    }

    private nonisolated static func fetchLatestRelease(currentVersion: String) async -> UpdateCheckResult {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: ReleaseUpdater.latestReleaseAPIURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Skypro/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return .failed("non-http response")
            }
            if http.statusCode == 404 {
                return .upToDate
            }
            guard (200...299).contains(http.statusCode) else {
                return .failed("http \(http.statusCode)")
            }
            if let asset = try ReleaseUpdater.parseReleaseJSON(data, currentVersion: currentVersion) {
                return .updateAvailable(asset)
            }
            return .upToDate
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Fresh TCC Probe

    private nonisolated static func checkFreshScreenRecordingSync() -> Bool {
        guard let execPath = Bundle.main.executablePath else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: execPath)
        p.arguments = ["--check-tcc"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let out = String(data: data, encoding: .utf8), out.contains("sr=1") {
                return true
            }
        } catch {}
        return false
    }

    private func probeFreshScreenRecordingGrant() {
        tccProbeInFlight = true
        actionQueue.async { [weak self] in
            let freshSR = Self.checkFreshScreenRecordingSync()
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.tccProbeInFlight = false
                if freshSR && !self.screenRecordingReady && !self.autoRestartTriggered {
                    self.autoRestartTriggered = true
                    self.showToast(
                        self.l10n.s("检测到屏幕录制已授权，正在重启生效…", "Screen Recording granted, restarting…"),
                        duration: 2.0
                    )
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    self.restartApp()
                }
            }
        }
    }

    func showToast(_ message: String, duration: TimeInterval = 3.5, triggersUpdate: Bool = false) {
        let wasVisible = !(toastMessage ?? "").isEmpty
        let changed = (toastMessage != message)
        if changed {
            toastMessage = message
        }
        if toastTriggersUpdate != triggersUpdate {
            toastTriggersUpdate = triggersUpdate
        }
        if !wasVisible || changed {
            onSnapshotUpdated?(self)
        }
        sdCoreLogMessage("ui: \(message)")
        toastClearTask?.cancel()
        toastClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            self.toastMessage = nil
            self.toastTriggersUpdate = false
            self.onSnapshotUpdated?(self)
        }
    }

    // MARK: - Feature Toggles

    func setMirrorEnabled(_ enabled: Bool) {
        guard allReady else { return }
        sdCoreSetMirrorEnabled(enabled)
        refreshNow(forceNotify: true)
    }

    func setVHIDInputEnabled(_ enabled: Bool) {
        guard allReady else { return }
        sdCoreSetVHIDInputEnabled(enabled)
        refreshNow(forceNotify: true)
    }

    var isProtectionActive: Bool {
        allReady && (mirrorEnabled || vhidInputEnabled)
    }

    var menuBarFillState: MenuBarFillState {
        guard allReady else { return .hollow }
        let coreCount = (mirrorEnabled ? 1 : 0) + (vhidInputEnabled ? 1 : 0)
        if coreCount >= 2 { return .full }
        if coreCount == 1 { return .half }
        return .hollow
    }

    func setAllProtectionEnabled(_ enabled: Bool) {
        guard allReady else { return }
        sdCoreSetMirrorEnabled(enabled)
        sdCoreSetVHIDInputEnabled(enabled)
        refreshNow(forceNotify: true)
    }

    func toggleAllProtection() {
        setAllProtectionEnabled(!isProtectionActive)
    }

    // MARK: - Permissions (with System Settings Docked Drag Helper)

    private nonisolated static func shouldClearStaleTCCEntry() -> Bool {
        // Avoid wiping a valid /Applications/Skypro.app grant if the user accidentally
        // launched a second copy from Downloads/Desktop.
        let canonical = URL(fileURLWithPath: "/Applications/Skypro.app").resolvingSymlinksInPath().path
        let current = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        if current.caseInsensitiveCompare(canonical) == .orderedSame { return true }
        return !FileManager.default.fileExists(atPath: canonical)
    }

    private nonisolated static func clearStaleTCCEntry(service: String) {
        guard shouldClearStaleTCCEntry(),
              let bid = Bundle.main.bundleIdentifier, !bid.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bid]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            sdCoreLogMessage("tccutil reset \(service) \(bid) rc=\(p.terminationStatus)")
        } catch {
            sdCoreLogMessage("tccutil reset \(service) failed: \(error.localizedDescription)")
        }
    }

    func authorizeScreenRecording() {
        screenRecAuthPending = true
        let alreadyGranted = CGPreflightScreenCaptureAccess()
        actionQueue.async { [weak self] in
            if !alreadyGranted {
                // Check fresh child-process TCC state first: if the user already granted permission
                // and just hasn't restarted yet, restart immediately and never reset their grant.
                if Self.checkFreshScreenRecordingSync() {
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        self.autoRestartTriggered = true
                        self.showToast(
                            self.l10n.s("屏幕录制已授权，正在重启生效…", "Screen Recording granted, restarting…"),
                            duration: 2.0
                        )
                        self.restartApp()
                    }
                    return
                }
                Self.clearStaleTCCEntry(service: "ScreenCapture")
            }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                sdCoreRequestScreenRecordingPermission()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
                PermissionDockController.shared.show(for: .screenRecording) { [weak self] in
                    guard let self = self else { return }
                    self.refreshNow(forceNotify: true)
                    self.showToast(self.l10n.s("屏幕录制权限已就绪", "Screen Recording ready"))
                }
                self.showToast(self.l10n.s("请把 Skypro 拖入上方列表并开启", "Drag Skypro into the list above and enable it"))
            }
        }
    }

    func authorizeAccessibility() {
        actionQueue.async { [weak self] in
            if !AXIsProcessTrusted() {
                Self.clearStaleTCCEntry(service: "Accessibility")
            }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                sdCoreRequestAccessibilityPermission()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
                PermissionDockController.shared.show(for: .accessibility) { [weak self] in
                    guard let self = self else { return }
                    self.refreshNow(forceNotify: true)
                    self.showToast(self.l10n.s("辅助功能权限已就绪", "Accessibility ready"))
                }
                self.showToast(self.l10n.s("请把 Skypro 拖入上方列表并开启", "Drag Skypro into the list above and enable it"))
            }
        }
    }

    func openDriverExtensionSettings() {
        if let u1 = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
           NSWorkspace.shared.open(u1) {
            return
        }
        if let u2 = URL(string: "x-apple.systempreferences:com.apple.preference.security?General") {
            NSWorkspace.shared.open(u2)
        }
    }

    // MARK: - Kernel Virtual HID Install / Activate / Complete Uninstall

    var driverActionTitle: String {
        if vhidBridgeOnline && vhidKarabinerConnected && !vhidVersionMismatch {
            return l10n.s("去授权", "Approve")
        }
        if vhidBridgeOnline && vhidKarabinerConnected && vhidVersionMismatch {
            return l10n.s("重装", "Reinstall")
        }
        return l10n.s("一键安装", "Install")
    }

    var driverSubStatus: String {
        if vhidReady {
            return l10n.s("DriverKit 内核虚拟键鼠已就绪", "DriverKit virtual HID ready")
        }
        if vhidBridgeOnline && vhidKarabinerConnected && !vhidVersionMismatch {
            return l10n.s("已安装 · 请在系统设置允许驱动程序扩展", "Installed · approve in Driver Extensions")
        }
        if vhidBridgeOnline && vhidKarabinerConnected && vhidVersionMismatch {
            return l10n.s("版本不匹配 · 需重新安装 v9.0.0", "Version mismatch · reinstall v9.0.0")
        }
        return l10n.s("离线内置驱动 · 免关 SIP 一键安装", "Bundled offline driver · SIP stays on")
    }

    func installOrAuthorizeVHID() {
        guard !isDriverBusy else { return }
        isDriverBusy = true

        let mgrPath = "/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
        let mgrExists = FileManager.default.isExecutableFile(atPath: mgrPath)
        let shouldOnlyActivate = mgrExists && vhidBridgeOnline && vhidKarabinerConnected && !vhidVersionMismatch

        if shouldOnlyActivate {
            showToast(l10n.s("正在请求激活 DriverKit 驱动扩展…", "Activating DriverKit extension…"), duration: 6.0)
            actionQueue.async { [weak self] in
                _ = Self.runKarabinerManager("activate")
                usleep(700_000)
                sdCoreProbeVHIDNow()
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.isDriverBusy = false
                    self.refreshNow(forceNotify: true)
                    if self.vhidReady {
                        self.showToast(self.l10n.s("内核虚拟 HID 驱动已就绪", "Kernel Virtual HID ready"))
                    } else {
                        self.openDriverExtensionSettings()
                        self.showToast(self.l10n.s(
                            "请在系统设置 → 登录项与扩展 → 驱动程序扩展中允许",
                            "Approve in System Settings → Login Items & Extensions → Driver Extensions"
                        ))
                    }
                }
            }
            return
        }

        guard let scriptPath = Self.findBundledPrivilegedScript("install_vhid.sh") else {
            isDriverBusy = false
            showToast(l10n.s("未找到内置安装脚本 install_vhid.sh", "Bundled install_vhid.sh not found"))
            return
        }

        let installArgs: [String] = vhidVersionMismatch
            ? ["--skip-activate", "--reinstall-driver"]
            : ["--skip-activate"]
        showToast(l10n.s("请在系统弹窗中授权安装内核驱动…", "Approve admin prompt to install kernel driver…"), duration: 15.0)
        let promptStr = l10n.s(
            "Skypro 需要管理员权限安装 Karabiner 内核虚拟 HID 驱动与后台服务",
            "Skypro needs administrator privileges to install the Karabiner Kernel Virtual HID driver"
        )
        actionQueue.async { [weak self] in
            let (rc, errStr) = Self.runPrivilegedScript(
                scriptPath: scriptPath,
                args: installArgs,
                prompt: promptStr
            )
            if rc != 0 {
                sdCoreLogMessage("one-click vhid install failed rc=\(rc) err=\(errStr)")
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.isDriverBusy = false
                    let canceled = errStr.contains("-128") || errStr.contains("User canceled")
                    self.showToast(canceled
                        ? self.l10n.s("已取消驱动安装", "Driver installation canceled")
                        : self.l10n.s("驱动安装失败，可复制日志排查", "Driver install failed — copy logs for details"))
                }
                return
            }

            _ = Self.runKarabinerManager("activate")
            usleep(900_000)
            sdCoreProbeVHIDNow()

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isDriverBusy = false
                self.refreshNow(forceNotify: true)
                if self.vhidReady {
                    self.showToast(self.l10n.s("内核虚拟 HID 驱动安装并激活成功", "Kernel Virtual HID installed & activated"))
                } else {
                    self.openDriverExtensionSettings()
                    self.showToast(self.l10n.s("安装完成，请在系统设置允许驱动程序扩展", "Installed — approve in Driver Extensions"))
                }
            }
        }
    }

    func requestUninstallVHID() {
        guard !isDriverBusy else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.s("确认卸载 Skypro 内核驱动组件？", "Uninstall Skypro Kernel Driver Components?")
        alert.informativeText = l10n.s(
            """
            将停用并清理 Skypro 安装的驱动组件：
            • Skypro 的随机 UUID 与历史 LaunchDaemon 后台服务
            • 安装期 UUID 支持目录、桥接程序、Socket 与守护日志
            • 若 Karabiner-DriverKit-VirtualHIDDevice 由 Skypro 安装，将一并停用并卸载；若检测到已有独立 Karabiner 安装，则会保留

            卸载后 Skypro 将锁定功能，直到重新安装内核驱动。
            """,
            """
            This will deactivate and remove the driver components installed by Skypro:
            • Skypro's UUID & legacy LaunchDaemons
            • UUID support directory, bridge binary, socket, and daemon logs
            • Karabiner-DriverKit-VirtualHIDDevice is deactivated and removed only if Skypro installed it; an existing standalone Karabiner installation is preserved

            Skypro will lock until the kernel driver is reinstalled.
            """
        )
        alert.addButton(withTitle: l10n.s("确认卸载", "Uninstall"))
        alert.addButton(withTitle: l10n.s("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !isDriverBusy else { return }

        guard let scriptPath = Self.findBundledPrivilegedScript("uninstall_vhid.sh") else {
            showToast(l10n.s("未找到内置卸载脚本 uninstall_vhid.sh", "Bundled uninstall_vhid.sh not found"))
            return
        }

        isDriverBusy = true
        sdCoreForceLockAndClearMirrors()
        refreshNow(forceNotify: true)
        showToast(l10n.s("正在卸载 Skypro 驱动组件…", "Uninstalling Skypro driver components…"), duration: 15.0)
        let promptStr = l10n.s(
            "Skypro 需要管理员权限卸载其内核虚拟 HID 驱动组件与后台服务",
            "Skypro needs administrator privileges to uninstall its Kernel Virtual HID driver components and background services"
        )

        actionQueue.async { [weak self] in
            // Pass --driver-only so in-app uninstall keeps the live app's logs, control socket,
            // and language/update preferences intact while removing all driver & daemon components.
            let (rc, errStr) = Self.runPrivilegedScript(
                scriptPath: scriptPath,
                args: ["--driver-only"],
                prompt: promptStr
            )
            if rc == 0 {
                sdCoreProbeVHIDNow()
            } else {
                // Canceled/denied admin auth or script failure: roll back the force-lock latch
                // so live readiness can reopen the gate if the driver is still intact.
                sdCoreReleaseForceLock()
                sdCoreProbeVHIDNow()
            }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isDriverBusy = false
                self.refreshNow(forceNotify: true)
                if rc == 0 {
                    self.showToast(self.l10n.s("Skypro 驱动组件与残留已卸载", "Skypro driver components and leftovers removed"))
                } else {
                    sdCoreLogMessage("one-click vhid uninstall failed rc=\(rc) err=\(errStr)")
                    let canceled = errStr.contains("-128") || errStr.contains("User canceled")
                    self.showToast(canceled
                        ? self.l10n.s("已取消卸载", "Uninstall canceled")
                        : self.l10n.s("卸载失败，可复制日志排查", "Uninstall failed — copy logs for details"))
                }
            }
        }
    }

    // MARK: - Logs & App Lifecycle

    func copyRecentLogs() {
        guard let cstr = sdCoreLogFilePath(), cstr[0] != 0 else {
            showToast(l10n.s("暂无运行日志", "No logs available"))
            return
        }
        let logPath = String(cString: cstr)
        actionQueue.async { [weak self] in
            let url = URL(fileURLWithPath: logPath)
            var text = ""
            if let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                let size = (try? handle.seekToEnd()) ?? 0
                let maxBytes: UInt64 = 64 * 1024
                let offset = size > maxBytes ? (size - maxBytes) : 0
                try? handle.seek(toOffset: offset)
                if let data = try? handle.readToEnd(), !data.isEmpty {
                    let str = String(decoding: data, as: UTF8.self)
                    if offset > 0, let nl = str.firstIndex(of: "\n") {
                        text = String(str[str.index(after: nl)...])
                    } else {
                        text = str
                    }
                }
            }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.showToast(self.l10n.s("当前日志为空", "Log file is empty"))
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    self.showToast(self.l10n.s("已复制运行日志到剪贴板", "Logs copied to clipboard"))
                }
            }
        }
    }

    func openPrivateLog() {
        guard let cstr = sdCoreLogFilePath(), cstr[0] != 0 else { return }
        let url = URL(fileURLWithPath: String(cString: cstr))
        NSWorkspace.shared.open(url)
    }

    func toggleTestLab() {
        syncTestLabRunningState()
        if isTestLabRunning {
            closeTestLab(silent: false)
        } else {
            openTestLab()
        }
    }

    func closeTestLab(silent: Bool = false) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: Self.testerBundleID)
        var closingPids: [pid_t] = []
        for app in apps where !app.isTerminated {
            closingPids.append(app.processIdentifier)
            if !app.terminate() {
                app.forceTerminate()
            }
        }
        if isTestLabRunning {
            isTestLabRunning = false
        }
        if !silent && !closingPids.isEmpty {
            let pidSet = Set(closingPids)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: Self.testerBundleID)
                where !app.isTerminated && pidSet.contains(app.processIdentifier) {
                    app.forceTerminate()
                }
                self?.syncTestLabRunningState()
            }
        }
    }

    func openTestLab() {
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: Self.testerBundleID)
            .first(where: { !$0.isTerminated })
        if let app = existing {
            app.activate(options: [.activateIgnoringOtherApps])
            isTestLabRunning = true
            return
        }

        let fm = FileManager.default
        let bundleURL = Bundle.main.bundleURL
        let candidates: [URL] = [
            bundleURL.appendingPathComponent("Contents/Helpers/SkyproTester.app"),
            URL(fileURLWithPath: "/Applications/SkyproTester.app")
        ]
        guard let target = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
            showToast(l10n.s("未找到测试工具 SkyproTester.app", "SkyproTester.app not found"))
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        var env: [String: String] = ["SKYPRO_PARENT_PID": String(getpid())]
        if let cSock = sdCoreControlSocketPath(), cSock[0] != 0 {
            env["SKYPRO_CONTROL_SOCK"] = String(cString: cSock)
        }
        for key in ["SKYPRO_E2E_TARGET_LOG", "SKYDRIVER_E2E_TARGET_LOG"] {
            if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
                env[key] = value
            }
        }
        cfg.environment = env
        NSWorkspace.shared.openApplication(at: target, configuration: cfg) { [weak self] app, err in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let err = err {
                    self.syncTestLabRunningState()
                    self.showToast(self.l10n.s("启动测试窗口失败: \(err.localizedDescription)", "Failed to open Test Lab"))
                } else if app != nil {
                    self.isTestLabRunning = true
                }
            }
        }
    }

    func restartApp() {
        let bundlePath = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Non-Main Helpers

    // Only resolve root-executed scripts strictly inside Bundle.main.resourceURL (no cwd/parent fallback,
    // no symlink escape out of the app bundle).
    nonisolated static func findBundledPrivilegedScript(_ filename: String) -> String? {
        guard !filename.contains("/"), !filename.contains(".."),
              let resURL = Bundle.main.resourceURL else { return nil }
        let candURL = resURL.appendingPathComponent(filename)
        let fm = FileManager.default
        guard fm.fileExists(atPath: candURL.path) else { return nil }
        // Refuse symlinks and verify resolved path remains strictly inside Bundle.main.resourceURL
        if let attrs = try? fm.attributesOfItem(atPath: candURL.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return nil
        }
        let realRes = resURL.resolvingSymlinksInPath().path
        let realCand = candURL.resolvingSymlinksInPath().path
        let prefix = realRes.hasSuffix("/") ? realRes : (realRes + "/")
        guard realCand.hasPrefix(prefix) else { return nil }
        return realCand
    }

    nonisolated static func runKarabinerManager(_ arg: String) -> Int32 {
        let mgr = "/Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager"
        guard FileManager.default.isExecutableFile(atPath: mgr) else { return -1 }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: mgr)
        p.arguments = [arg]
        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { proc in
            sdCoreLogMessage("karabiner manager (\(arg)) exited rc=\(proc.terminationStatus)")
            sem.signal()
        }
        do {
            try p.run()
            let waited = sem.wait(timeout: .now() + 3.0)
            return (waited == .success && !p.isRunning) ? p.terminationStatus : 0
        } catch {
            sdCoreLogMessage("karabiner manager (\(arg)) failed: \(error.localizedDescription)")
            return -1
        }
    }

    private nonisolated static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func runPrivilegedScript(scriptPath: String, args: [String], prompt: String) -> (Int32, String) {
        let shParts = ["/bin/bash", scriptPath] + args
        let shCmd = shParts.map(shellSingleQuote).joined(separator: " ")

        // Pass shCmd and prompt via AppleScript argv rather than string interpolation
        // so quotes, backslashes, or newlines can never break out into AppleScript.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with administrator privileges with prompt (item 2 of argv)",
            "-e", "end run",
            "--", shCmd, prompt
        ]
        let errPipe = Pipe()
        p.standardError = errPipe
        do {
            try p.run()
            // Drain stderr while osascript can still write; a full pipe prevents it from exiting.
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let errStr = String(decoding: data, as: UTF8.self)
            return (p.terminationStatus, errStr)
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
