import AppKit
import WebKit
import PersonaStackCore

enum PopoutWindowKind: String, CaseIterable {
    case chat, stackStream, personaActivity, stackGraph

    var usesTitlebarAccessory: Bool { self != .personaActivity }

    var fallbackTitle: String {
        switch self {
        case .chat: "Persona Chat"
        case .stackStream: "Stack Stream"
        case .personaActivity: "Live Console"
        case .stackGraph: "Stack Graph"
        }
    }
}

/// Only three local frame records; never keyed by a hosted identity or URL.
struct PopoutGeometryStore {
    let defaults: UserDefaults
    static func key(_ kind: PopoutWindowKind) -> String { "popout.expandedFrame.\(kind.rawValue)" }

    func read(_ kind: PopoutWindowKind) -> NSRect? {
        guard kind != .stackGraph else { return nil }
        guard let values = defaults.array(forKey: Self.key(kind)) as? [Double], values.count == 4 else { return nil }
        let frame = NSRect(x: values[0], y: values[1], width: values[2], height: values[3])
        return Self.valid(frame) ? frame : nil
    }

    func save(_ frame: NSRect, kind: PopoutWindowKind, collapsed: Bool, fullscreen: Bool) {
        guard kind != .stackGraph, !collapsed, !fullscreen, Self.valid(frame) else { return }
        defaults.set([frame.minX, frame.minY, frame.width, frame.height], forKey: Self.key(kind))
    }

    static func valid(_ frame: NSRect) -> Bool {
        [frame.minX, frame.minY, frame.width, frame.height].allSatisfy { $0.isFinite }
            && abs(frame.minX) <= 100_000 && abs(frame.minY) <= 100_000
            && frame.width >= 200 && frame.height >= 200 && frame.width <= 16_384 && frame.height <= 16_384
    }

    static func clamp(_ frame: NSRect, screens: [NSRect], minimum: NSSize) -> NSRect {
        guard let screen = screens.max(by: { area(frame.intersection($0)) < area(frame.intersection($1)) }) else { return frame }
        let size = NSSize(width: min(screen.width, max(minimum.width, frame.width)),
                          height: min(screen.height, max(minimum.height, frame.height)))
        return NSRect(x: max(screen.minX, min(frame.minX, screen.maxX - size.width)),
                      y: max(screen.minY, min(frame.minY, screen.maxY - size.height)),
                      width: size.width, height: size.height)
    }

    private static func area(_ rect: NSRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}

/// A native single-row toolbar, above the ordinary WebView content rect.
@MainActor
final class PopoutWindowPresentation: NSObject, NSToolbarDelegate {
    static let capabilityScript = "window.personastackNativeWindowChrome = true;"
    static let backgroundColor = WindowPresentation.canvasColor
    private static let pinIdentifier = NSToolbarItem.Identifier("popout.pin")
    let toolbar = NSToolbar(identifier: "PersonaStack.Popout")
    let pinButton: NSButton
    let collapseButton = WindowChromeButton(frame: .zero)
    var onCollapseChat: (() -> Void)?
    let resetButton = WindowChromeButton(frame: .zero)
    var onResetChat: (() -> Void)?
    private let pinAccessory = NSTitlebarAccessoryViewController()
    private let chatTitle = NSTextField(labelWithString: "")
    private var pinAccessoryConstraints: [NSLayoutConstraint] = []
    private(set) var graphOverlay: GraphPinOverlayView?
    private var graphStyle: NSWindow.StyleMask = []
    private let window: NSWindow
    private let kind: PopoutWindowKind
    private let geometry: PopoutGeometryStore
    private var titleObservation: NSKeyValueObservation?
    private var collapsed = false
    private var resizingPresentation = false
    private var fullscreenTransition = false
    private var invalidated = false

