import AppKit
import Combine
import Security

/// Version number x, x.y, x.y.z (or x.y.z.w), optionally with a "v" in front (GitHub tags) and a
/// letter suffix for test builds, which come before the version itself: 2.11a < 2.11b < 2.11 < 2.11.1.
/// Missing parts count as 0, so 2.11 == 2.11.0.
struct AppVersion: Comparable, CustomStringConvertible {
    let numbers: [Int]
    let suffix: String
    let description: String

    init?(_ text: String) {
        var s = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        let digits = s.prefix { ($0.isASCII && $0.isNumber) || $0 == "." }
        let rest = s.dropFirst(digits.count)
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.count < 9 }),
              rest.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        numbers = parts.map { Int($0)! }
        suffix = rest.lowercased()
        description = String(s)
    }

    private func number(_ i: Int) -> Int { i < numbers.count ? numbers[i] : 0 }

    static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.numbers.count, b.numbers.count) where a.number(i) != b.number(i) {
            return a.number(i) < b.number(i)
        }
        if a.suffix.isEmpty != b.suffix.isEmpty { return !a.suffix.isEmpty }   // test build first
        return (a.suffix.count, a.suffix) < (b.suffix.count, b.suffix)
    }
}

/// A published release: version, its GitHub page (changelog) and the app zip.
struct Release: Equatable {
    let version: AppVersion
    let pageURL: URL
    let zipURL: URL?

    /// GitHub's "latest release" JSON (the local test feed uses the same format).
    static func parse(_ data: Data) throws -> Release? {
        struct Asset: Decodable { let name: String; let browser_download_url: String }
        struct JSON: Decodable {
            let tag_name: String
            let html_url: String
            let draft: Bool?
            let prerelease: Bool?
            let assets: [Asset]?
        }
        let r = try JSONDecoder().decode(JSON.self, from: data)
        if r.draft == true || r.prerelease == true { return nil }
        guard let v = AppVersion(r.tag_name), let page = safeURL(r.html_url) else { throw UpdateError.badData }
        let assets = r.assets ?? []
        let zip = assets.first { $0.name == "GoodMouse-\(v).zip" } ?? assets.first { $0.name.hasSuffix(".zip") }
        return Release(version: v, pageURL: page, zipURL: zip.flatMap { safeURL($0.browser_download_url) })
    }

    /// Only https (and file, for the local test feed).
    private static func safeURL(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https" || u.isFileURL else { return nil }
        return u
    }
}

enum UpdateError: Error {
    case network, badData, download, signature, notWritable, launch, installFailed
}

/// Update check and self-update. Nothing goes over the network unless the user said yes to
/// automatic checks or clicked "Check now". The result is only shown inside GoodMouse (quick panel,
/// Advanced options, a dot on the menu bar icon); GoodMouse never interrupts with it.
/// Main thread only.
final class Updater: ObservableObject {
    static let shared = Updater()

    enum Phase: Equatable { case idle, checking, upToDate, downloading, installing, failed(String) }

    /// nil: not asked yet (the quick panel asks once).
    @Published private(set) var autoCheck: Bool?
    /// Newest release, when it is newer than this copy.
    @Published private(set) var available: Release?
    @Published private(set) var skipped: String?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastCheck: Date?

    let current = AppVersion(appVersion)
    /// Self-update needs an app bundle signed with a certificate: the update must carry the same
    /// signature. Ad-hoc builds (e.g. built from source) get a download link instead. Found out in
    /// start(), off the main thread (Security calls there trigger a performance warning).
    @Published private(set) var canInstall = false

    static let githubFeed = URL(string: "https://api.github.com/repos/JaNeinHub/GoodMouse/releases/latest")!
    /// Hidden setting for testing the whole update locally: a file:// URL of a JSON file in GitHub's format.
    var testFeed: URL? { d.string(forKey: "updateFeedURL").flatMap(URL.init(string:)) }

    private let d = UserDefaults.standard
    private var timer: Timer?
    private static let session = URLSession(configuration: .ephemeral)   // no cookies, no cache
    private static let tempPrefix = "GoodMouse-update-"

    private init() {
        autoCheck = d.object(forKey: "updateCheck") as? Bool
        skipped = d.string(forKey: "skippedUpdate")
        lastCheck = d.object(forKey: "lastUpdateCheck") as? Date
    }

    /// The update to show: newer, and not skipped (Advanced options also shows a skipped one).
    func visible(includingSkipped: Bool = false) -> Release? {
        guard let r = available else { return nil }
        if !includingSkipped, let s = skipped.flatMap(AppVersion.init), s == r.version { return nil }
        return r
    }

