import AppKit
import SwiftUI

enum CuaPermissionPane: String {
    case accessibility = "Privacy_Accessibility"
    case recording = "Privacy_ScreenCapture"

    var title: String {
        self == .accessibility ? "Accessibility" : "Screen Recording"
    }
}

@MainActor
final class PermissionGuide {
    static let shared = PermissionGuide()
    private var tracking: Task<Void, Never>?
    private var panel: NSPanel?

    func openMessagesSettings(_ section: String) {
        open(section, application: section == "Privacy_AllFiles" ? Bundle.main.bundleURL : nil)
    }

    func open(_ section: String, application: URL?) {
        dismiss()
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + section),
              NSWorkspace.shared.open(url), let application, application.pathExtension == "app" else { return }
        tracking = Task {
            defer { if !Task.isCancelled { dismiss() } }
            for tick in 0..<1200 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let settings = NSWorkspace.shared.frontmostApplication,
                      settings.bundleIdentifier == "com.apple.systempreferences",
                      let frame = Self.settingsFrame(pid: settings.processIdentifier) else {
                    if panel != nil || tick >= 31 { return }
                    continue
                }
                show(application, in: frame)
            }
        }
    }

    private func dismiss() {
        tracking?.cancel()
        tracking = nil
        panel?.orderOut(nil)
        panel = nil
    }

    // Window bounds only. Accessibility permission may still be missing.
    private static func settingsFrame(pid: pid_t) -> CGRect? {
        guard let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 0 {
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 480, rect.height >= 300 else { continue }
            return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }

    private func show(_ application: URL, in frame: CGRect) {
        let target = Self.placement(in: frame)
        if let panel {
            if panel.frame != target { panel.setFrame(target, display: true) }
            return
        }
        let window = NSPanel(contentRect: target, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let hosting = NSHostingView(rootView: PermissionCard(application: application) { [weak self] in
            self?.dismiss()
            NSApp.activate()
        })
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrame(target, display: true)
        panel = window
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate {
            window.alphaValue = 0
            window.setFrameOrigin(CGPoint(x: target.minX, y: target.minY - 24))
        }
        window.orderFrontRegardless()
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                window.animator().alphaValue = 1
                window.animator().setFrame(target, display: true)
            }
        }
    }

    nonisolated static func placement(in frame: CGRect) -> CGRect {
        let width = min(498, frame.width - 24)
        return CGRect(x: frame.maxX - width - 12, y: frame.minY + 12, width: width, height: 108)
    }
}

private struct PermissionCard: View {
    let application: URL
    let back: () -> Void

    var body: some View {
        let name = application.deletingPathExtension().lastPathComponent
        HStack(spacing: 12) {
            Button(action: back) {
                Image(systemName: "chevron.left").font(.headline)
                    .frame(width: 30, height: 30).background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to PersonaStack")
            VStack(alignment: .leading, spacing: 8) {
                Label("Drag \(name) into the list above", systemImage: "arrow.up.circle.fill")
                    .font(.headline).foregroundStyle(.primary, Color.blue)
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: application.path))
                        .resizable().frame(width: 32, height: 32)
                    Text(name).fontWeight(.medium)
                    Spacer()
                    Text("Already listed? Turn it on.").font(.callout).foregroundStyle(.secondary)
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.separator))
                .contentShape(Rectangle())
                .onDrag { NSItemProvider(object: application as NSURL) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.separator))
    }
}
