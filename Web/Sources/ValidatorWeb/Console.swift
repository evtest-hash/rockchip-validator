import JavaScriptKit

@MainActor
func element(_ tag: String, _ classes: String, _ text: String? = nil) -> JSObject {
    let node = document.createElement!(tag).object!
    node.className = .string(classes)
    if let text { node.textContent = .string(text) }
    return node
}

@MainActor
private func row(_ board: Bench) -> JSObject {
    let row = element("div", "board")
    _ = row.setAttribute!("data-tone", board.tone.rawValue)

    let process = element("a", "process")
    process.id = .string("process-\(board.id)")
    process.href = .string("#board/\(board.id)/\(board.processTarget)")
    let serial = element("span", board.serial == nil ? "serial port" : "serial",
                         board.serial ?? "插座 \(board.portChain)")
    let state = element("span", "state")
    if !board.isFinished { _ = state.append!(element("span", "spinner")) }
    _ = state.append!(element("span", "state-text", board.stateText))
    _ = process.append!(serial, state, element("span", "chip", board.chipTitle))
    _ = row.append!(process)

    if board.isFinished {
        let report = element("a", "report", "查看报告 →")
        report.id = .string("report-\(board.id)")
        report.href = .string("#board/\(board.id)/summary")
        report.title = "打开这块板的验证报告"
        _ = row.append!(report)
    }
    return row
}

@MainActor
private func card(_ batch: Batch) -> JSObject {
    let card = element("section", "batch")
    let header = element("header", "batch-header")
    let finished = batch.benches.filter(\.isFinished).count
    _ = header.append!(
        element("span", "chip model", batch.model),
        element("span", "chip flow", batch.flow),
        element("span", "started", "开始于 \(batch.startedText)"),
        element("span", "completion", "\(finished)/\(batch.benches.count) 完成")
    )
    _ = card.append!(header)
    for board in batch.benches { _ = card.append!(row(board)) }
    return card
}

@MainActor
func render(_ snapshot: Snapshot) {
    let boards = snapshot.batches.flatMap(\.benches)
    let finished = boards.filter(\.isFinished).count
    let withoutResult = boards.filter { $0.tone == .noResult }.count
    document.getElementById!("running").object!.textContent = .string(String(boards.count - finished))
    document.getElementById!("finished").object!.textContent = .string(String(finished))
    document.getElementById!("without-result").object!.textContent = .string(String(withoutResult))

    let content = document.getElementById!("content").object!
    let list = document.getElementById!("batches").object!
    let scroll = content.scrollTop
    let focus = document.activeElement.id.string
    let fragment = document.createDocumentFragment!().object!
    for batch in snapshot.batches { _ = fragment.append!(card(batch)) }
    _ = list.replaceChildren!(fragment)
    list.hidden = .boolean(snapshot.batches.isEmpty)
    document.getElementById!("empty").object!.hidden = .boolean(!snapshot.batches.isEmpty)
    if let focus, !focus.isEmpty, let link = document.getElementById!(focus).object {
        _ = link.focus!()
    }
    content.scrollTop = scroll
}
