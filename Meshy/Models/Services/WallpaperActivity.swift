//
//  WallpaperActivity.swift
//  Meshy
//

import AppKit
import Darwin

/// Decides, for one wallpaper window, whether it should be drawing and how often. One place for
/// every reason to stop (another app full screen, the window fully covered, the displays asleep)
/// and to slow down (the screen's refresh rate, Low Power Mode, a hot Mac), so Fluid, Flow and
/// videos behave the same and low-end Macs don't spend their GPU on a wallpaper nobody sees.
@MainActor
final class WallpaperActivity {
    struct State: Equatable {
        var isPaused = false
        /// Upper limit for the wallpaper's frame rate; the user's setting applies below it.
        var maxFramesPerSecond = 60
    }

    /// Frame rate cap in Low Power Mode or when the Mac is hot.
    static let reducedFramesPerSecond = 20
    /// The window must stay covered this long before pausing: occlusion flickers while windows
    /// animate over the desktop.
    private static let occlusionDelay: TimeInterval = 1

    private(set) var state = State()
    var onChange: ((State) -> Void)? {
        didSet { onChange?(state) }
    }

    private weak var window: NSWindow?
    private let screenID: String
    private var isOccluded = false
    private var screensAsleep = false
    private var occlusionWork: DispatchWorkItem?
    private var screenSharingTimer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(window: NSWindow, screenID: String) {
        self.window = window
        self.screenID = screenID
        UserDefaults.standard.register(defaults: [
            "pauseOnGameMode": true,
            "pauseOnScreenSharing": true
        ])

        let workspace = NSWorkspace.shared.notificationCenter
        // Another app going (or leaving) full screen.
        observe(workspace, [NSWorkspace.didActivateApplicationNotification,
                            NSWorkspace.didDeactivateApplicationNotification,
                            NSWorkspace.activeSpaceDidChangeNotification]) { $0.update() }
        observe(workspace, [NSWorkspace.screensDidSleepNotification]) { $0.screensAsleep = true; $0.update() }
        observe(workspace, [NSWorkspace.screensDidWakeNotification]) { $0.screensAsleep = false; $0.update() }
        observe(NotificationCenter.default, [NSWindow.didChangeOcclusionStateNotification]) { $0.occlusionDidChange() }
        observe(NotificationCenter.default, [NSApplication.didChangeScreenParametersNotification,
                                             .NSProcessInfoPowerStateDidChange,
                                             ProcessInfo.thermalStateDidChangeNotification,
                                             ScreenCaptureMonitor.didChangeNotification]) { $0.update() }
        update()
    }

    func invalidate() {
        observers.forEach { center, token in center.removeObserver(token) }
        observers = []
        occlusionWork?.cancel()
        screenSharingTimer?.invalidate()
        screenSharingTimer = nil
        onChange = nil
    }

    /// Re-evaluates everything (also called when the pause settings change).
    func update() {
        let pauseOnGameMode = UserDefaults.standard.bool(forKey: "pauseOnGameMode")
        let pauseOnScreenSharing = UserDefaults.standard.bool(forKey: "pauseOnScreenSharing")
        updateScreenSharingTimer(enabled: pauseOnScreenSharing && !screensAsleep)

        var next = State()
        next.isPaused = screensAsleep || isOccluded
            || (pauseOnGameMode && GameMode.isOtherAppFullScreen(on: screenID))
            || (pauseOnScreenSharing && ScreenSharing.isActive(on: screenID))
        next.maxFramesPerSecond = Self.maxFramesPerSecond(on: screen)
        guard next != state else { return }
        state = next
        onChange?(next)
    }

    private func updateScreenSharingTimer(enabled: Bool) {
        ScreenCaptureMonitor.shared.setEnabled(enabled)
        if enabled, screenSharingTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.update()
                }
            }
            timer.tolerance = 1
            screenSharingTimer = timer
        } else if !enabled, let timer = screenSharingTimer {
            timer.invalidate()
            screenSharingTimer = nil
        }
    }

    private var screen: NSScreen? {
        NSScreen.screens.first { $0.uuidString == screenID }
    }

    /// The screen's refresh rate (no point drawing 120 fps on a 60 Hz display), lowered in Low
    /// Power Mode or when macOS reports the Mac running hot.
    static func maxFramesPerSecond(on screen: NSScreen?) -> Int {
        let refreshRate = max(screen?.maximumFramesPerSecond ?? 60, 1)
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            return min(refreshRate, reducedFramesPerSecond)
        }
        return refreshRate
    }

    /// Whether any connected screen refreshes faster than 60 Hz (Settings only offers 120 fps then).
    static var anyScreenAbove60Hz: Bool {
        NSScreen.screens.contains { $0.maximumFramesPerSecond > 60 }
    }

    /// Pauses only once the window has stayed covered for a moment; resumes right away.
    private func occlusionDidChange() {
        guard let window else { return }
        let visible = window.occlusionState.contains(.visible)
        occlusionWork?.cancel()
        if visible {
            isOccluded = false
            update()
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, let window = self.window, !window.occlusionState.contains(.visible) else { return }
                self.isOccluded = true
                self.update()
            }
            occlusionWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.occlusionDelay, execute: work)
        }
    }

    private func observe(_ center: NotificationCenter, _ names: [Notification.Name],
                         _ handler: @escaping @MainActor (WallpaperActivity) -> Void) {
        for name in names {
            let object: AnyObject? = name == NSWindow.didChangeOcclusionStateNotification ? window : nil
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
            observers.append((center, token))
        }
    }
}

