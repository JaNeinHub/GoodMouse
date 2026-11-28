import Foundation
import Testing
@testable import GoodMouse

@Suite struct VersionTests {
    private func v(_ s: String) -> AppVersion { AppVersion(s)! }

    @Test func parsing() {
        #expect(v("v2.11").numbers == [2, 11])
        #expect(v("2.11.3").numbers == [2, 11, 3])
        #expect(v("2.11b").suffix == "b")
        #expect(v("v2.11").description == "2.11")
        for bad in ["", "v", "2..1", "2.", ".2", "2.11-beta", "2.11 b", "1.2.3.4.5", "dev", "2.1a1"] {
            #expect(AppVersion(bad) == nil, "\(bad)")
        }
    }

    @Test func ordering() {
        #expect(v("2.9") < v("2.10"))
        #expect(v("2.10") < v("2.11a"))
        #expect(v("2.11a") < v("2.11b"))
        #expect(v("2.11b") < v("2.11"))
        #expect(v("2.11") < v("2.11.1"))
        #expect(v("2.11.1") < v("2.12"))
        #expect(v("2.12") < v("3"))
        #expect(v("2.11z") < v("2.11aa"))
        #expect(v("2.11") == v("2.11.0"))
        #expect(v("v2.11") == v("2.11"))
        #expect(!(v("2.11") < v("2.11")))
    }
}

@Suite struct ReleaseParsingTests {
    @Test func githubFormat() throws {
        let json = """
        {"tag_name":"v2.12","html_url":"https://github.com/JaNeinHub/GoodMouse/releases/tag/v2.12",
         "draft":false,"prerelease":false,
         "assets":[{"name":"notes.txt","browser_download_url":"https://example.com/notes.txt"},
                   {"name":"GoodMouse-2.12.zip","browser_download_url":"https://example.com/GoodMouse-2.12.zip"}]}
        """
        let r = try #require(try Release.parse(Data(json.utf8)))
        #expect(r.version == AppVersion("2.12")!)
        #expect(r.zipURL?.lastPathComponent == "GoodMouse-2.12.zip")
        #expect(r.pageURL.host == "github.com")
    }

    @Test func prereleaseIgnored() throws {
        let json = #"{"tag_name":"v3.0","html_url":"https://github.com/x","prerelease":true,"assets":[]}"#
        #expect(try Release.parse(Data(json.utf8)) == nil)
    }

    @Test func insecureLinksDropped() throws {
        let json = #"{"tag_name":"v3.0","html_url":"https://github.com/x","assets":[{"name":"GoodMouse-3.0.zip","browser_download_url":"http://example.com/a.zip"}]}"#
        #expect(try Release.parse(Data(json.utf8))?.zipURL == nil)
        let page = #"{"tag_name":"v3.0","html_url":"javascript:alert(1)","assets":[]}"#
        #expect(throws: UpdateError.self) { try Release.parse(Data(page.utf8)) }
    }
}

@Suite struct InstallTests {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("gm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func fakeApp(_ dir: URL, _ name: String, content: String) throws -> URL {
        let app = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try content.write(to: app.appendingPathComponent("Contents/marker"), atomically: true, encoding: .utf8)
        return app
    }

    private func marker(_ app: URL) -> String? {
        try? String(contentsOf: app.appendingPathComponent("Contents/marker"), encoding: .utf8)
    }

    @Test func swapsAndKeepsOld() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let target = try fakeApp(dir, "GoodMouse.app", content: "old")
        let new = try fakeApp(try tempDir(), "GoodMouse.app", content: "new")
        let bin = dir.appendingPathComponent("bin")
        try UpdateInstaller.replace(target, with: new) { url in
            try FileManager.default.moveItem(at: url, to: bin); return bin
        }
        #expect(marker(target) == "new")
        #expect(marker(bin) == "old")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".GoodMouse-update") }
        #expect(left.isEmpty)
    }

    @Test func failedDiscardLeavesOldInPlace() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let target = try fakeApp(dir, "GoodMouse.app", content: "old")
        let new = try fakeApp(try tempDir(), "GoodMouse.app", content: "new")
        struct Nope: Error {}
        #expect(throws: Nope.self) { try UpdateInstaller.replace(target, with: new) { _ in throw Nope() } }
        #expect(marker(target) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["GoodMouse.app"])
    }
}

/// Signature checks on real, tiny app bundles. Needs the release signing identity in the keychain
/// (set GOODMOUSE_SIGN_IDENTITY, default "JaNein Signing"); skipped where it's missing.
@Suite struct SignatureTests {
    static let identity = ProcessInfo.processInfo.environment["GOODMOUSE_SIGN_IDENTITY"] ?? "JaNein Signing"
    static let available: Bool = {
        let out = run("/usr/bin/security", ["find-identity", "-p", "codesigning"]).output
        return out.contains("\"\(identity)\"")
    }()

    @discardableResult
    static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func makeApp(_ dir: URL, _ name: String, id: String = "io.github.janeinhub.GoodMouse",
                         version: String, sign: String) throws -> URL {
        let app = dir.appendingPathComponent(name).appendingPathComponent("GoodMouse.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macos.appendingPathComponent("GoodMouse").path)
        let plist: NSDictionary = ["CFBundleIdentifier": id, "CFBundleExecutable": "GoodMouse",
                                   "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
        plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let r = Self.run("/usr/bin/codesign", ["--force", "--sign", sign, "--timestamp=none", app.path])
        #expect(r.status == 0, "\(r.output)")
        return app
    }

    @Test(.enabled(if: SignatureTests.available)) func onlySameSignerAccepted() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gm-sig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ref = try makeApp(dir, "ref", version: "2.11", sign: Self.identity)
        let good = try makeApp(dir, "good", version: "2.12", sign: Self.identity)
        let adhoc = try makeApp(dir, "adhoc", version: "2.12", sign: "-")
        let otherID = try makeApp(dir, "other", id: "com.example.Other", version: "2.12", sign: Self.identity)
        let tampered = try makeApp(dir, "tampered", version: "2.12", sign: Self.identity)
        try Data([0]).write(to: tampered.appendingPathComponent("Contents/MacOS/extra"))
        let v212 = AppVersion("2.12")!

        #expect(Updater.hasCertificate(ref))
        #expect(!Updater.hasCertificate(adhoc))
        try Updater.verify(good, expected: v212, reference: ref)
        #expect(throws: UpdateError.self) { try Updater.verify(good, expected: AppVersion("2.13")!, reference: ref) }
        #expect(throws: UpdateError.self) { try Updater.verify(adhoc, expected: v212, reference: ref) }
        #expect(throws: UpdateError.self) { try Updater.verify(otherID, expected: v212, reference: ref) }
        #expect(throws: UpdateError.self) { try Updater.verify(tampered, expected: v212, reference: ref) }
        // An ad-hoc copy can't verify anything (its requirement is its own hash).
        #expect(throws: UpdateError.self) { try Updater.verify(good, expected: v212, reference: adhoc) }
    }

    @Test(.enabled(if: SignatureTests.available)) func downloadUnpacksZip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gm-zip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try makeApp(dir, "src", version: "2.12", sign: Self.identity)
        let zip = dir.appendingPathComponent("GoodMouse-2.12.zip")
        Self.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        let unpacked = try await Updater.download(zip)
        defer { try? FileManager.default.removeItem(at: unpacked.deletingLastPathComponent().deletingLastPathComponent()) }
        #expect(unpacked.lastPathComponent == "GoodMouse.app")
        try Updater.verify(unpacked, expected: AppVersion("2.12")!, reference: app)
    }
}