    var busy: Bool { phase == .checking || phase == .downloading || phase == .installing }

    #if DEBUG
    /// Snapshot.swift: show the question and an update without asking GitHub.
    func pretend(_ r: Release?, autoCheck: Bool?) { available = r; self.autoCheck = autoCheck }
    #endif

    /// At launch: report a failed install, clean up, then check once (if allowed) and once a day.
    func start() {
        if d.bool(forKey: "updateInstallFailed") {
            d.removeObject(forKey: "updateInstallFailed")
            phase = .failed(Self.message(.installFailed))
        }
        removeLeftovers()
        let app = Bundle.main.bundleURL
        DispatchQueue.global(qos: .utility).async {
            let ok = app.pathExtension == "app" && Self.hasCertificate(app)
            DispatchQueue.main.async { self.canInstall = ok }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.autoCheck == true { self?.check(manual: false) }
        }
        let t = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            guard let self, self.autoCheck == true else { return }
            if Date().timeIntervalSince(self.lastCheck ?? .distantPast) > 23 * 3600 { self.check(manual: false) }
        }
        t.tolerance = 600
        timer = t
    }

    func setAutoCheck(_ on: Bool) {
        autoCheck = on
        d.set(on, forKey: "updateCheck")
        if on { check(manual: false) } else if !busy { available = nil; phase = .idle }
    }

    func skip() {
        guard let r = available else { return }
        skipped = r.version.description
        d.set(skipped, forKey: "skippedUpdate")
    }

    func openChangelog() {
        if let r = available { NSWorkspace.shared.open(r.pageURL) }
    }

    func check(manual: Bool) {
        guard !busy else { return }
        phase = .checking
        let feed = testFeed ?? Self.githubFeed
        Task {
            let result: Result<Release?, UpdateError>
            do { result = .success(try await Self.fetchLatest(feed)) }
            catch { result = .failure(error as? UpdateError ?? .network) }
            await MainActor.run { self.finishCheck(result, manual: manual) }
        }
    }

    private func finishCheck(_ result: Result<Release?, UpdateError>, manual: Bool) {
        lastCheck = Date()
        d.set(lastCheck, forKey: "lastUpdateCheck")
        switch result {
        case .success(let r):
            if let r, let current, r.version > current {
                available = r
                phase = .idle
            } else {
                available = nil
                phase = manual ? .upToDate : .idle
            }
        case .failure(let e):
            phase = manual ? .failed(Self.message(e)) : .idle
        }
    }

    /// Download, unpack and check the new app, then hand over to it and quit. The new app waits
    /// until this one is gone, swaps itself in and starts.
    func install() {
        guard let r = available, !busy else { return }
        guard canInstall, let zip = r.zipURL else { NSWorkspace.shared.open(r.pageURL); return }
        let target = Bundle.main.bundleURL
        guard Self.canReplace(target) else { phase = .failed(Self.message(.notWritable)); return }
        phase = .downloading
        Task {
            do {
                let app = try await Self.download(zip)
                try Self.verify(app, expected: r.version, reference: target)
                await MainActor.run { self.phase = .installing }
                try Self.launchInstaller(newApp: app, target: target)
                await MainActor.run {
                    Engine.shared.stop()   // out of the input chain before the app file is swapped
                    NSApp.terminate(nil)
                }
            } catch {
                await MainActor.run { self.phase = .failed(Self.message(error as? UpdateError ?? .download)) }
            }
        }
    }

    static func message(_ e: UpdateError) -> String {
        switch e {
        case .network, .badData: return L("Couldn't reach GitHub. Try again later.")
        case .download: return L("The download failed. Try again later.")
        case .signature: return L("The download isn't signed like this copy of GoodMouse, so it was not installed.")
        case .notWritable: return L("GoodMouse can't replace itself in this folder. Move it to Applications, or download the update by hand.")
        case .launch, .installFailed: return L("The update couldn't be installed. This version keeps running.")
        }
    }

    // MARK: - Steps (static, so tests can run them on their own)

    static func fetchLatest(_ url: URL) async throws -> Release? {
        let data: Data
        if url.isFileURL {
            data = try Data(contentsOf: url)
        } else {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("GoodMouse", forHTTPHeaderField: "User-Agent")   // GitHub requires one; no version, no id
            req.setValue("en", forHTTPHeaderField: "Accept-Language")    // not the user's language
            let (body, response) = try await session.data(for: req)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: data = body
            case 404: return nil   // no release published yet
            default: throw UpdateError.network
            }
        }
        return try Release.parse(data)
    }

    /// Downloads and unpacks the zip into a fresh temporary folder; returns the GoodMouse.app in it.
    static func download(_ url: URL) async throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(tempPrefix + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("update.zip")
        if url.isFileURL {
            try fm.copyItem(at: url, to: zip)
        } else {
            var req = URLRequest(url: url, timeoutInterval: 60)
            req.setValue("GoodMouse", forHTTPHeaderField: "User-Agent")
            req.setValue("en", forHTTPHeaderField: "Accept-Language")
            let (file, response) = try await session.download(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.download }
            try fm.moveItem(at: file, to: zip)
        }
        let unpacked = dir.appendingPathComponent("unpacked")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, unpacked.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw UpdateError.download }
        let candidates = [unpacked.appendingPathComponent("GoodMouse.app")]
            + ((try? fm.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)) ?? [])
                .map { $0.appendingPathComponent("GoodMouse.app") }
        guard let app = candidates.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) })
        else { throw UpdateError.download }
        return app
    }

    /// The new app must be the same app (bundle id), the announced version, and satisfy this
    /// copy's designated requirement: same bundle id and the same signing certificate. A release
    /// zip from anyone else, or a modified one, fails here.
    static func verify(_ app: URL, expected: AppVersion, reference: URL) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let refInfo = NSDictionary(contentsOf: reference.appendingPathComponent("Contents/Info.plist")),
              let id = info["CFBundleIdentifier"] as? String, id == refInfo["CFBundleIdentifier"] as? String,
              let v = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), v == expected
        else { throw UpdateError.signature }
        var refCode: SecStaticCode?, newCode: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(reference as CFURL, [], &refCode) == errSecSuccess, let refCode,
              SecCodeCopyDesignatedRequirement(refCode, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &newCode) == errSecSuccess, let newCode
        else { throw UpdateError.signature }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(newCode, flags, requirement) == errSecSuccess else { throw UpdateError.signature }
    }

    static func hasCertificate(_ app: URL) -> Bool {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certs = (info as NSDictionary?)?[kSecCodeInfoCertificates as String] as? [Any] else { return false }
        return !certs.isEmpty
    }

    /// Not from a read-only place (App Translocation, disk image) and the folder is writable.
    static func canReplace(_ app: URL) -> Bool {
        let fm = FileManager.default
        return !app.path.contains("/AppTranslocation/")
            && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
            && fm.isWritableFile(atPath: app.path)
    }

    private static func launchInstaller(newApp: URL, target: URL) throws {
        let p = Process()
        p.executableURL = newApp.appendingPathComponent("Contents/MacOS/GoodMouse")
        p.arguments = [UpdateInstaller.flag, target.path, String(ProcessInfo.processInfo.processIdentifier)]
        do { try p.run() } catch { throw UpdateError.launch }
    }

    private func removeLeftovers() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix(Self.tempPrefix) {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }
}