/// Detects another app covering a whole screen (games, full-screen video).
enum GameMode {
    static func isOtherAppFullScreen(on screenID: String?) -> Bool {
        guard let screen = NSScreen.screens.first(where: { $0.uuidString == screenID }) ?? NSScreen.main,
              let primaryScreen = NSScreen.screens.first else { return false }
        // CGWindow bounds use a top-left origin relative to the primary screen.
        let screenRect = CGRect(
            x: screen.frame.minX,
            y: primaryScreen.frame.maxY - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []

        for window in windowList {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32, pid != ownPID,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let layer = window[kCGWindowLayer as String] as? Int, layer == 0, // normal windows only
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
            else { continue }
            let windowRect = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0,
                                    width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            if windowRect.insetBy(dx: -1, dy: -1).contains(screenRect) {
                return true
            }
        }
        return false
    }
}

/// Detects active screen sharing, remote desktop sessions, or display mirroring without
/// requiring Screen Recording permission.
enum ScreenSharing {
    static let customAppsKey = "screenSharingCustomApps"

    private static let sharingProcesses: Set<String> = [
        "ScreensharingAgent",
        "ScreenSharingMenulet",
        "screencapture"
    ]

    /// Built-in screen-sharing, remote-desktop, and conferencing apps that use ScreenCaptureKit
    /// (which raises the Window Server StatusIndicator). Browsers and background utilities are
    /// intentionally excluded to avoid false positives; users can add any extra app in Settings.
    private static let builtInBundleIDs: Set<String> = [
        "me.saffer.sill.mac",
        "com.hnc.Discord",
        "com.hnc.DiscordPTB",
        "com.hnc.DiscordCanary",
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tinyspeck.slackmacgap",
        "com.obsproject.obs-studio",
        "com.teamviewer.TeamViewer",
        "com.philandro.anydesk",
        "com.carriez.rustdesk",
        "tv.parsec.www",
        "com.apple.FaceTime",
        "com.apple.ScreenSharing",
        "com.apple.screensharing.agent",
        "com.apple.RemoteDesktop",
        "com.cisco.webexmeetingsapp",
        "com.loom.desktop"
    ]

    private static let builtInAppNames: Set<String> = [
        "sill",
        "discord",
        "zoom.us",
        "microsoft teams",
        "slack",
        "obs",
        "teamviewer",
        "anydesk",
        "rustdesk",
        "parsec",
        "facetime",
        "screen sharing",
        "remote desktop",
        "webex",
        "loom"
    ]

    static var customApps: [String] {
        get { UserDefaults.standard.stringArray(forKey: customAppsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: customAppsKey) }
    }

    static func addCustomApp(at url: URL) {
        let id = Bundle(url: url)?.bundleIdentifier
            ?? url.deletingPathExtension().lastPathComponent
        guard !id.isEmpty else { return }
        var list = customApps
        if !list.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
            list.append(id)
            customApps = list
        }
    }

    static func removeCustomApp(_ identifier: String) {
        customApps = customApps.filter { $0 != identifier }
    }

