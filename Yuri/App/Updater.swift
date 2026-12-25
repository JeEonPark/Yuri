import AppKit
import Observation
import Security

/// Yuri's own updates, from its GitHub releases (`Yuri.zip` in the latest one).
///
/// Once a day (or from "Check for Updates…") it asks GitHub for the latest release. Nothing is
/// downloaded until the person says so. The new app must be signed by the same developer as
/// this copy (Apple's code signing: the running app's own designated requirement), whole, and
/// newer; anything else is thrown away. It takes this copy's place when Yuri quits.
///
/// A copy built from source without a Developer ID has nobody to match, so it doesn't update
/// itself.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    struct Release: Codable, Equatable {
        let version: String
        let notes: String
        let page: URL
        let download: URL
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, progress: Double)
        case ready(Release)
        case failed(String)
        /// Getting it didn't work; the release is still there to try again.
        case downloadFailed(Release, String)
    }

    private(set) var state: State = .idle

    private enum Keys {
        static let automatic = "ChecksForUpdates"
        static let lastCheck = "LastUpdateCheck"
        /// The newer release the last check found: Yuri can quit before the person gets it.
        static let found = "FoundUpdate"
    }

    var checksAutomatically: Bool {
        didSet { UserDefaults.standard.set(checksAutomatically, forKey: Keys.automatic) }
    }

    /// Something for the person to act on (shown in the sidebar).
    var hasNews: Bool {
        switch state {
        case .available, .downloading, .ready, .downloadFailed: true
        default: false
        }
    }

    /// The new app, checked and waiting for Yuri to quit.
    @ObservationIgnored private var staged: URL?
    @ObservationIgnored private var relaunches = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var download: Task<Void, Never>?
    @ObservationIgnored private let app: URL
    @ObservationIgnored private let feed: URL
    @ObservationIgnored private let currentVersion: String

    init(app: URL = Bundle.main.bundleURL,
         feed: URL = URL(string: "https://api.github.com/repos/\(AppInfo.repository)/releases/latest")!,
         currentVersion: String = AppInfo.version) {
        self.app = app
        self.feed = feed
        self.currentVersion = currentVersion
        checksAutomatically = UserDefaults.standard.object(forKey: Keys.automatic) as? Bool ?? true
    }

    /// Signed with a Developer ID: there's a developer for an update to match.
    @ObservationIgnored private(set) lazy var canUpdate: Bool = {
        guard let requirement = try? UpdateCheck.requirement(of: app) else { return false }
        return UpdateCheck.text(of: requirement).contains("anchor apple generic")
    }()

    // MARK: - Checking

    /// Looks once a day while Yuri runs.
    func start() {
        #if !DEBUG
        guard canUpdate, timer == nil else { return }
        try? FileManager.default.removeItem(at: Self.folder)
        restoreFound()
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.checkIfDue() }
        }
        Task {
            try? await Task.sleep(for: .seconds(10))
            checkIfDue()
        }
        #endif
    }

    /// An update found before Yuri last quit is offered again, without asking GitHub.
    private func restoreFound() {
        guard checksAutomatically, state == .idle,
              let data = UserDefaults.standard.data(forKey: Keys.found),
              let release = try? JSONDecoder().decode(Release.self, from: data),
              UpdateCheck.isNewer(release.version, than: currentVersion) else { return }
        state = .available(release)
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.object(forKey: Keys.lastCheck) as? Date ?? .distantPast
        guard checksAutomatically, abs(last.timeIntervalSinceNow) > 24 * 60 * 60 else { return }
        Task { await check(quietly: true) }
    }

    /// `quietly`: a check nobody asked for keeps its failures to itself.
    func check(quietly: Bool = false) async {
        switch state {
        case .checking, .downloading, .ready: return
        default: break
        }
        guard canUpdate else {
            if !quietly { state = .failed("This copy was built from source, so it doesn't update itself.") }
            return
        }
        let before = state
        state = .checking
        // Counts even if it fails: once a day, not every hour until GitHub answers.
        UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
        do {
            let release = try await latestRelease()
            if let release, UpdateCheck.isNewer(release.version, than: currentVersion) {
                UserDefaults.standard.set(try? JSONEncoder().encode(release), forKey: Keys.found)
                state = .available(release)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.found)
                state = quietly ? .idle : .upToDate
            }
        } catch {
            state = quietly ? before : .failed("Couldn't reach GitHub. Try again in a bit.")
        }
    }

    private struct Answer: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let body: String?
        let html_url: URL
        let assets: [Asset]
    }

    /// The latest release that has an app to download; nil when there is none.
    private func latestRelease() async throws -> Release? {
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Yuri", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode {
            if status == 404 { return nil }
            guard status == 200 else { throw URLError(.badServerResponse) }
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        guard let asset = answer.assets.first(where: { $0.name == "Yuri.zip" }) else { return nil }
        let version = answer.tag_name.hasPrefix("v") ? String(answer.tag_name.dropFirst()) : answer.tag_name
        return Release(version: version, notes: answer.body ?? "", page: answer.html_url, download: asset.browser_download_url)
    }

    /// The answer to a check was read: next time starts fresh.
    func dismissAnswer() {
        switch state {
        case .upToDate, .failed: state = .idle
        case .downloadFailed(let release, _): state = .available(release)
        default: break
        }
    }

    // MARK: - Getting it

    private static var folder: URL { AppPaths.support.appending(path: "Updates") }

    func downloadUpdate() {
        guard case .available(let release) = state else { return }
        guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              FileManager.default.isWritableFile(atPath: app.path) else {
            state = .downloadFailed(release, "Yuri can't replace itself here. Move it to the Applications folder and open it again.")
            return
        }
        state = .downloading(release, progress: 0)
        download = Task {
            do {
                let zip = try await fetch(release)
                let requirement = try UpdateCheck.requirement(of: app)
                let staged = try await UpdateCheck.unpack(zip, version: release.version, newerThan: currentVersion, requirement: requirement)
                // Unpacking doesn't stop when it's cancelled.
                try Task.checkCancellation()
                self.staged = staged
                state = .ready(release)
            } catch {
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: Self.folder)
                    state = .available(release)
                } else {
                    state = .downloadFailed(release, (error as? UpdateCheck.Failure)?.message ?? "The download didn't finish. Try again in a bit.")
                }
            }
        }
    }

    func cancelDownload() { download?.cancel() }

    private func fetch(_ release: Release) async throws -> URL {
        let folder = Self.folder
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: "Yuri.zip")
        let box = DownloadBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.downloadTask(with: release.download) { file, response, error in
                    if let error { return continuation.resume(throwing: error) }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                    guard let file, status == 200 else { return continuation.resume(throwing: URLError(.badServerResponse)) }
                    // The file is gone once this returns.
                    continuation.resume(with: Result {
                        try FileManager.default.moveItem(at: file, to: destination)
                        return destination
                    })
                }
                box.observation = task.progress.observe(\.fractionCompleted) { progress, _ in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading(release, _) = self.state else { return }
                        self.state = .downloading(release, progress: fraction)
                    }
                }
                box.task = task
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private final class DownloadBox: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var observation: NSKeyValueObservation?
    }

    // MARK: - Installing it

    /// Quits, takes the new version and opens again.
    func restart() {
        guard case .ready = state else { return }
        relaunches = true
        NSApp.terminate(nil)
        // Still here: the person kept Yuri open (a download, a page with unsaved changes). The
        // update waits for the next quit.
        relaunches = false
    }

    /// As Yuri quits: the new app takes this one's place.
    func installIfReady() {
        guard case .ready = state, let staged else { return }
        do {
            let requirement = try UpdateCheck.requirement(of: app)
            // On the app's own disk, where the swap is one step: never half an app.
            let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let fresh = folder.appending(path: app.lastPathComponent)
            try FileManager.default.copyItem(at: staged, to: fresh)
            // Again: it waited in a folder other apps can write to.
            try UpdateCheck.verify(fresh, requirement: requirement)
            _ = try FileManager.default.replaceItemAt(app, withItemAt: fresh)
        } catch {
            NSLog("Yuri: the update wasn't installed: \(error)")
        }
        self.staged = nil
        state = .idle
        try? FileManager.default.removeItem(at: Self.folder)
        if relaunches { reopenAfterQuit() }
    }

    private func reopenAfterQuit() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$1\"",
                             "\(ProcessInfo.processInfo.processIdentifier)", app.path]
        try? process.run()
    }
}

