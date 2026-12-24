import AppKit
import Observation
import UniformTypeIdentifiers
import WebKit

/// One file being (or done being) downloaded, this session.
@MainActor
@Observable
final class DownloadItem: Identifiable {
    enum State: Equatable {
        case downloading
        case finished
        case failed(String)
        case cancelled
    }

    let id = UUID()
    var filename: String
    /// Where the file is written (known once WebKit has the response).
    var destination: URL?
    let sourceURL: URL?
    let pageURL: URL?
    var state: State = .downloading
    var receivedBytes: Int64 = 0
    /// -1 while the size is unknown.
    var totalBytes: Int64 = -1
    @ObservationIgnored fileprivate var download: WKDownload?
    @ObservationIgnored fileprivate var progressObservation: NSKeyValueObservation?
    @ObservationIgnored fileprivate var resumeData: Data?
    /// The window that started it, to tell it when the file is done.
    @ObservationIgnored fileprivate weak var store: BrowserStore?
    /// The profile whose cookies and sign-ins it was downloaded with; resuming and retrying
    /// use the same ones. Gone once the profile is deleted or its private window closed.
    @ObservationIgnored fileprivate weak var profile: Profile?
    /// Started in a private window: listed only there, and forgotten with it.
    let isPrivate: Bool
    /// A page-less web view of the profile, kept while a resumed or retried download runs
    /// when none of the profile's tabs had a page loaded.
    @ObservationIgnored fileprivate var helperWebView: WKWebView?

    init(filename: String, sourceURL: URL?, pageURL: URL?, store: BrowserStore?, profile: Profile?, isPrivate: Bool) {
        self.filename = filename
        self.sourceURL = sourceURL
        self.pageURL = pageURL
        self.store = store
        self.profile = profile
        self.isPrivate = isPrivate
    }

    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }

    var canResume: Bool { resumeData != nil }

    /// Resume or Retry can run: there is something to resume or fetch again, and the profile
    /// it came from (its cookies) still exists.
    var canRetry: Bool { profile != nil && (canResume || sourceURL != nil) }

    /// Shown in this window's list: private downloads only in the private window they came
    /// from, the others only in normal windows.
    func isListed(in store: BrowserStore) -> Bool {
        isPrivate ? self.store === store : !store.isPrivate
    }

    var fileExists: Bool {
        guard let destination else { return false }
        return FileManager.default.fileExists(atPath: destination.path)
    }
}

/// Saves downloads to the Downloads folder and keeps the list shown by the downloads button.
@MainActor
@Observable
final class DownloadManager: NSObject {
    static let shared = DownloadManager()

    /// Newest first.
    private(set) var items: [DownloadItem] = []
    /// Asks the focused window to show the downloads list (⌥⌘L).
    var showRequest = 0
    @ObservationIgnored private var byDownload: [ObjectIdentifier: DownloadItem] = [:]

    /// The downloads a window lists (see `DownloadItem.isListed`).
    func items(in store: BrowserStore) -> [DownloadItem] {
        items.filter { $0.isListed(in: store) }
    }

    func activeCount(in store: BrowserStore) -> Int {
        items(in: store).filter { $0.state == .downloading }.count
    }

    /// Combined progress of the window's running downloads, nil when none has a known size.
    func activeFraction(in store: BrowserStore) -> Double? {
        let running = items(in: store).filter { $0.state == .downloading && $0.totalBytes > 0 }
        guard !running.isEmpty else { return nil }
        let total = running.reduce(Int64(0)) { $0 + $1.totalBytes }
        let received = running.reduce(Int64(0)) { $0 + $1.receivedBytes }
        return min(1, Double(received) / Double(total))
    }

