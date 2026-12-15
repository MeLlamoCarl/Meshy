//
//  UpdateChecker.swift
//  Meshy
//

import AppKit
import CryptoKit
import Foundation
import SwiftUI

/// Looks up the latest Meshy release on GitHub, verifies its SHA-256 checksum via CryptoKit,
/// stages the updated app from the DMG, swaps the running bundle, and relaunches.
@MainActor
enum UpdateChecker {
    static let checksAtLaunchKey = "checkForUpdatesAtLaunch"
    static let skippedVersionKey = "skippedUpdateVersion"

    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/MeLlamoCarl/Meshy/releases/latest")!
    private static let releasesPageURL = URL(string: "https://github.com/MeLlamoCarl/Meshy/releases/latest")!

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    struct Release: Decodable {
        let tagName: String
        let htmlURL: URL
        let name: String?
        let assets: [Asset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case name
            case assets
        }

        /// "v2.0.0" → "2.0.0".
        var version: String {
            tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        }

        var dmgAsset: Asset? {
            assets?.first { $0.name.hasSuffix(".dmg") }
        }

        var sha256Asset: Asset? {
            assets?.first { $0.name.hasSuffix(".dmg.sha256") }
        }
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static var isChecking = false
    private static var isUpdating = false
    private static var progressWindow: NSWindow?
    private static var updateTask: Task<Void, Never>?

    /// At launch: quietly checks (when enabled) and only speaks up about a new, unskipped version.
    static func checkAtLaunch() {
        UserDefaults.standard.register(defaults: [checksAtLaunchKey: true])
        guard UserDefaults.standard.bool(forKey: checksAtLaunchKey) else { return }
        check(userInitiated: false)
    }

    /// From Settings: also reports being up to date or a failed check, and ignores a skipped version.
    static func checkNow() {
        check(userInitiated: true)
    }

    private static func check(userInitiated: Bool) {
        guard !isChecking, !isUpdating else { return }
        isChecking = true
        Task {
            defer { isChecking = false }
            do {
                let release = try await fetchLatestRelease()
                if isVersion(release.version, newerThan: currentVersion) {
                    if userInitiated || UserDefaults.standard.string(forKey: skippedVersionKey) != release.version {
                        showUpdateAlert(for: release)
                    }
                } else if userInitiated {
                    showAlert(
                        title: "Meshy is up to date",
                        message: "Version \(currentVersion) is the latest release."
                    )
                }
            } catch {
                print("Update check failed:", error)
                if userInitiated {
                    showAlert(
                        title: "Couldn't check for updates",
                        message: "Check your internet connection and try again.\n\n\(error.localizedDescription)"
                    )
                }
            }
        }
    }

    private static func fetchLatestRelease() async throws -> Release {
        var request = URLRequest(url: latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Meshy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Release.self, from: data)
    }

    /// Compares dotted version numbers ("2.0.10" > "2.0.9"); missing parts count as 0.
    static func isVersion(_ version: String, newerThan other: String) -> Bool {
        func parts(_ string: String) -> [Int] {
            string.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let lhs = parts(version), rhs = parts(other)
        for index in 0 ..< max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    // MARK: - In-App Update

    private static func startUpdate(for release: Release) {
        guard !isUpdating, let dmgAsset = release.dmgAsset else { return }
        isUpdating = true

        let progressModel = UpdateProgressModel(version: release.version)
        showProgressWindow(model: progressModel)

        updateTask = Task {
            defer {
                isUpdating = false
                updateTask = nil
            }
            do {
                try await performUpdate(release: release, dmgAsset: dmgAsset, progress: progressModel)
            } catch is CancellationError {
                closeProgressWindow()
            } catch {
                closeProgressWindow()
                showAlert(
                    title: "Update failed",
                    message: "Couldn't install Meshy \(release.version):\n\n\(error.localizedDescription)"
                )
            }
        }
    }

    private static func cancelUpdate() {
        updateTask?.cancel()
        closeProgressWindow()
    }

    private static func performUpdate(
        release: Release,
        dmgAsset: Asset,
        progress: UpdateProgressModel
    ) async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("MeshyUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        var keepWorkDir = false
        defer {
            if !keepWorkDir {
                try? fm.removeItem(at: workDir)
            }
        }

        // 1. Download DMG with progress.
        progress.status = "Downloading Meshy \(release.version)…"
        let dmgURL = workDir.appendingPathComponent(dmgAsset.name)
        try await downloadFile(from: dmgAsset.browserDownloadURL, to: dmgURL) { fraction in
            progress.fraction = fraction
        }
        try Task.checkCancellation()

        // 2. Verify SHA-256 if published alongside the DMG.
        if let shaAsset = release.sha256Asset {
            progress.status = "Verifying checksum…"
            progress.fraction = nil
            let expected = try await fetchExpectedSHA256(from: shaAsset.browserDownloadURL)
            let actual = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: dmgURL)
            }.value
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                throw UpdateError.checksumMismatch
            }
        }
        try Task.checkCancellation()

        // 3. Mount DMG, stage Meshy.app, and verify its code signature.
        progress.status = "Installing update…"
        progress.fraction = nil
        let mountDir = workDir.appendingPathComponent("mount", isDirectory: true)
        try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
        let stagedApp = workDir.appendingPathComponent("Meshy.app", isDirectory: true)

        try await Task.detached(priority: .userInitiated) {
            try Self.runProcess("/usr/bin/hdiutil", [
                "attach", dmgURL.path,
                "-nobrowse", "-readonly", "-quiet",
                "-mountpoint", mountDir.path
            ])
            defer {
                _ = try? Self.runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-force", "-quiet"])
            }
            let mountedApp = mountDir.appendingPathComponent("Meshy.app")
            guard FileManager.default.fileExists(atPath: mountedApp.path) else {
                throw UpdateError.appNotFoundInDMG
            }
            try Self.runProcess("/usr/bin/ditto", [mountedApp.path, stagedApp.path])
            try Self.runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path])
        }.value
        try Task.checkCancellation()

        // 4. Replace current app bundle and relaunch (or open DMG if destination isn't writable).
        let destination = Bundle.main.bundleURL
        let parentDir = destination.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parentDir.path) else {
            keepWorkDir = true
            closeProgressWindow()
            NSWorkspace.shared.open(dmgURL)
            showAlert(
                title: "Manual install needed",
                message: "Meshy couldn't write to \(parentDir.path). The downloaded DMG has been opened so you can drag Meshy to Applications."
            )
            return
        }

        keepWorkDir = true
        try launchSwapHelper(stagedApp: stagedApp, destination: destination, workDir: workDir)
        closeProgressWindow()
        NSApp.terminate(nil)
    }

    private static func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @MainActor @escaping (Double?) -> Void
    ) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Meshy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let downloader = DownloadProgressDelegate(onProgress: onProgress)
        let (tempURL, response) = try await URLSession.shared.download(for: request, delegate: downloader)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(.badServerResponse)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
        onProgress(1.0)
    }

    private static func fetchExpectedSHA256(from url: URL) async throws -> String {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Meshy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8),
              let hash = text.split(whereSeparator: \.isWhitespace).first,
              hash.count == 64
        else {
            throw UpdateError.invalidChecksumFile
        }
        return String(hash)
    }

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 262_144) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func runProcess(_ launchPath: String, _ arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateError.commandFailed(launchPath, proc.terminationStatus, errMsg)
        }
    }

    private static func launchSwapHelper(stagedApp: URL, destination: URL, workDir: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let backup = destination.appendingPathExtension("old-\(UUID().uuidString)")
        let script = """
        PID="$1"
        STAGED="$2"
        DEST="$3"
        BACKUP="$4"
        WORKDIR="$5"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        if [ -e "$DEST" ]; then
            mv "$DEST" "$BACKUP" || exit 1
        fi
        if mv "$STAGED" "$DEST"; then
            rm -rf "$BACKUP" "$WORKDIR"
            /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
            /usr/bin/open -n "$DEST"
        else
            [ -e "$BACKUP" ] && mv "$BACKUP" "$DEST"
            rm -rf "$WORKDIR"
            exit 1
        fi
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "--", "\(pid)", stagedApp.path, destination.path, backup.path, workDir.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private enum UpdateError: LocalizedError {
        case checksumMismatch
        case invalidChecksumFile
        case appNotFoundInDMG
        case commandFailed(String, Int32, String)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch:
                return "The downloaded file failed SHA-256 verification."
            case .invalidChecksumFile:
                return "The release checksum file could not be read."
            case .appNotFoundInDMG:
                return "Meshy.app was not found inside the downloaded DMG."
            case let .commandFailed(path, status, message):
                let name = URL(fileURLWithPath: path).lastPathComponent
                return message.isEmpty ? "\(name) exited with status \(status)." : "\(name): \(message)"
            }
        }
    }

    // MARK: - Alerts & Progress Window

    private static func showUpdateAlert(for release: Release) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Meshy \(release.version) is available"
        let hasDMG = release.dmgAsset != nil
        alert.informativeText = hasDMG
            ? "You have version \(currentVersion). Would you like to download and install version \(release.version) now?"
            : "You have version \(currentVersion). Download the new version from its release page on GitHub."
        if hasDMG {
            alert.addButton(withTitle: "Update Now")
            alert.addButton(withTitle: "Later")
            alert.addButton(withTitle: "View Release")
            alert.addButton(withTitle: "Skip This Version")
        } else {
            alert.addButton(withTitle: "View Release")
            alert.addButton(withTitle: "Later")
            alert.addButton(withTitle: "Skip This Version")
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if hasDMG {
            switch response {
            case .alertFirstButtonReturn:
                startUpdate(for: release)
            case .alertThirdButtonReturn:
                NSWorkspace.shared.open(release.htmlURL.host == "github.com" ? release.htmlURL : releasesPageURL)
            case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
                UserDefaults.standard.set(release.version, forKey: skippedVersionKey)
            default:
                break
            }
        } else {
            switch response {
            case .alertFirstButtonReturn:
                NSWorkspace.shared.open(release.htmlURL.host == "github.com" ? release.htmlURL : releasesPageURL)
            case .alertThirdButtonReturn:
                UserDefaults.standard.set(release.version, forKey: skippedVersionKey)
            default:
                break
            }
        }
    }

    private static func showProgressWindow(model: UpdateProgressModel) {
        closeProgressWindow()
        let view = UpdateProgressView(model: model, onCancel: { cancelUpdate() })
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Updating Meshy"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        progressWindow = window
    }

    private static func closeProgressWindow() {
        progressWindow?.close()
        progressWindow = nil
    }

    private static func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @MainActor @Sendable (Double?) -> Void

    init(onProgress: @MainActor @escaping @Sendable (Double?) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 1.0)
        let callback = onProgress
        Task { @MainActor in
            callback(fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

@MainActor
private final class UpdateProgressModel: ObservableObject {
    let version: String
    @Published var status: String
    @Published var fraction: Double? = 0

    init(version: String) {
        self.version = version
        self.status = "Downloading Meshy \(version)…"
    }
}

private struct UpdateProgressView: View {
    @ObservedObject var model: UpdateProgressModel
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.status)
                .font(.headline)
            if let fraction = model.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}
