import AppKit
import SwiftUI
import Testing
import WebKit
@testable import PersonaStack

@MainActor
struct PopoutDownloadTests {
    @Test func streamAndChatKeepIndependentFilesAcrossPinCollapseAndDismissal() throws {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = URL(string: "https://example.invalid/")!
        let chat = PersonaChatWindow(url: page, loadPage: false, defaults: preferences.defaults) {}
        let stream = StackPopoutWindow(url: page, transparent: false, kind: .stackStream, loadPage: false,
                                       downloadDirectory: directory, defaults: preferences.defaults) {}
        defer { chat.dispose(); stream.dispose() }
        stream.presentation?.togglePin()
        let streamDownloads = try #require(stream.downloads)
        let asset = page.appendingPathComponent("user/stacks/assets/download")
        let response = try #require(HTTPURLResponse(url: asset, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Disposition": "attachment; filename=brief.pdf"]))
        let first = directory.appendingPathComponent("brief.pdf")
        try Data([1]).write(to: first)
        let id = ObjectIdentifier(stream)
        let saved = try #require(streamDownloads.destination(for: id, response: response, originalURL: asset,
                                                             suggestedFilename: "brief.pdf"))
        #expect(saved.lastPathComponent == "brief (1).pdf")
        #expect(toast(in: stream.webView) == nil)
        try Data([2]).write(to: saved)
        streamDownloads.state.finished(id)
        #expect(toast(in: stream.webView)?.rootView.downloads.notice?.file == saved)
        #expect(stream.window.level == .floating)
        #expect(toast(in: chat.webView) == nil)

        chat.downloads.state.track(ObjectIdentifier(chat), destination: first)
        chat.apply(.collapse)
        chat.downloads.state.finished(ObjectIdentifier(chat))
        #expect(toast(in: chat.webView) == nil)
        chat.apply(.expand)
        let host = try #require(toast(in: chat.webView))
        #expect(host.rootView.downloads.notice?.file == first)
        chat.webView.layoutSubtreeIfNeeded()
        #expect(host.frame.height > 0)
        #expect(chat.webView.bounds.contains(host.frame))
        try FileManager.default.removeItem(at: first)
        chat.downloads.state.viewFile()
        #expect(chat.downloads.state.notice?.title == "File unavailable")
        #expect(chat.downloads.state.notice?.file == nil)
        chat.downloads.state.dismiss()
        #expect(toast(in: chat.webView) == nil)
        #expect(streamDownloads.state.notice?.file == saved)
        stream.dispose()
        #expect(toast(in: stream.webView) == nil)
        #expect(streamDownloads.destination(for: id, response: response, originalURL: asset, suggestedFilename: "late.pdf") == nil)
        #expect(streamDownloads.state.notice == nil)
    }

    @Test func deniedAndRedirectedAssetsNeverOfferViewFile() throws {
        _ = NSApplication.shared
        let preferences = PopoutTestPreferences()
        let page = URL(string: "https://example.invalid/")!
        let stream = StackPopoutWindow(url: page, transparent: false, kind: .stackStream, loadPage: false,
                                       defaults: preferences.defaults) {}
        defer { stream.dispose() }
        let downloads = try #require(stream.downloads)
        let asset = page.appendingPathComponent("user/stacks/assets/download")
        let denial = try #require(HTTPURLResponse(url: asset, statusCode: 403, httpVersion: nil, headerFields: nil))
        #expect(stream.responsePolicy(for: denial, mainFrame: true, canShowMIMEType: true) == .cancel)
        #expect(toast(in: stream.webView)?.rootView.downloads.notice?.title == "Download failed")
        downloads.state.dismiss()
        let redirect = try #require(HTTPURLResponse(url: page.appendingPathComponent("login"), statusCode: 200,
                                                   httpVersion: nil, headerFields: nil))
        #expect(downloads.destination(for: ObjectIdentifier(stream), response: redirect, originalURL: asset,
                                      suggestedFilename: "brief.pdf") == nil)
        #expect(downloads.state.notice?.title == "Download failed")
        #expect(downloads.state.notice?.file == nil)
        #expect(stream.webView.navigationDelegate != nil)
    }

    private func toast(in view: WKWebView) -> NSHostingView<DesktopDownloadToast>? {
        view.subviews.compactMap { $0 as? NSHostingView<DesktopDownloadToast> }.first
    }
}
