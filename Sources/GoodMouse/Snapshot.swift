#if DEBUG
import AppKit
import SwiftUI

/// Debug builds only: `GoodMouse --snapshot <dir>` renders the quick panel and the Advanced
/// options window to PNG files and quits, without an event tap or screen recording permission.
/// Used to check layouts in every language (run with `-AppleLanguages "(de)"`).
enum Snapshot {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        let lang = Bundle.main.preferredLocalizations.first ?? "en"
        // A pretend update, so the update row and the first-launch question show up too.
        Updater.shared.pretend(Release(version: AppVersion("2.12")!, pageURL: URL(string: "https://github.com")!,
                                       zipURL: nil), autoCheck: nil)
        render(QuickPanel(), width: 380, height: nil, to: dir.appendingPathComponent("quick-\(lang).png"))
        render(AdvancedView(), width: 520, height: 1250, to: dir.appendingPathComponent("advanced-\(lang).png"))
        exit(0)
    }

    private static func render<V: View>(_ view: V, width: CGFloat, height: CGFloat?, to url: URL) {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = NSSize(width: width, height: height ?? host.fittingSize.height)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.orderOut(nil)
    }
}
#endif
