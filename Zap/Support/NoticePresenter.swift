import AppKit
import SwiftUI

@MainActor
final class NoticePresenter {
    private(set) var window: NSWindow?
    private let windowTitle: String

    init(windowTitle: String) {
        self.windowTitle = windowTitle
    }

    func close() {
        self.window?.close()
        self.window = nil
    }

    func show(_ title: String, detail: String? = nil, link: (String, URL)? = nil) {
        let window = self.window ?? NSPanel(contentRect: .zero, styleMask: [.titled, .closable],
                                              backing: .buffered, defer: false)
        window.title = windowTitle
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        let content = VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            if let detail, !detail.isEmpty { Text(verbatim: detail) }
            HStack {
                if let (label, url) = link { Link(label, destination: url) }
                Spacer()
                Button("好") { [weak window] in window?.close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand { [weak window] in window?.close() }
        let host = NSHostingView(rootView: content)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        if !window.isVisible { window.center() }
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
