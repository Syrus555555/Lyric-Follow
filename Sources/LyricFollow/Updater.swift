import Foundation
import AppKit

/// Checks this app's GitHub Releases for a newer build and installs it in place.
@MainActor
final class Updater: ObservableObject {
    struct Release: Equatable {
        let build: Int
        let name: String
        let notes: String
        let downloadURL: URL
    }

    static let repo = "Syrus555555/Lyric-Follow"

    @Published var available: Release?
    @Published var status = ""
    @Published var isWorking = false

    var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    }
    var currentVersionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return "\(short) (build \(currentBuild))"
    }

    func check(silent: Bool) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        if !silent { status = "Checking for updates…" }
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.timeoutInterval = 15
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                if !silent { status = "Couldn't reach GitHub to check for updates." }
                return
            }
            let rel = try JSONDecoder().decode(GHRelease.self, from: data)
            let build = Int(rel.tag_name.replacingOccurrences(of: "build-", with: "")) ?? 0
            guard let asset = rel.assets.first(where: { $0.name.hasSuffix(".zip") }),
                  let url = URL(string: asset.browser_download_url) else {
                if !silent { status = "The latest release has no download yet." }
                return
            }
            if build > currentBuild {
                available = Release(build: build, name: rel.name ?? "Build \(build)", notes: rel.body ?? "", downloadURL: url)
                status = "Update available: build \(build)"
            } else {
                available = nil
                if !silent { status = "You're up to date (build \(currentBuild))." }
            }
        } catch {
            if !silent { status = "Update check failed: \(error.localizedDescription)" }
        }
    }

    /// Download, unzip, swap the app bundle, and relaunch.
    func install() async {
        guard let release = available, !isWorking else { return }
        isWorking = true
        status = "Downloading build \(release.build)…"
        do {
            let (tmpZip, _) = try await URLSession.shared.download(from: release.downloadURL)
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("LyricFollowUpdate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let zip = work.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tmpZip, to: zip)

            status = "Installing…"
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
            let newApp = work.appendingPathComponent("LyricFollow.app")
            guard FileManager.default.fileExists(atPath: newApp.path) else {
                throw NSError(domain: "Updater", code: 1, userInfo: [NSLocalizedDescriptionKey: "Downloaded update didn't contain LyricFollow.app"])
            }

            let dest = Bundle.main.bundleURL
            let script = work.appendingPathComponent("install.sh")
            let body = """
            #!/bin/bash
            PID="$1"; NEW="$2"; DEST="$3"
            while kill -0 "$PID" 2>/dev/null; do sleep 0.3; done
            rm -rf "$DEST.old"
            mv "$DEST" "$DEST.old" && mv "$NEW" "$DEST" && rm -rf "$DEST.old"
            if [ ! -d "$DEST" ] && [ -d "$DEST.old" ]; then mv "$DEST.old" "$DEST"; fi
            xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
            open "$DEST"
            """
            try body.write(to: script, atomically: true, encoding: .utf8)

            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), newApp.path, dest.path]
            try p.run()

            status = "Restarting…"
            NSApp.terminate(nil)
        } catch {
            status = "Update failed: \(error.localizedDescription). You can download it from GitHub instead."
            isWorking = false
        }
    }

    func openReleasesPage() {
        NSWorkspace.shared.open(URL(string: "https://github.com/\(Self.repo)/releases/latest")!)
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "Updater", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(tool) failed (\(p.terminationStatus))"])
        }
    }

    private struct GHRelease: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let assets: [GHAsset]
    }
    private struct GHAsset: Decodable {
        let name: String
        let browser_download_url: String
    }
}