/// Runs in the NEW app, started by the old one from the temporary folder: waits until the old
/// copy has quit (it leaves the input chain first), swaps the app file and starts the new copy.
/// On failure the old copy is started again and reports it.
enum UpdateInstaller {
    static let flag = "--install-update"

    static func runIfRequested() {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: flag), i + 2 < a.count, let pid = pid_t(a[i + 2]) else { return }
        let target = URL(fileURLWithPath: a[i + 1])
        let deadline = Date().addingTimeInterval(15)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(100_000) }
        var ok = false
        if kill(pid, 0) != 0 {   // never swap the file of a copy that still holds its event tap
            ok = (try? replace(target, with: Bundle.main.bundleURL)) != nil
        }
        if !ok { UserDefaults.standard.set(true, forKey: "updateInstallFailed") }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [target.path]
        try? open.run()
        open.waitUntilExit()
        exit(ok ? 0 : 1)
    }

    /// Copies the new app next to the old one first (nothing is touched if that fails), moves the
    /// old one to the Trash, then renames the copy into place. Puts the old one back on failure.
    static func replace(_ target: URL, with newApp: URL,
                        discard: (URL) throws -> URL? = { url in
                            var trashed: NSURL?
                            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                            return trashed as URL?
                        }) throws {
        let fm = FileManager.default
        let staging = target.deletingLastPathComponent().appendingPathComponent(".GoodMouse-update-\(UUID().uuidString).app")
        try fm.copyItem(at: newApp, to: staging)
        var old: URL?
        do {
            if fm.fileExists(atPath: target.path) { old = try discard(target) }
            try fm.moveItem(at: staging, to: target)
        } catch {
            if let old, !fm.fileExists(atPath: target.path) { try? fm.moveItem(at: old, to: target) }
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
