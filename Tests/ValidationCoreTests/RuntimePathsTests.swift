import Foundation
import XCTest
@testable import ValidationCore

final class RuntimePathsTests: XCTestCase {
    func testSwiftPMIncludesAllBoardScripts() throws {
        for name in ["t06_burnin.sh", "t07_suspend.sh", "t08_reboot.sh", "e05_burnin.sh"] {
            let script = try XCTUnwrap(BundledTools.payload(name), name)
            XCTAssertTrue(script.hasPrefix("#!/bin/"), name)
        }
    }

    func testUnstampedAndPackagedVersions() {
        XCTAssertEqual(AppVersion.display(short: "", commit: ""), "开发构建（未打版本号）")
        XCTAssertEqual(AppVersion.display(short: "2.1", commit: "abc1234"), "2.1 (abc1234)")
        XCTAssertEqual(AppVersion.display(short: "2.1-gabc1234", commit: "abc1234"), "2.1-gabc1234")
    }

    #if os(Linux)
    func testArchiveRootUsesTheServiceDirectoryOrUserData() {
        let home = "/home/operator"
        var env = ["STATE_DIRECTORY": "/var/lib/rockchip-validator", "XDG_DATA_HOME": "/data"]
        XCTAssertEqual(ArchiveRoot.linuxRoot(environment: env, home: home).path, "/var/lib/rockchip-validator")
        env.removeValue(forKey: "STATE_DIRECTORY")
        XCTAssertEqual(ArchiveRoot.linuxRoot(environment: env, home: home).path, "/data/rockchip-validator")
        env["XDG_DATA_HOME"] = "relative"
        XCTAssertEqual(ArchiveRoot.linuxRoot(environment: env, home: home).path,
                       "/home/operator/.local/share/rockchip-validator")
    }
    #endif
}
