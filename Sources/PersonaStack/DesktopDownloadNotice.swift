import AppKit
import SwiftUI
import PersonaStackCore
import WebKit

@MainActor
final class DesktopDownloadNotice: ObservableObject {
    static let shared = DesktopDownloadNotice()

    struct Notice: Equatable {
        let title: String
        let detail: String
        let file: URL?
    }

    fileprivate var onNoticeChange: (() -> Void)?
    @Published private(set) var notice: Notice? {
        didSet {
            onNoticeChange?()
            guard let notice else { return }
            let action = notice.file == nil ? "" : " View File shows the file in Finder."
            announce("\(notice.title). \(notice.detail)." + action)
        }
    }
    private var destinations: [ObjectIdentifier: URL] = [:]
    private let fileExists: (URL) -> Bool
    private let revealFile: (URL) -> Void
    private let announce: (String) -> Void

    init(fileExists: @escaping (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
         revealFile: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         announce: @escaping (String) -> Void = { message in
             DesktopDownloadNotice.announce(message, in: NSApp?.mainWindow)
         }) {
        self.fileExists = fileExists
        self.revealFile = revealFile
        self.announce = announce
    }

    fileprivate static func announce(_ message: String, in window: NSWindow?) {
        guard let window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func track(_ identifier: ObjectIdentifier, destination: URL) {
        guard destination.isFileURL else { return }
        destinations[identifier] = destination
    }

    func finished(_ identifier: ObjectIdentifier) {
        guard let destination = destinations.removeValue(forKey: identifier) else { return }
        guard fileExists(destination) else {
            failedNotice()
            return
        }
        notice = Notice(title: "Download complete", detail: destination.lastPathComponent, file: destination)
    }

    func failed(_ identifier: ObjectIdentifier) {
        destinations.removeValue(forKey: identifier)
        failedNotice()
    }

    func viewFile() {
        guard let file = notice?.file else { return }
        guard fileExists(file) else {
            notice = Notice(title: "File unavailable", detail: "The downloaded file was moved or removed.", file: nil)
            return
        }
        revealFile(file)
        dismiss()
    }

    func dismiss() { notice = nil }

    func failedNotice() {
        notice = Notice(title: "Download failed", detail: "The file could not be saved. Please try again.", file: nil)
    }
}

struct DesktopDownloadToast: View {
    @ObservedObject var downloads: DesktopDownloadNotice = .shared

    var body: some View {
        if let notice = downloads.notice {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: notice.file == nil ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .foregroundStyle(notice.file == nil ? Color.orange : Color.green)
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice.title).font(.headline)
                    Text(notice.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if notice.file != nil {
                        Text("Saved to Downloads").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if notice.file != nil {
                    Button("View File") { downloads.viewFile() }
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .help("Show the downloaded file in Finder")
                }
                Button { downloads.dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss download notification")
                .help("Dismiss")
            }
            .padding(16)
            .frame(maxWidth: 460)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            .shadow(radius: 12, y: 4)
            .accessibilityElement(children: .contain)
        }
    }
}

/// Each pop-out retains its own delegate so concurrent windows cannot replace
/// each other's View File destination or announce in the wrong window.
@MainActor
final class PopoutDownloads: NSObject, WKDownloadDelegate {
    let state: DesktopDownloadNotice
    private let appURL: URL
    private let directory: URL?
    private weak var webView: WKWebView?
    private weak var toast: NSView?
    var isCollapsed = false { didSet { updateToast() } }

    init(webView: WKWebView, appURL: URL, directory: URL? = nil) {
        self.webView = webView
        self.appURL = appURL
        self.directory = directory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        state = DesktopDownloadNotice(announce: { [weak webView] message in
            DesktopDownloadNotice.announce(message, in: webView?.window)
        })
        super.init()
        state.onNoticeChange = { [weak self] in self?.updateToast() }
    }

    func invalidate() {
        webView = nil
        state.dismiss()
    }

    func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        download.originalRequest?.url?.path == "/user/personas/chat/preview/content" ? .cancel : .allow
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        destination(for: ObjectIdentifier(download), response: response, originalURL: download.originalRequest?.url,
                    suggestedFilename: suggestedFilename)
    }

    func destination(for identifier: ObjectIdentifier, response: URLResponse, originalURL: URL?, suggestedFilename: String) -> URL? {
        guard webView != nil else { return nil }
        if let originalURL, originalURL.path == "/user/personas/chat/preview/content" {
            guard ChatPreviewPolicy.selection(originalURL, route: "content", app: appURL),
                  response.url == originalURL, let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.value(forHTTPHeaderField: "Content-Disposition")?.split(separator: ";").first?.lowercased() == "attachment"
            else {
                state.failed(identifier)
                return nil
            }
        }
        guard NavigationPolicy.permitsStackAssetDownload(response: response, originalURL: originalURL, appURL: appURL),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let directory, let destination = DesktopDownloadDestination.choose(suggestedFilename: suggestedFilename, directory: directory)
        else {
            state.failed(identifier)
            return nil
        }
        state.track(identifier, destination: destination)
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard webView != nil else { return }
        state.finished(ObjectIdentifier(download))
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard webView != nil else { return }
        state.failed(ObjectIdentifier(download))
    }

    private func updateToast() {
        guard let webView, !isCollapsed, state.notice != nil else {
            toast?.removeFromSuperview()
            toast = nil
            return
        }
        guard toast == nil else { return }
        // Limit hit testing to the notice itself and leave the composer clear.
        let host = NSHostingView(rootView: DesktopDownloadToast(downloads: state))
        host.translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = [.intrinsicContentSize]
        webView.addSubview(host, positioned: .above, relativeTo: nil)
        let fill = host.leadingAnchor.constraint(equalTo: webView.leadingAnchor, constant: 12)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: webView.topAnchor, constant: 68),
            host.trailingAnchor.constraint(equalTo: webView.trailingAnchor, constant: -12),
            host.leadingAnchor.constraint(greaterThanOrEqualTo: webView.leadingAnchor, constant: 12),
            host.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            fill,
        ])
        toast = host
    }
}