    static func advertise(in configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(
            source: capabilityScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    init(window: NSWindow, webView: WKWebView, kind: PopoutWindowKind, defaults: UserDefaults = .standard) {
        self.window = window
        self.kind = kind
        pinButton = kind == .chat ? WindowChromeButton(frame: .zero) : NSButton()
        geometry = PopoutGeometryStore(defaults: defaults)
        super.init()
        window.styleMask.remove(.fullSizeContentView)
        window.title = kind.fallbackTitle
        window.titleVisibility = kind == .chat ? .hidden : .visible
        window.titlebarAppearsTransparent = true
        // Hosted pop-outs use a dark canvas independently of the system theme.
        // Keep native active/inactive toolbar materials in that same appearance.
        window.appearance = NSAppearance(named: .darkAqua)
        window.toolbarStyle = kind.usesTitlebarAccessory ? .automatic : .unified
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isOpaque = true
        window.backgroundColor = WindowPresentation.canvasColor
        window.hasShadow = true
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        pinButton.setButtonType(.toggle)
        if kind != .chat {
            pinButton.bezelStyle = kind.usesTitlebarAccessory ? .accessoryBarAction : .texturedRounded
        }
        if kind.usesTitlebarAccessory { pinButton.controlSize = .small }
        pinButton.imagePosition = .imageOnly
        pinButton.setAccessibilityLabel("Always on top")
        pinButton.toolTip = "Always on top"
        pinButton.target = self
        pinButton.action = #selector(togglePin)
        setPinned(false)
        pinButton.sizeToFit()
        if kind.usesTitlebarAccessory {
            let accessoryView = NSView(frame: NSRect(x: 0, y: 0,
                width: kind == .chat ? max(64, window.frame.width - 80) : 36, height: 24))
            accessoryView.appearance = NSAppearance(named: .darkAqua)
            pinButton.translatesAutoresizingMaskIntoConstraints = false
            accessoryView.addSubview(pinButton)
            pinAccessoryConstraints = [
                kind == .chat
                    ? pinButton.trailingAnchor.constraint(equalTo: accessoryView.trailingAnchor, constant: -36)
                    : pinButton.centerXAnchor.constraint(equalTo: accessoryView.centerXAnchor),
                pinButton.centerYAnchor.constraint(equalTo: accessoryView.centerYAnchor),
                pinButton.widthAnchor.constraint(equalToConstant: 24),
                pinButton.heightAnchor.constraint(equalToConstant: 24),
            ]
            NSLayoutConstraint.activate(pinAccessoryConstraints)
            if kind == .chat {
                let collapseIcon = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)
                collapseButton.image = collapseIcon?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular, scale: .medium))
                collapseButton.imagePosition = .imageOnly
                collapseButton.controlSize = .small
                collapseButton.setAccessibilityLabel("Collapse Chat")
                collapseButton.toolTip = "Collapse Chat"
                collapseButton.target = self
                collapseButton.action = #selector(collapseChat)
                collapseButton.translatesAutoresizingMaskIntoConstraints = false
                accessoryView.addSubview(collapseButton)
                chatTitle.font = .titleBarFont(ofSize: 0)
                chatTitle.textColor = WindowPresentation.headerForeground
                chatTitle.lineBreakMode = .byTruncatingTail
                chatTitle.maximumNumberOfLines = 1
                chatTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                chatTitle.translatesAutoresizingMaskIntoConstraints = false
                accessoryView.addSubview(chatTitle)
                NSLayoutConstraint.activate([
                    chatTitle.leadingAnchor.constraint(equalTo: accessoryView.leadingAnchor, constant: 4),
                    chatTitle.trailingAnchor.constraint(equalTo: collapseButton.leadingAnchor, constant: -8),
                    chatTitle.centerYAnchor.constraint(equalTo: accessoryView.centerYAnchor),
                    collapseButton.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -8),
                    collapseButton.centerYAnchor.constraint(equalTo: accessoryView.centerYAnchor),
                    collapseButton.widthAnchor.constraint(equalToConstant: 24),
                    collapseButton.heightAnchor.constraint(equalToConstant: 24),
                ])
            }
            pinAccessory.view = accessoryView
            pinAccessory.layoutAttribute = .right
            window.addTitlebarAccessoryViewController(pinAccessory)
        } else {
            window.toolbar = toolbar
        }
        if kind == .chat { installChatReset() }
        if kind == .stackGraph { installGraphOverlay(webView: webView) }
        window.center()
        let initialFrame = geometry.read(kind) ?? window.frame
        window.setFrame(PopoutGeometryStore.clamp(initialFrame, screens: NSScreen.screens.map(\.visibleFrame), minimum: window.minSize), display: false)
        updateChatTitleWidth()
        titleObservation = webView.observe(\.title, options: [.initial, .new]) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.updateTitle(view.title) }
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(recordGeometry), name: name, object: window)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(willEnterFullscreen), name: NSWindow.willEnterFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(willExitFullscreen), name: NSWindow.willExitFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(didExitFullscreen), name: NSWindow.didExitFullScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterFullscreen), name: NSWindow.didEnterFullScreenNotification, object: window)
    }

    private func installChatReset() {
        // Bootstrap Icons 1.11.3, arrow-counterclockwise. A template image
        // follows the native titlebar foreground without changing the artwork.
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16">
        <path fill-rule="evenodd" d="M8 3a5 5 0 1 1-4.546 2.914.5.5 0 0 0-.908-.417A6 6 0 1 0 8 2z"/>
        <path d="M8 4.466V.534a.25.25 0 0 0-.41-.192L5.23 2.308a.25.25 0 0 0 0 .384l2.36 1.966A.25.25 0 0 0 8 4.466"/>
        </svg>
        """
        let image = NSImage(data: Data(svg.utf8))
        image?.isTemplate = true
        resetButton.image = image
        resetButton.imagePosition = .imageOnly
        resetButton.controlSize = .small
        resetButton.setAccessibilityLabel("Reset chat")
        resetButton.toolTip = "Reset chat"
        resetButton.target = self
        resetButton.action = #selector(resetChat)
        let view = pinAccessory.view
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(resetButton)
        NSLayoutConstraint.activate([
            resetButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            resetButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            resetButton.widthAnchor.constraint(equalToConstant: 24),
            resetButton.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @objc private func resetChat() {
        guard !invalidated, kind == .chat else { return }
        onResetChat?()
    }

    @objc private func collapseChat() {
        guard !invalidated, kind == .chat, !collapsed, canCollapse else { return }
        onCollapseChat?()
    }

    func updateTitle(_ title: String?) {
        guard !invalidated else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        window.title = !trimmed.isEmpty && trimmed.utf8.count <= 1024
            && trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            ? trimmed : kind.fallbackTitle
        if kind == .chat { chatTitle.stringValue = window.title }
    }

    var canCollapse: Bool { !fullscreenTransition && !window.styleMask.contains(.fullScreen) }

    func setCollapsed(_ value: Bool) {
        if value { recordGeometry() }
        resizingPresentation = true
        collapsed = value
        var behavior = window.collectionBehavior
        behavior.remove([.fullScreenPrimary, .fullScreenNone])
        behavior.insert(value ? .fullScreenNone : .fullScreenPrimary)
        window.collectionBehavior = behavior
        if kind == .chat {
            if value {
                if let index = window.titlebarAccessoryViewControllers.firstIndex(of: pinAccessory) {
                    window.removeTitlebarAccessoryViewController(at: index)
                }
            } else if !window.titlebarAccessoryViewControllers.contains(pinAccessory) {
                window.addTitlebarAccessoryViewController(pinAccessory)
            }
        } else {
            window.toolbar = value ? nil : toolbar
        }
    }

    func finishResize() {
        resizingPresentation = false
        recordGeometry()
    }

    @objc func recordGeometry() {
        updateChatTitleWidth()
        guard !invalidated, !resizingPresentation else { return }
        geometry.save(window.frame, kind: kind, collapsed: collapsed,
                      fullscreen: fullscreenTransition || window.styleMask.contains(.fullScreen))
    }

    private func updateChatTitleWidth() {
        if !invalidated, kind == .chat, !collapsed {
            pinAccessory.view.setFrameSize(NSSize(width: max(64, window.frame.width - 80), height: 24))
        }
    }

    @objc func willEnterFullscreen() { recordGeometry(); fullscreenTransition = true; updateControlAvailability() }
    @objc func willExitFullscreen() { fullscreenTransition = true; updateControlAvailability() }
    @objc func didEnterFullscreen() { fullscreenTransition = false; updateControlAvailability() }
    @objc func didExitFullscreen() { fullscreenTransition = false; updateControlAvailability() }

    func fullscreenTransitionFailed() {
        fullscreenTransition = false
        updateControlAvailability()
        recordGeometry()
    }

    func invalidate() {
        guard !invalidated else { return }
        recordGeometry()
        invalidated = true
        onCollapseChat = nil
        onResetChat = nil
        titleObservation = nil
        graphOverlay?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    @objc func togglePin() {
        guard !invalidated, kind != .stackGraph || canCollapse else { return }
        setPinned(window.level != .floating)
        if kind == .stackGraph { setGraphPinned(window.level == .floating) }
    }

    private func setPinned(_ pinned: Bool) {
        window.level = pinned ? .floating : .normal
        pinButton.state = pinned ? .on : .off
        let image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        if kind == .chat {
            pinButton.image = image?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular, scale: .medium))
        } else {
            pinButton.image = kind.usesTitlebarAccessory
                ? image?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular, scale: .small))
                : image
        }
        pinButton.setAccessibilityValue(pinned ? 1 : 0)
        if kind == .stackGraph {
            let label = pinned ? "Unpin graph" : "Pin graph"
            pinButton.setAccessibilityLabel(label)
            pinButton.toolTip = label
        }
    }

    private func updateControlAvailability() {
        if kind == .stackGraph { pinButton.isEnabled = canCollapse }
        if kind == .chat { collapseButton.isEnabled = canCollapse }
    }

    private func installGraphOverlay(webView: WKWebView) {
        graphStyle = window.styleMask
        let host = NSView(frame: webView.frame)
        let overlay = GraphPinOverlayView(frame: webView.bounds)
        window.contentView = host
        webView.frame = host.bounds
        webView.autoresizingMask = [.width, .height]
        host.addSubview(webView)
        overlay.autoresizingMask = [.width, .height]
        overlay.isHidden = true
        overlay.pinButton = pinButton
        overlay.onHover = { [weak self] inside in
            guard let self, !self.invalidated, self.window.level == .floating else { return }
            self.pinButton.isHidden = !inside
        }
        host.addSubview(overlay)
        graphOverlay = overlay
    }

    private func setGraphPinned(_ pinned: Bool) {
        guard let overlay = graphOverlay else { return }
        let contentRect = window.convertToScreen(window.contentLayoutRect)
        let minimum = window.contentRect(forFrameRect: NSRect(origin: .zero, size: window.minSize)).size
        if pinned {
            if let index = window.titlebarAccessoryViewControllers.firstIndex(of: pinAccessory) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            NSLayoutConstraint.deactivate(pinAccessoryConstraints)
        }
        pinButton.removeFromSuperview()
        window.styleMask = pinned ? [.borderless, .resizable] : graphStyle
        window.isOpaque = !pinned
        window.backgroundColor = pinned ? .clear : Self.backgroundColor
        window.hasShadow = !pinned
        window.collectionBehavior.remove([.fullScreenPrimary, .fullScreenNone])
        window.collectionBehavior.insert(pinned ? .fullScreenNone : .fullScreenPrimary)
        window.minSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimum)).size
        if pinned {
            overlay.addSubview(pinButton)
            NSLayoutConstraint.activate([
                pinButton.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -6),
                pinButton.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 6),
                pinButton.widthAnchor.constraint(equalToConstant: 24),
                pinButton.heightAnchor.constraint(equalToConstant: 24),
            ])
        } else {
            pinAccessory.view.addSubview(pinButton)
            NSLayoutConstraint.activate(pinAccessoryConstraints)
            window.addTitlebarAccessoryViewController(pinAccessory)
        }
        overlay.isHidden = !pinned
        pinButton.bezelStyle = pinned ? .rounded : .accessoryBarAction
        pinButton.wantsLayer = true
        pinButton.layer?.backgroundColor = pinned ? Self.backgroundColor.cgColor : nil
        pinButton.layer?.cornerRadius = 6
        window.setFrame(window.frameRect(forContentRect: contentRect), display: true)
        overlay.refreshPointerPresence()
        pinButton.isHidden = pinned && !overlay.pointerInside
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, Self.pinIdentifier] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == Self.pinIdentifier else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Pin"
        item.view = pinButton
        item.isNavigational = false
        return item
    }
}

/// Tracks hover across the clear canvas without taking WebKit input.
@MainActor
final class GraphPinOverlayView: NSView {
    weak var pinButton: NSButton?
    var onHover: ((Bool) -> Void)?
    private(set) var pointerInside = false
    private var hoverArea: NSTrackingArea?
    private var invalidated = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !invalidated else { return }
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        refreshPointerPresence()
    }

    func refreshPointerPresence() {
        let inside = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        setPointerInside(inside)
    }

    func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        onHover?(inside)
    }

    override func mouseEntered(with event: NSEvent) { setPointerInside(true) }
    override func mouseExited(with event: NSEvent) { setPointerInside(false) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let button = pinButton, !button.isHidden else { return nil }
        let local = convert(point, from: superview)
        guard button.frame.contains(local) else { return nil }
        return button.hitTest(convert(local, to: button.superview))
    }

    func invalidate() {
        invalidated = true
        onHover = nil
        if let hoverArea { removeTrackingArea(hoverArea) }
        hoverArea = nil
        isHidden = true
    }
}

/// Borderless pop-out windows retain keyboard focus and the standard close action.
@MainActor
final class NativePopoutWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if !styleMask.contains(.titled), item.action == #selector(performClose(_:)) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func performClose(_ sender: Any?) {
        if styleMask.contains(.titled) { super.performClose(sender) }
        else { close() }
    }
}
