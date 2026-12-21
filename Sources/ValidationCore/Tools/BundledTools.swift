import Foundation

/// Location of the bundled tools and board-side scripts. Packaging: docs/decisions.md.
enum BundledTools {

    #if os(Linux)
    static let installedDirectory = URL(fileURLWithPath: "/usr/lib/rockchip-validator", isDirectory: true)

    /// An explicit tool set is self-contained so a missing test double cannot invoke a real tool.
    private static var toolsOverride: String? { ProcessInfo.processInfo.environment["RKVAL_TOOLS_DIR"] }
    #endif

    static var helpersDirectory: URL? {
        #if os(Linux)
        if let path = toolsOverride {
            return path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        if FileManager.default.fileExists(atPath: installedDirectory.path) { return installedDirectory }
        let vendor = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/bin", isDirectory: true)
        return FileManager.default.fileExists(atPath: vendor.path) ? vendor : nil
        #else
        // Normal case: the executable lives in Contents/MacOS, Helpers is its sibling.
        let exe = Bundle.main.bundleURL
        let inBundle = exe.appendingPathComponent("Contents/Helpers", isDirectory: true)
        if FileManager.default.fileExists(atPath: inBundle.path) { return inBundle }

        // During development (swift run, swift test) there is no bundle structure.
        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            dir.deleteLastPathComponent()
            if dir.pathComponents.count <= 1 { break }
            let vendor = dir.appendingPathComponent("Vendor/bin", isDirectory: true)
            if FileManager.default.fileExists(atPath: vendor.path) { return vendor }
        }
        return nil
        #endif
    }

    static func tool(_ name: String) -> String? {
        #if os(Linux)
        if name == "adb", toolsOverride == nil {
            return FileManager.default.isExecutableFile(atPath: "/usr/bin/adb") ? "/usr/bin/adb" : nil
        }
        #endif
        guard let dir = helpersDirectory else { return nil }
        let path = dir.appendingPathComponent(name).path
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    static var ddrCli: String?   { tool("RockchipDDRTestUtilityCLI") }
    static var flashTool: String? { tool("rockchip-flash-tool-cli") }
    static var adb: String?      { tool("adb") }

    /// Versions of the bundled tools, generated from tools.lock by Packaging/fetch-tools.sh.
    /// Read once: the bundle cannot change while the application runs, and the record is now
    /// written after every completed item rather than once at the end of a run.
    static let toolVersions: [String] = readToolVersions()

    private static func readToolVersions() -> [String] {
        #if os(Linux)
        let roots = [helpersDirectory]
        #else
        // In the shipped bundle the file lives in Resources rather than Helpers.
        let roots = [Bundle.main.resourceURL, helpersDirectory]
        #endif
        let candidates = roots.compactMap { $0?.appendingPathComponent("tools.version") }
        guard let txt = candidates.lazy
            .compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first
        else { return [] }
        // Split on isNewline rather than on "\n".
        return txt.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A board-side script, bundled verbatim.
    static func payload(_ name: String) -> String? {
        guard let url = Bundle.module.url(forResource: "payloads/\(name)",
                                          withExtension: nil)
                ?? Bundle.module.url(forResource: name, withExtension: nil,
                                     subdirectory: "payloads")
        else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Which tools are missing.
    static var missingTools: [String] {
        [("adb", adb), ("rockchip-flash-tool-cli", flashTool),
         ("RockchipDDRTestUtilityCLI", ddrCli)]
            .filter { $0.1 == nil }.map(\.0)
    }
}
