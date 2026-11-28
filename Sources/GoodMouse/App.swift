import SwiftUI
import ServiceManagement
import ApplicationServices
import Combine

let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"

/// Entry point. A copy started by the updater to install itself does that and quits before any app code runs.
@main
enum Launcher {
    static func main() {
        UpdateInstaller.runIfRequested()
        GoodMouseApp.main()
    }
}

struct GoodMouseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        // Before anything reads a setting.
        Settings.adoptLegacySettings()
    }

    var body: some Scene {
        // The menu bar icon is a StatusMenu (see below); a SwiftUI app needs at least one scene.
        SwiftUI.Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var healthTimer: Timer?
    private var statusMenu: StatusMenu?
    private var launchExecutableID: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        Snapshot.runIfRequested()
        #endif
        guard resolveOtherInstances() else { return }
        statusMenu = StatusMenu()
        launchExecutableID = Self.executableID()
        // macOS applies its own tick value at login, on wake and for new mice: put the exact speed back.
        PointerSpeed.reapply()
        PointerSpeed.watchNewDevices()
        WindowCache.start()
        Updater.shared.start()
        // An old copy under the previous app id (2.5 or older), e.g. started later by its login item,
        // would reverse the wheel a second time: quit it.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                                          object: nil, queue: .main) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == legacyBundleID { app.terminate() }
        }
        // Taps can be dropped across sleep; re-arm them on wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.checkHealth()
            Engine.shared.configChanged()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { PointerSpeed.reapply() }
        }
        // Posted whenever the Accessibility list changes: react at once, not only on the next tick.
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"),
                                                            object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.checkHealth() }
        }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
        checkHealth()
        let timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.checkHealth() }
        timer.tolerance = 1
        healthTimer = timer
    }

    /// GoodMouse only stays in the input chain while macOS still trusts it. An event tap whose
    /// owner lost its permission (e.g. its app file was deleted or rebuilt while running) gets its
    /// events rejected by WindowServer, which can swallow input system-wide.
    func checkHealth() {
        if Self.executableID() != launchExecutableID {
            // This copy was deleted or replaced by a new build: get out of the way and quit.
            Engine.shared.stop()
            NSApp.terminate(nil)
            return
        }
        let trusted = AXIsProcessTrusted()
        if !trusted || AppState.shared.pausedReason != nil {
            Engine.shared.stop()
        } else if !Engine.shared.isRunning {
            Engine.shared.start()
        }
        AppState.shared.tapRunning = Engine.shared.isRunning
    }

    static func pause(reason: String) {
        Engine.shared.stop()
        AppState.shared.pausedReason = reason
        AppState.shared.tapRunning = false
    }

    /// Two copies (e.g. two versions, also old ones under the previous app id) would both reverse
    /// the wheel and cancel each other out. Returns false when this copy quits.
    private func resolveOtherInstances() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let ids = Set([Bundle.main.bundleIdentifier ?? "", legacyBundleID])
        let others = ids.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { $0.processIdentifier != me }
        guard !others.isEmpty else { return true }
        let otherVersion = others.first?.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String } ?? "?"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("GoodMouse %@ is already running", otherVersion)
        alert.informativeText = L("Only one GoodMouse can run at a time. Quit version %@ and use this one (%@)?", otherVersion, appVersion)
        alert.addButton(withTitle: L("Use %@", appVersion))
        alert.addButton(withTitle: L("Keep %@", otherVersion))
        guard alert.runModal() == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return false
        }
        for app in others { app.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        for app in others where !app.isTerminated { app.forceTerminate() }
        return true
    }

    /// Identity of the executable on disk (inode + modification time); changes on delete or rebuild.
    private static func executableID() -> String? {
        guard let path = Bundle.main.executablePath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return "\(attrs[.systemFileNumber] ?? 0)-\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    /// Opening the app again (Spotlight, Finder) brings the hidden menu bar icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        UserDefaults.standard.set(true, forKey: "showMenuBarIcon")
        return false
    }
}