    /// ~/Downloads, or the folder given with `-YuriDownloadsDirectory <path>` (for trying
    /// things out without touching the real one).
    static var folder: URL {
        if let override = UserDefaults.standard.string(forKey: "YuriDownloadsDirectory"), !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    /// Takes over a download WebKit started for a page in `tab`.
    func track(_ download: WKDownload, from tab: BrowserTab?) {
        let profile = tab?.profile
        track(download, pageURL: tab?.url, store: tab?.store, profile: profile,
              isPrivate: profile?.isEphemeral ?? tab?.store?.isPrivate ?? false)
    }

    @discardableResult
    private func track(_ download: WKDownload, pageURL: URL?, store: BrowserStore?, profile: Profile?, isPrivate: Bool) -> DownloadItem {
        pruneEndedPrivateDownloads()
        let source = download.originalRequest?.url
        let item = DownloadItem(
            filename: source?.lastPathComponent.removingPercentEncoding ?? "Download",
            sourceURL: source, pageURL: pageURL, store: store, profile: profile, isPrivate: isPrivate
        )
        attach(download, to: item)
        items.insert(item, at: 0)
        return item
    }

    private func attach(_ download: WKDownload, to item: DownloadItem) {
        item.download = download
        item.state = .downloading
        download.delegate = self
        byDownload[ObjectIdentifier(download)] = item
        observeProgress(of: item, download)
    }

    /// Private downloads whose window has closed: they leave the list (a running one stops;
    /// its private session, cookies and all, is gone).
    func pruneEndedPrivateDownloads() {
        for item in items where item.isPrivate && item.store == nil && item.state == .downloading {
            item.download?.cancel()
        }
        items.removeAll { $0.isPrivate && $0.store == nil }
    }

    func cancel(_ item: DownloadItem) {
        guard item.state == .downloading, let download = item.download else { return }
        download.cancel { [weak self] data in
            Task { @MainActor in
                item.resumeData = data
                item.state = .cancelled
                self?.finish(item)
            }
        }
    }

    /// Continues a cancelled or failed download where it stopped, with the cookies of the
    /// profile it was downloaded in.
    func resume(_ item: DownloadItem) {
        guard let data = item.resumeData, let webView = webView(for: item) else { return }
        item.resumeData = nil
        webView.resumeDownload(fromResumeData: data) { [weak self] download in
            self?.attach(download, to: item)
        }
    }

    func retry(_ item: DownloadItem) {
        if item.canResume { return resume(item) }
        guard let url = item.sourceURL, let webView = webView(for: item) else { return }
        // The new download keeps where the file came from (for the quarantine record).
        let pageURL = item.pageURL, store = item.store, profile = item.profile, isPrivate = item.isPrivate
        let helper = item.helperWebView
        remove(item)
        webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
            guard let self else { return }
            self.track(download, pageURL: pageURL, store: store, profile: profile, isPrivate: isPrivate)
                .helperWebView = helper
        }
    }

    func open(_ item: DownloadItem) {
        guard item.state == .finished, let destination = item.destination, item.fileExists else { return }
        NSWorkspace.shared.open(destination)
    }

    func reveal(_ item: DownloadItem) {
        if let destination = item.destination, item.fileExists {
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } else {
            NSWorkspace.shared.open(Self.folder)
        }
    }

    func remove(_ item: DownloadItem) {
        if item.state == .downloading { cancel(item) }
        items.removeAll { $0 === item }
    }

    /// Clears what a window lists that is no longer downloading.
    func clear(in store: BrowserStore) {
        items.removeAll { $0.isListed(in: store) && $0.state != .downloading }
    }

    // MARK: - Private

    /// A web view of the item's profile (so its cookies are used), nil once that profile is
    /// gone. A loaded tab of the profile, else a page-less one kept with the item.
    private func webView(for item: DownloadItem) -> WKWebView? {
        guard let profile = item.profile else { return nil }
        if let loaded = profile.tabs.lazy.compactMap(\.loadedWebView).first { return loaded }
        if let helper = item.helperWebView { return helper }
        let helper = WKWebView(frame: .zero, configuration: profile.configuration)
        item.helperWebView = helper
        return helper
    }

