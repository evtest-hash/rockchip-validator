import Foundation

/// The app's build identity, stamped during packaging.
/// Reading it is what lets a report be traced back to the build that produced it.
enum AppVersion {

    #if os(Linux)
    /// The package places app.version beside the executable (version, then optional commit).
    /// A different RKVAL_TOOLS_DIR changes the tools, never the identity of this executable.
    private static let stamp: [String] = {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return [] }
        let dir = exe.path == "/usr/bin/rkval" ? BundledTools.installedDirectory : exe.deletingLastPathComponent()
        guard let text = try? String(contentsOf: dir.appendingPathComponent("app.version"), encoding: .utf8)
        else { return [] }
        return text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }()

    static var short: String { stamp.first ?? "" }
    static var commit: String { stamp.dropFirst().first ?? "" }
    #else
    /// From `git describe --tags --always --dirty`, e.g. "0.2.0-9-g45528b9".
    static var short: String { plist("CFBundleShortVersionString") }

    /// The short commit hash, which maps a build back to a commit.
    static var commit: String { plist("CFBundleVersion") }

    private static func plist(_ key: String) -> String {
        (Bundle.main.infoDictionary?[key] as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }
    #endif

    /// Operator-facing form of this build.
    static var display: String { display(short: short, commit: commit) }

    /// Kept pure so the formatting is testable without a stamped bundle.
    /// An unstamped build says so rather than showing a made-up number: `swift build` and
    /// `swift test` products carry no Info.plist, and an invented version would be
    /// indistinguishable from a packaged one once it reached a report.
    static func display(short: String, commit: String) -> String {
        guard !short.isEmpty else { return "开发构建（未打版本号）" }
        // `git describe` already embeds the hash unless HEAD is exactly a tag.
        return commit.isEmpty || short.contains(commit) ? short : "\(short) (\(commit))"
    }
}
