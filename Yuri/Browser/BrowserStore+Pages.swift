import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// History panel, opening files, sharing and picture in picture.
extension BrowserStore {
    func toggleHistory() {
        withAnimation(.smooth(duration: 0.18)) {
            isCommandBarPresented = false
            isHistoryPresented.toggle()
        }
    }

    func dismissHistory() {
        guard isHistoryPresented else { return }
        withAnimation(.smooth(duration: 0.15)) { isHistoryPresented = false }
        // Hand the keyboard back to the page (as closing the command bar does).
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCommandBarPresented else { return }
            self.window?.makeFirstResponder(self.selectedTab?.loadedWebView)
        }
    }

    /// Opens a page from history: in the current tab if it is empty, otherwise in a new one.
    func openFromHistory(_ url: URL) {
        dismissHistory()
        if let tab = selectedTab, !tab.hasContent {
            tab.load(url)
        } else {
            newTab(url: url, after: selectedTab)
        }
    }

    /// ⌘O: web pages, PDFs, images and text files from the Mac, each in a new tab.
    func openFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.html, .webArchive, .pdf, .image, .svg, .plainText, .json, .xml, .movie, .audio]
        let open = { [weak self] (response: NSApplication.ModalResponse) in
            guard let self, response == .OK else { return }
            for url in panel.urls {
                self.newTab(url: url, after: self.selectedTab)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: open)
        } else {
            open(panel.runModal())
        }
    }

    /// File → Share: macOS's share menu for the current page, under the address bar.
    func shareCurrentPage(tab: BrowserTab? = nil) {
        guard let url = (tab ?? selectedTab)?.url,
              let content = tab?.loadedWebView?.window?.contentView ?? window?.contentView else { return }
        let anchor = NSRect(x: content.bounds.midX, y: content.bounds.maxY - 52, width: 1, height: 1)
        NSSharingServicePicker(items: [url]).show(relativeTo: anchor, of: content, preferredEdge: .minY)
    }

    func togglePictureInPicture() {
        selectedTab?.togglePictureInPicture()
    }
}
