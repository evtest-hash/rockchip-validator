import Foundation
import ValidationCore
import ValidationSession

struct DraftInput: Decodable {
    var model: BoardModel?
    var flow: ValidationFlow?
    var selection: BatchSelection?
    var confirmed: Set<String>?
    var refresh: Bool?
}

/// The browser edits a private draft. Only the USB scan and reservations are shared.
struct Draft: Encodable {
    struct Model: Encodable { let code, displayName, chip: String }
    struct Flow: Encodable { let id, displayName: String }
    struct Port: Encodable { let deviceID, socket: String }
    struct Phase: Encodable { let id, title, detail: String }
    struct Amount: Encodable {
        let value: Int
        let title: String
    }
    struct Item: Encodable {
        let code, title, method: String
        let isOptional, isRecordOnly: Bool
        let impliedBy: String?
        let locked, selected: Bool
    }

    let selection: BatchSelection
    let confirmed: [String]
    let models = BoardModel.catalog.map { Model(code: $0.code, displayName: $0.displayName, chip: $0.chip) }
    let flows = ValidationFlow.allCases.map { Flow(id: $0.id, displayName: $0.displayName) }
    let phases = BurninPhase.allCases.map { Phase(id: $0.id, title: $0.title, detail: $0.detail) }
    let amounts = [
        "burninSeconds": BatchSelection.burninAmounts.map(Amount.init),
        "cycles": BatchSelection.cycleAmounts.map(Amount.init),
        "emmcTargetN": BatchSelection.emmcAmounts.map(Amount.init),
    ]
    let candidates: [Port]
    let claimedNote: String
    let items: [Item]
    let estimatedDuration, phaseDuration: String
    let hasLongRun, needsImage, allSelected: Bool

    init(_ input: DraftInput, attached: [MaskromScan.Board], busy: Set<String>) {
        var draft = input.selection ?? BatchSelection()
        if let model = input.model, model != draft.model { draft.model = model }
        if let flow = input.flow, flow != draft.flow { draft.flow = flow }
        selection = draft
        let boards = draft.boards(attached, excluding: busy)
        candidates = boards.candidates.map { Port(deviceID: $0.deviceID, socket: $0.socket) }
        confirmed = candidates.map(\.deviceID).filter { input.confirmed?.contains($0) ?? true }
        claimedNote = BatchSelection.claimedNote(claimed: boards.claimed, others: boards.otherModel)
        let selected = Set(draft.resolvedItems.map(\.code))
        items = TestItem.items(for: draft.flow, model: draft.model).map { item in
            Item(code: item.code, title: item.title, method: item.method, isOptional: item.isOptional,
                 isRecordOnly: item.isRecordOnly, impliedBy: item.impliedBy,
                 locked: TestItem.isLocked(item, picked: draft.picked, flow: draft.flow, model: draft.model),
                 selected: selected.contains(item.code))
        }
        estimatedDuration = draft.estimatedDuration
        hasLongRun = draft.hasLongRun
        needsImage = draft.needsImage
        allSelected = draft.allSelected
        phaseDuration = TestItem.hoursText(draft.scale.burninSeconds)
    }
}