/// The quick panel under the menu bar icon: everyday settings at a glance. Its size never changes
/// while open; the rarely used options are in the Advanced options window.
struct QuickPanel: View {
    @ObservedObject private var s = Settings.shared
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var updater = Updater.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var trackingPosition = PointerSpeed.position(of: PointerSpeed.current())
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: "GoodMouse").font(.headline)
                Text(appVersion).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Toggle(L("Enabled"), isOn: $s.enabled).toggleStyle(.switch).labelsHidden()
            }
            if let reason = state.pausedReason {
                VStack(alignment: .leading, spacing: 6) {
                    Text(reason).foregroundStyle(.orange)
                    Button(L("Resume")) {
                        state.pausedReason = nil
                        (NSApp.delegate as? AppDelegate)?.checkHealth()
                    }
                }
            } else if !state.tapRunning {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Needs Accessibility permission.")).foregroundStyle(.orange)
                    Button(L("Open Accessibility settings")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                }
            }

            if updater.autoCheck == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Check for updates automatically?"))
                    caption(updatePrivacyText)
                    HStack {
                        Button(L("No")) { updater.setAutoCheck(false) }
                        Button(L("Yes")) { updater.setAutoCheck(true) }
                    }
                }
            }
            UpdateRow(includingSkipped: false)

            Divider()
            Text(L("Wheel")).font(.subheadline.bold())
            Toggle(L("Reverse wheel direction (opposite of trackpad)"), isOn: $s.reverse)
            Toggle(L("Smooth scrolling (Windows style)"), isOn: $s.smooth)
            SliderRow(title: L("Distance per notch"), value: $s.pxPerNotch, range: 30...300, step: 10, format: "%.0f px")
            HStack {
                Text(L("Zoom: hold"))
                TriggerRecorder(trigger: $s.zoomTrigger)
                Text(L("+ wheel"))
                Spacer()
            }
            if s.zoomTrigger != 0 {
                caption(L("One zoom step (⌘+ / ⌘−) per notch, like Ctrl+wheel on Windows. %@ + middle click: back to 100 %%.", modifierSymbols(CGEventFlags(rawValue: s.zoomTrigger))))
            }

            Divider()
            Text(L("Pointer")).font(.subheadline.bold())
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(L("Tracking speed"))
                    Spacer()
                    Text(String(format: "%.2f", PointerSpeed.value(atPosition: trackingPosition)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $trackingPosition, in: 0...Double(PointerSpeed.ticks.count - 1)) {
                    EmptyView()
                } minimumValueLabel: {
                    Text(L("Slow")).font(.caption)
                } maximumValueLabel: {
                    Text(L("Fast")).font(.caption)
                }
                .onChange(of: trackingPosition) { p in PointerSpeed.set(PointerSpeed.value(atPosition: p)) }
                caption(L("Same setting as System Settings → Mouse → Tracking speed."))
            }

            Divider()
            Text(L("Dock: move app to this screen")).font(.subheadline.bold())
            Toggle(L("Middle-click a Dock icon"), isOn: $s.dockMiddleClick)
            HStack {
                Text(L("Click a Dock icon while holding"))
                TriggerRecorder(trigger: $s.dockModifier)
            }
            caption(L("Moves the app's windows to the screen under the pointer and brings the app to the front, also windows hidden on another desktop (e.g. behind a full-screen app)."))

            Divider()
            Text(L("Buttons")).font(.subheadline.bold())
            Toggle(L("Side buttons: back / forward"), isOn: $s.backForward)
            Toggle(L("Middle-click autoscroll"), isOn: $s.autoscroll)
            Toggle(L("Middle-click on links stays native"), isOn: $s.autoscrollKeepsLinks)
                .disabled(!s.autoscroll)
                .help(L("Links open in a new tab as usual. Tabs and buttons too, where the app exposes them to Accessibility (e.g. Safari, not Chrome)."))

            Divider()
            Toggle(L("Launch at login"), isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            HStack {
                Button(L("Hide menu bar icon")) { showMenuBarIcon = false }
                    .help(L("GoodMouse keeps running. Open it again (e.g. via Spotlight) to show the icon."))
                Spacer()
                Button(L("Advanced options…")) { AdvancedWindow.show() }
                    .help(L("App rules and fine tuning"))
                Spacer()
                Button(L("Quit")) { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 380)
    }
}

