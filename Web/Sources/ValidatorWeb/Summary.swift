import JavaScriptKit

@MainActor
func renderSummary(_ container: JSObject, _ details: JSValue) {
    guard let id = details.board.id.string, let items = details.items.array,
          let states = details.states.object, let results = details.results.object else { return }

    let page = element("section", "board-summary")
    let header = element("header", "summary-head")
    _ = header.append!(element("span", "summary-title", details.endingTitle.string),
                       element("span", "summary-subtitle", details.subtitle.string))

    let overview = element("section", "summary-overview")
    let list = element("div", "summary-list")
    _ = overview.append!(element("span", "summary-caption", "全部项"), list)
    var recorded: [String] = []
    var passed = 0
    var done = 0
    var current = ""
    for item in items {
        guard let code = item.code.string, let state = states[code].object else { continue }
        let kind = state.kind.string ?? "pending"
        let title = "\(code) \(item.title.string ?? "")"
        if results[code].object != nil { done += 1 }
        if kind == "passed" { passed += 1 }
        if kind == "recordOnly" { recorded.append(code) }
        if code == details.board.runningCode.string { current = "当前 \(title) · " }

        let row = element("a", "summary-row")
        row.href = .string("#board/\(id)/\(code)")
        var key = ""
        if let measurements = results[code].object?.measurements.array, let values = state.values.array {
            key = zip(measurements, values).prefix(2).map { measurement, value in
                "\(measurement.name.string ?? "") \(value.string ?? "")"
            }.joined(separator: " · ")
        }
        _ = row.append!(boardStatus(kind),
                        element("span", kind == "notRun" ? "summary-muted" : "", title),
                        element("span", "summary-muted", state.label.string),
                        element("span", "summary-values", key))
        _ = list.append!(row)
    }

    let verdict = element("div", "summary-verdict")
    let icon: JSObject
    let label, explanation: String
    switch details.ending.string {
    case "running":
        icon = element("span", "summary-running")
        label = "验证进行中"
        explanation = "\(current)已完成 \(done)/\(items.count) 项"
    case "failed", "noResult":
        let reason = details.stoppedReason.string ?? ""
        let failed = details.ending.string == "failed"
        icon = failed ? element("span", "summary-failed") : boardStatus("noResult")
        label = failed ? "已在 \(reason) 终止" : "已在 \(reason) 中止：未得结果"
        let detail = states[reason].object?.detail.string ?? "见该项页面"
        explanation = failed ? detail : detail + "（非物料判定）"
    default:
        icon = boardStatus("passed")
        label = "执行结果"
        explanation = recorded.isEmpty ? "\(passed) 项全部通过" : "\(passed) 项通过，另有 \(recorded.count) 项仅记录"
    }
    _ = verdict.append!(icon, element("span", "summary-muted", label), element("span", "", explanation))
    _ = page.append!(header, verdict, overview)
    if !recorded.isEmpty {
        let notice = element("div", "summary-notice")
        let text = recorded.joined(separator: " / ") + " 无自动判据，报告如实列出实测值，由判定方依物料规格书判读。"
        _ = notice.append!(boardStatus("recordOnly"), element("span", "", text))
        _ = page.append!(notice)
    }
    renderReportActions(page, details)
    _ = container.append!(page)
}

@MainActor
func renderReportActions(_ page: JSObject, _ details: JSValue) {
    guard let id = details.board.id.string else { return }
    let buttons = element("div", "summary-buttons")
    appendReportActions(to: buttons, id: id, reportName: details.reportName.string,
                        canArchive: details.hasFolder.boolean == true && details.board.isFinished.boolean == true)
    _ = page.append!(buttons)
    if let error = details.reportError.string {
        let message = element("div", "summary-report-error")
        _ = message.append!(boardStatus("noResult"), element("span", "", "报告生成失败：\(error)"))
        _ = page.append!(message)
    }
}