/// Is a downloaded app really Yuri's next version?
enum UpdateCheck {
    struct Failure: Error { let message: String }

    nonisolated static func isNewer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }

    /// What identifies the app's developer and the app: its own designated requirement.
    nonisolated static func requirement(of app: URL) throws -> SecRequirement {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure(message: "This copy of Yuri isn't signed, so it can't check an update.")
        }
        return requirement
    }

    nonisolated static func text(of requirement: SecRequirement) -> String {
        var text: CFString?
        SecRequirementCopyString(requirement, [], &text)
        return text as String? ?? ""
    }

    /// Whole, unchanged since it was signed, and signed by the same developer.
    nonisolated static func verify(_ app: URL, requirement: SecRequirement) throws {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw Failure(message: "The download isn't signed by Yuri's developer, so it was thrown away.")
        }
    }

    /// Unpacks the download and checks it; the app, or an error after deleting it.
    @concurrent nonisolated static func unpack(_ zip: URL, version: String, newerThan current: String, requirement: SecRequirement) async throws -> URL {
        let folder = zip.deletingLastPathComponent().appending(path: "New")
        do {
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zip.path, folder.path]
            try ditto.run()
            ditto.waitUntilExit()
            let app = folder.appending(path: "Yuri.app")
            guard ditto.terminationStatus == 0, FileManager.default.fileExists(atPath: app.path) else {
                throw Failure(message: "The download was damaged. Try again.")
            }
            try verify(app, requirement: requirement)
            // The version inside, not the one the page claims: never an older app.
            let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
            guard let inside = info?["CFBundleShortVersionString"] as? String, inside == version, isNewer(inside, than: current) else {
                throw Failure(message: "The download isn't the version it says it is, so it was thrown away.")
            }
            try? FileManager.default.removeItem(at: zip)
            return app
        } catch {
            try? FileManager.default.removeItem(at: zip.deletingLastPathComponent())
            throw error
        }
    }
}