/// App rules and fine tuning, in a normal macOS settings window.
struct AdvancedView: View {
    @ObservedObject private var s = Settings.shared
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var updater = Updater.shared
    @State private var newEntry = ""
    @FocusState private var typing: Bool

    var body: some View {
        Form {
            Section(L("App rules")) {
                ForEach($s.appRules, id: \.entry) { $rule in
                    AppRuleRow(rule: $rule) { s.appRules.removeAll { $0.entry == rule.entry } }
                }
                if s.appRules.isEmpty {
                    caption(L("No apps yet."))
                }
                Menu(L("Add a running app…")) {
                    ForEach(runningApps(), id: \.processIdentifier) { app in
                        Button {
                            if let entry = app.ruleEntry { s.addRule(entry) }
                        } label: {
                            if let icon = app.icon { Image(nsImage: smallIcon(icon)) }
                            Text(app.displayName)
                        }
                    }
                }
                LabeledContent(L("Add by name")) {
                    HStack {
                        // Label hidden: a Form right-aligns the text of labelled fields.
                        TextField("", text: $newEntry, prompt: Text(L("App name, bundle id or file name")))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity)
                            .focused($typing)
                            .onSubmit(addTyped)
                        Button(L("Add"), action: addTyped).disabled(newEntry.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if s.appRules.contains(where: { $0.scroll == .classic }) {
                    Stepper(L("Classic: lines per notch: %d", s.excludedLines), value: $s.excludedLines, in: 1...10)
                }
                caption(L("Smooth: like everywhere · Classic: no smoothing or autoscroll, still reversed · Off: GoodMouse ignores the app. 🔍 = zoom allowed. ⇧ = Shift + wheel scrolls sideways (turn off for games)."))
            }

            Section(L("Fine tuning")) {
                SliderRow(title: L("Glide"), value: $s.tauMs, range: 10...120, step: 5, format: "%.0f ms")
                SliderRow(title: L("Bounce filter"), value: $s.bounceMs, range: 0...150, step: 5, format: "%.0f ms")
                caption(L("Bounces filtered: %d", state.bouncesFiltered))
                SliderRow(title: L("Autoscroll speed"), value: $s.autoscrollSpeed, range: 0.3...3, step: 0.1, format: "%.1f×")
                    .disabled(!s.autoscroll)
                Toggle(L("Swap back and forward"), isOn: $s.swapBackForward)
                caption(sideButtonText)
            }

            Section(L("Updates")) {
                Toggle(L("Check for updates automatically"),
                       isOn: Binding(get: { updater.autoCheck == true }, set: { updater.setAutoCheck($0) }))
                caption(updatePrivacyText)
                HStack {
                    Button(L("Check now")) { updater.check(manual: true) }.disabled(updater.busy)
                    Text(updateStatusText).font(.caption).foregroundStyle(.secondary)
                }
                UpdateRow(includingSkipped: true)
                if !updater.canInstall {
                    caption(L("This copy isn't signed with the release certificate (e.g. built from source). Updates open the download page instead of installing themselves."))
                }
                if let feed = updater.testFeed {
                    caption(L("Test source instead of GitHub: %@", feed.absoluteString))
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, minHeight: 300)
    }

    private var updateStatusText: String {
        switch updater.phase {
        case .checking: return L("Checking…")
        case .upToDate: return L("GoodMouse %@ is up to date.", appVersion)
        default:
            guard let date = updater.lastCheck else { return L("Not checked yet.") }
            return L("Last checked: %@", date.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private var sideButtonText: String {
        guard let b = state.lastSideButton else { return L("Last side button: none pressed yet") }
        let back = (b == 3) != s.swapBackForward
        return L("Last side button: #%d → %@", b, back ? L("back") : L("forward"))
    }

    private func addTyped() {
        s.addRule(newEntry)
        newEntry = ""
        typing = false   // done: keys no longer go into the field
    }

    private func runningApps() -> [NSRunningApplication] {
        let listed = Set(s.appRules.map { $0.entry.lowercased() })
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.ruleEntry != nil
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                && !listed.contains($0.ruleEntry!.lowercased()) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
}

private var updatePrivacyText: String {
    L("When it starts and once a day, GoodMouse asks GitHub for the latest version number. GitHub sees your IP address, as with any website; nothing else is sent. Updates are only shown here, never as a notification.")
}

/// "Update available: 2.12" with Skip · View changelog · Update, plus progress and errors.
/// Shown in the quick panel and in Advanced options (there also when skipped).
private struct UpdateRow: View {
    @ObservedObject private var u = Updater.shared
    let includingSkipped: Bool

    var body: some View {
        if let r = u.visible(includingSkipped: includingSkipped) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Update available: %@", r.version.description)).foregroundStyle(.secondary)
                HStack {
                    if u.visible() != nil { Button(L("Skip")) { u.skip() }.disabled(u.busy) }
                    Button(L("View changelog")) { u.openChangelog() }
                    Spacer()
                    Button(u.canInstall ? L("Update") : L("Download…")) { u.install() }.disabled(u.busy)
                }
                if let status { caption(status) }
            }
        } else if case .failed(let message) = u.phase {
            caption(message)
        }
    }

    private var status: String? {
        switch u.phase {
        case .downloading: return L("Downloading…")
        case .installing: return L("Installing… GoodMouse restarts in a moment.")
        case .failed(let message): return message
        default: return nil
        }
    }
}

private func caption(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}

private func smallIcon(_ image: NSImage) -> NSImage {
    let copy = image.copy() as! NSImage
    copy.size = NSSize(width: 16, height: 16)
    return copy
}

/// One app rule: real app name and icon when the entry is a bundle id, scroll mode and zoom switch.
private struct AppRuleRow: View {
    @Binding var rule: AppRule
    let remove: () -> Void

    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.entry)
        HStack(spacing: 6) {
            if let url {
                Image(nsImage: smallIcon(NSWorkspace.shared.icon(forFile: url.path)))
                Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                    .lineLimit(1).truncationMode(.tail)
            } else {
                Image(systemName: "app.dashed").frame(width: 16)
                Text(rule.entry).lineLimit(1).truncationMode(.tail)
                    .help(L("Matched by name"))
            }
            Spacer(minLength: 4)
            Picker(L("Scrolling"), selection: $rule.scroll) {
                Text(L("Smooth")).tag(ScrollRule.smooth)
                Text(L("Classic")).tag(ScrollRule.classic)
                Text(L("Off")).tag(ScrollRule.off)
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            Toggle(isOn: $rule.zoom) { Image(systemName: "magnifyingglass") }
                .toggleStyle(.button)
                .disabled(rule.scroll == .off)
                .help(rule.zoom ? L("Zoom with the wheel allowed") : L("Zoom with the wheel off in this app"))
            Toggle(isOn: $rule.shiftSideways) { Text(verbatim: "⇧") }
                .toggleStyle(.button)
                .help(rule.shiftSideways ? L("Shift + wheel scrolls sideways (macOS default)")
                                         : L("Shift + wheel keeps scrolling vertically in this app"))
            Button(action: remove) { Image(systemName: "minus.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help(L("Remove rule"))
        }
    }
}

/// Click, then press the modifier key(s) to record them (zoom trigger, Dock click). Esc cancels, × turns it off.
private struct TriggerRecorder: View {
    @Binding var trigger: UInt64
    @State private var recording = false
    @State private var peak: CGEventFlags = []
    @State private var hint: String?
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 2) {
            Button {
                recording ? stop() : start()
            } label: {
                Text(recording ? (peak.isEmpty ? (hint ?? L("Press key…")) : modifierSymbols(peak))
                               : (trigger == 0 ? L("Off") : modifierSymbols(CGEventFlags(rawValue: trigger))))
                    .frame(minWidth: 44)
            }
            .help(L("Click, then press ⌘, ⌃, ⌥, ⇧ or fn (or a combination). Esc cancels, × turns it off."))
            if trigger != 0 && !recording {
                Button { trigger = 0 } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help(L("Turn off"))
            }
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        recording = true
        peak = []
        hint = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            if event.type == .keyDown {
                if event.keyCode == 53 { stop() } else { hint = L("Modifier keys only") }   // Esc cancels
                return nil
            }
            let now = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)).intersection(zoomTriggerMask)
            if now.isEmpty {
                if !peak.isEmpty { trigger = peak.rawValue }   // all keys released: take the combination
                stop()
            } else {
                peak.formUnion(now)
            }
            return nil
        }
    }

    private func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        recording = false
    }
}

/// Menu bar icon with the quick panel in a popover, which stays attached to the icon.
final class StatusMenu: NSObject, NSPopoverDelegate {
    static private(set) weak var shared: StatusMenu?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var defaultsObserver: NSObjectProtocol?

    override init() {
        super.init()
        Self.shared = self
        updateIcon(dot: false)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        updateVisibility()
        // "Hide menu bar icon" and reopening the app both write this preference.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            self?.updateVisibility()
        }
        // A small dot on the icon while an update is available and not skipped.
        updateObserver = Updater.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateIcon(dot: Updater.shared.visible() != nil) }
        }
    }

    private var updateObserver: AnyCancellable?
    private var dotShown: Bool?

    private func updateIcon(dot: Bool) {
        guard dot != dotShown, let base = NSImage(systemSymbolName: "computermouse", accessibilityDescription: nil) else { return }
        dotShown = dot
        var image = base
        if dot {
            image = NSImage(size: base.size, flipped: false) { rect in
                base.draw(in: rect)
                let d: CGFloat = 5
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - d, y: rect.maxY - d, width: d, height: d)).fill()
                return true
            }
            image.isTemplate = true
        }
        image.accessibilityDescription = dot ? L("GoodMouse, update available") : "GoodMouse"
        item.button?.image = image
    }

    private var iconShown: Bool?

    private func updateVisibility() {
        let show = UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true
        // Setting isVisible writes the defaults itself, which calls this again: act on real changes only.
        guard show != iconShown else { return }
        iconShown = show
        item.isVisible = show
        if !show { close() }
    }

    func close() { popover.performClose(nil) }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { close(); return }
        // A fresh view each time, so it shows current values (e.g. tracking speed changed in System Settings).
        let host = NSHostingController(rootView: QuickPanel())
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        NSApp.activate(ignoringOtherApps: true)   // key window: the key recorder needs it
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil   // ends key recording and monitors of the old view
    }
}

/// The Advanced options window, created once and kept (closing only hides it).
enum AdvancedWindow {
    private static var window: NSWindow?

    static func show() {
        StatusMenu.shared?.close()
        if window == nil {
            let host = NSHostingController(rootView: AdvancedView())
            host.sizingOptions = [.minSize]   // freely resizable; the form scrolls inside
            let w = NSWindow(contentViewController: host)
            w.title = L("GoodMouse Advanced Options")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            let maxHeight = (NSScreen.main?.visibleFrame.height ?? 800) - 40
            w.setContentSize(NSSize(width: 520, height: min(620, maxHeight)))
            w.center()
            w.setFrameAutosaveName("AdvancedOptions")   // reopens where the user left it
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // AppKit would focus the text field on open; it should only take keys after a click into it.
        window?.makeFirstResponder(nil)
        DispatchQueue.main.async { window?.makeFirstResponder(nil) }
    }
}

private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
        }
    }
}