    static func displayName(for identifier: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            return FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        }
        return identifier
    }

    @MainActor
    static func isActive(on screenID: String?) -> Bool {
        if isMirrored(screenID: screenID) {
            return true
        }
        if isOffConsoleSession() {
            return true
        }
        if hasActiveSharingProcess() {
            return true
        }
        guard hasStatusIndicator() else { return false }
        if ScreenCaptureMonitor.shared.isRunning {
            return ScreenCaptureMonitor.shared.activeScreenCaptureApps.contains { app in
                matchesConfiguredApp(name: app.name, bundleID: app.bundleID)
            }
        }
        return hasKnownSharingAppRunning()
    }

    static func matchesConfiguredApp(name: String, bundleID: String) -> Bool {
        let customLower = Set(customApps.map { $0.lowercased() })
        if !bundleID.isEmpty {
            if builtInBundleIDs.contains(bundleID) || customLower.contains(bundleID.lowercased()) {
                return true
            }
        }
        let lowerName = name.lowercased()
        if !lowerName.isEmpty {
            if builtInAppNames.contains(lowerName) || customLower.contains(lowerName) {
                return true
            }
        }
        return false
    }

    private static func hasKnownSharingAppRunning() -> Bool {
        let customLower = Set(customApps.map { $0.lowercased() })
        for app in NSWorkspace.shared.runningApplications {
            if let bundleID = app.bundleIdentifier {
                if builtInBundleIDs.contains(bundleID) || customLower.contains(bundleID.lowercased()) {
                    return true
                }
            }
            if let name = app.localizedName?.lowercased() {
                if builtInAppNames.contains(name) || customLower.contains(name) {
                    return true
                }
            }
        }
        return false
    }

    /// Window Server places an onscreen `StatusIndicator` window in the menu bar whenever
    /// macOS is showing the system privacy/screen-capture indicator.
    private static func hasStatusIndicator() -> Bool {
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for window in windowList {
            guard let owner = window[kCGWindowOwnerName as String] as? String,
                  owner == "Window Server",
                  let name = window[kCGWindowName as String] as? String,
                  name == "StatusIndicator"
            else { continue }
            let alpha = window[kCGWindowAlpha as String] as? Double ?? 0
            if alpha > 0 {
                return true
            }
        }
        return false
    }

    private static func isMirrored(screenID: String?) -> Bool {
        guard let screen = NSScreen.screens.first(where: { $0.uuidString == screenID }) ?? NSScreen.main,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return false }
        return CGDisplayIsInMirrorSet(displayID) != 0
    }

    private static func isOffConsoleSession() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool
        else { return false }
        return !onConsole
    }

    private static func hasActiveSharingProcess() -> Bool {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard bytes > 0 else { return false }
        let pidCount = Int(bytes) / MemoryLayout<pid_t>.stride
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for i in 0 ..< pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            if len > 0, let path = String(cString: pathBuffer, encoding: .utf8) {
                let name = (path as NSString).lastPathComponent
                if sharingProcesses.contains(name) {
                    return true
                }
            }
        }
        return false
    }
}

/// Streams `ControlCenter` sensor-indicator updates so we know *which* app actually holds
/// `[scr]` (screen capture) instead of treating every `StatusIndicator` flash (e.g. background
/// utilities or microphone/camera) as screen sharing.
@MainActor
final class ScreenCaptureMonitor {
    struct Attribution: Equatable {
        let name: String
        let bundleID: String
    }

    static let shared = ScreenCaptureMonitor()
    static let didChangeNotification = Notification.Name("MeshyScreenCaptureMonitorDidChange")

    private(set) var activeScreenCaptureApps: [Attribution] = []
    private(set) var isRunning = false

    private var process: Process?
    private var pipe: Pipe?
    private var buffer = ""

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard process == nil else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "stream",
            "--predicate",
            "subsystem == 'com.apple.controlcenter' AND category == 'sensor-indicators' AND eventMessage CONTAINS 'Sorted active attributions'",
            "--style", "compact"
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                self?.consume(chunk)
            }
        }

        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.process = nil
                self?.pipe = nil
            }
        }

        do {
            try proc.run()
            process = proc
            pipe = outPipe
            isRunning = true
        } catch {
            isRunning = false
        }
    }

    private func stop() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        pipe = nil
        isRunning = false
        buffer = ""
        activeScreenCaptureApps = []
    }

    private func consume(_ chunk: String) {
        buffer.append(chunk)
        let lines = buffer.components(separatedBy: "\n")
        buffer = lines.last ?? ""
        for line in lines.dropLast() {
            guard let marker = line.range(of: "Sorted active attributions from SystemStatus update: ") else { continue }
            let payload = String(line[marker.upperBound...])
            let parsed = Self.parseScreenAttributions(from: payload)
            if parsed != activeScreenCaptureApps {
                activeScreenCaptureApps = parsed
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }

    /// Parses entries like `[scr] Sill (me.saffer.sill.mac)` from ControlCenter's attribution list.
    private static func parseScreenAttributions(from payload: String) -> [Attribution] {
        guard let regex = try? NSRegularExpression(pattern: #"\[scr\]\s+([^()]+?)\s*\(([^()]+)\)"#) else {
            return []
        }
        let ns = payload as NSString
        let matches = regex.matches(in: payload, range: NSRange(location: 0, length: ns.length))
        return matches.map { match in
            let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let bundleID = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            return Attribution(name: name, bundleID: bundleID)
        }
    }
}