    private func observeProgress(of item: DownloadItem, _ download: WKDownload) {
        item.progressObservation = download.progress.observe(\.completedUnitCount, options: [.initial]) { progress, _ in
            let received = progress.completedUnitCount
            let total = progress.totalUnitCount
            Task { @MainActor in
                item.receivedBytes = received
                item.totalBytes = total
            }
        }
    }

    private func finish(_ item: DownloadItem) {
        item.progressObservation = nil
        if let download = item.download { byDownload[ObjectIdentifier(download)] = nil }
        item.download = nil
        // Kept for a later Resume only while there is something to resume.
        if item.resumeData == nil { item.helperWebView = nil }
    }

    /// Files other downloads are writing (or will continue writing when resumed): not on
    /// disk yet, or only partly, but taken.
    private func reservedDestinations(excluding item: DownloadItem) -> Set<String> {
        Set(items.lazy
            .filter { $0 !== item && ($0.state == .downloading || $0.canResume) }
            .compactMap { $0.destination?.standardizedFileURL.path })
    }

    /// "name.ext", or "name (2).ext" when that is taken on disk or by another download.
    static func uniqueDestination(for filename: String, reserved: Set<String> = []) -> URL {
        let folder = folder
        let safe = filename.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let name = safe.isEmpty ? "Download" : safe
        var candidate = folder.appending(path: name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path)
                || reserved.contains(candidate.standardizedFileURL.path) {
            let numbered = ext.isEmpty ? "\(base) (\(number))" : "\(base) (\(number)).\(ext)"
            candidate = folder.appending(path: numbered)
            number += 1
        }
        return candidate
    }

    /// Marks the file as downloaded from the web, so macOS checks it before it is opened
    /// (Gatekeeper, "downloaded from the Internet").
    private static func quarantine(_ item: DownloadItem) {
        guard var url = item.destination else { return }
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Yuri",
            kLSQuarantineAgentBundleIdentifierKey as String: Bundle.main.bundleIdentifier ?? "app.yuri.Yuri",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineTimeStampKey as String: Date(),
        ]
        if let source = item.sourceURL, !source.isFileURL, source.scheme != "blob", source.scheme != "data" {
            properties[kLSQuarantineDataURLKey as String] = source
        }
        if let page = item.pageURL { properties[kLSQuarantineOriginURLKey as String] = page }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        try? url.setResourceValues(values)
    }
}

// MARK: - WKDownloadDelegate

extension DownloadManager: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let item = byDownload[ObjectIdentifier(download)] else { return nil }
        // Decided and recorded in one go on the main actor: a second download with the same
        // name, deciding right after, sees this one's file as taken.
        let destination = Self.uniqueDestination(for: suggestedFilename, reserved: reservedDestinations(excluding: item))
        item.filename = destination.lastPathComponent
        item.destination = destination
        if response.expectedContentLength > 0 { item.totalBytes = response.expectedContentLength }
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = byDownload[ObjectIdentifier(download)] else { return }
        item.state = .finished
        if item.totalBytes <= 0 { item.totalBytes = item.receivedBytes }
        item.receivedBytes = max(item.receivedBytes, item.totalBytes)
        finish(item)
        Self.quarantine(item)
        if let path = item.destination?.path {
            // Bounces the Downloads stack in the Dock, as Safari does.
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: path)
        }
        item.store?.showToast("Downloaded \(item.filename)")
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = byDownload[ObjectIdentifier(download)] else { return }
        item.resumeData = resumeData
        if item.state == .downloading {
            let cancelled = (error as NSError).code == NSURLErrorCancelled
            item.state = cancelled ? .cancelled : .failed(error.localizedDescription)
        }
        finish(item)
    }

    func download(
        _ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> WKDownload.RedirectPolicy {
        .allow
    }
}
