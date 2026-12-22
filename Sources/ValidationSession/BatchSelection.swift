import Foundation
import ValidationCore

/// Each window or browser keeps its own draft. Starting a batch copies its values.
package struct BatchSelection: Codable {
    // The native and browser pickers offer the same amounts and labels.
    package static let burninAmounts = [
        (43_200, "12 小时/段（默认）"), (21_600, "6 小时/段"),
        (7_200, "2 小时/段"), (1_800, "30 分钟/段"),
        (600, "10 分钟/段"), (60, "1 分钟/段"),
    ]
    package static let cycleAmounts = [
        (3_000, "3000 次（默认）"), (1_000, "1000 次"),
        (300, "300 次"), (100, "100 次"), (20, "20 次"), (5, "5 次"),
    ]
    package static let emmcAmounts = [
        (20, "20 次全盘写（默认）"), (10, "10 次"),
        (5, "5 次"), (2, "2 次"), (1, "1 次"),
    ]

    package var model: BoardModel { didSet { resetSelection() } }
    package var flow: ValidationFlow { didSet { resetSelection() } }
    package var picked: Set<String> = []
    package var burninPhases = Set(BurninPhase.allCases)
    package var scale = RunScale.default

    package init(model: BoardModel = .az08, flow: ValidationFlow = .ddr) {
        self.model = model
        self.flow = flow
        resetSelection()
    }

    private mutating func resetSelection() {
        picked = Set(TestItem.optionalItems(for: flow, model: model).map(\.code))
        burninPhases = Set(BurninPhase.allCases)
        scale = .default
    }

    package mutating func setScale(_ keyPath: WritableKeyPath<RunScale, Int>, _ value: Int) {
        scale[keyPath: keyPath] = max(1, value)
    }

    package var resolvedItems: [TestItem] {
        TestItem.resolveSelection(picked, flow: flow, model: model)
    }

    package var hasLongRun: Bool { resolvedItems.contains(where: \.isLongRunning) }
    package var needsImage: Bool { resolvedItems.contains(where: { TestItem.flashCodes.contains($0.code) }) }

    package var estimatedDuration: String {
        let codes = Set(resolvedItems.map(\.code))
        var parts: [String] = []
        if codes.contains("T06") {
            parts.append("拷机 \(TestItem.hoursText(scale.burninSeconds * burninPhases.count))")
        }
        if codes.contains("T07") { parts.append("休眠唤醒 \(scale.cycles) 次") }
        if codes.contains("T08") { parts.append("重启 \(scale.cycles) 次") }
        if codes.contains("E05") { parts.append("eMMC 拷机 \(scale.emmcTargetN) 次全盘写") }
        return parts.isEmpty ? "本次不含长测项" : parts.joined(separator: "；")
    }

    package func boards(_ attached: [MaskromScan.Board], excluding held: Set<String>)
        -> (candidates: [MaskromScan.Board], claimed: Int, otherModel: Int) {
        let matching = attached.filter { $0.matches(model.soc) }
        let free = matching.filter { !held.contains($0.deviceID) }
        return (free, matching.count - free.count, attached.count - matching.count)
    }

    package static func claimedNote(claimed: Int, others: Int) -> String {
        var parts: [String] = []
        if others > 0  { parts.append("\(others) 块其它型号") }
        if claimed > 0 { parts.append("\(claimed) 块已在其它批次中") }
        return parts.isEmpty ? "" : "另有 " + parts.joined(separator: "、") + "，不在本批次候选内"
    }

    package var allSelected: Bool {
        picked == Set(TestItem.optionalItems(for: flow, model: model).map(\.code))
            && burninPhases.count == BurninPhase.allCases.count
    }
}
