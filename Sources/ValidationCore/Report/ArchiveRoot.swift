import Foundation

/// Where batches land when the caller does not say.
///
/// One place, shared by the command line and the interface, so a run started either way ends up
/// somewhere the other can find.
public enum ArchiveRoot {
    public static var `default`: URL {
        #if os(Linux)
        return linuxRoot(environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory())
        #else
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        return docs.appendingPathComponent("Rockchip 物料验证", isDirectory: true)
        #endif
    }

    #if os(Linux)
    static func linuxRoot(environment: [String: String], home: String) -> URL {
        // systemd provides the service's writable directory through StateDirectory=.
        if let state = environment["STATE_DIRECTORY"], state.hasPrefix("/") {
            return URL(fileURLWithPath: state, isDirectory: true)
        }
        let data = environment["XDG_DATA_HOME"] ?? ""
        let root = data.hasPrefix("/") ? data : "\(home)/.local/share"
        return URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("rockchip-validator", isDirectory: true)
    }
    #endif
}
