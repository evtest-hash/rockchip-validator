import JavaScriptKit

@MainActor private var boardPage: BoardPage?

@MainActor
func showBoard(_ id: String, target: String) {
    if boardPage?.id != id { boardPage = BoardPage(id) }
    boardPage?.select(target)
}

@MainActor
func updateBoard(_ snapshot: JSValue) {
    guard let page = boardPage else { return }
    for batch in entries(snapshot.batches) {
        if let row = entries(batch.benches).first(where: { $0.id.string == page.id }) {
            page.update(row)
            return
        }
    }
    // A restarted service has no live page for a run from the prior session.
    boardPage = nil
    navigate("")
}

private func entries(_ list: JSValue) -> [JSValue] {
    list.array.map { Array($0) } ?? []
}

@MainActor
private func glyph(_ name: String) -> JSObject {
    let ns = "http://www.w3.org/2000/svg"
    let svg = document.createElementNS!(ns, "svg").object!
    let use = document.createElementNS!(ns, "use").object!
    _ = svg.setAttribute!("class", "board-glyph")
    _ = svg.setAttribute!("aria-hidden", "true")
    _ = use.setAttribute!("href", "./board-icons.svg#\(name)")
    _ = svg.append!(use)
    return svg
}

@MainActor
func boardStatus(_ kind: String) -> JSObject {
    let mark = element("span", "board-status \(kind)")
    _ = mark.append!(kind == "running" ? element("span", "spinner") : glyph(kind))
    return mark
}

@MainActor
private final class BoardPage {
    let id: String
    private let title = element("span", "board-title")
    private let sidebar = element("nav", "board-sidebar")
    private let detail = element("main", "board-detail")
    private var target = ""
    private var details: JSValue?
    private var row: JSValue?
    private var request = 0
    private var live: JSObject?

    init(_ id: String) {
        self.id = id
        let top = element("header", "board-top")
        let back = element("a", "board-back")
        back.href = "#"
        _ = back.append!(glyph("back"), "返回控制台")
        _ = top.append!(back, title)
        let body = element("div", "board-body")
        let split = element("div", "board-split")
        _ = body.append!(sidebar, split, detail)
        _ = document.getElementById!("board").replaceChildren(top, body)

        listen(split, "pointerdown") { event in
            _ = event.currentTarget.setPointerCapture(event.pointerId)
        }
        listen(split, "pointermove") { [weak self] event in
            guard let self, event.currentTarget.hasPointerCapture(event.pointerId).boolean == true,
                  let x = event.clientX.number else { return }
            let left = self.sidebar.getBoundingClientRect!().left.number ?? 0
            self.sidebar.style.object!.width = .string("\(x - left)px")
        }
        listen(sidebar, "keydown") { event in
            guard let key = event.key.string, key == "ArrowUp" || key == "ArrowDown" else { return }
            _ = event.preventDefault()
            let target: JSValue = event.target
            let next: JSValue = key == "ArrowUp" ? target.previousElementSibling : target.nextElementSibling
            if let link = next.object { _ = link.focus!(); _ = link.click!() }
        }
    }

    func select(_ code: String) {
        target = code
        if let details { render(details, selectedNewItem: true) }
        load()
    }

    private func load() {
        request += 1
        let ticket = request
        api("/api/boards/\(id)") { [weak self] status, data in
            guard let self, self.request == ticket, route == "board" else { return }
            if status == 404 {
                boardPage = nil
                navigate("")
                return
            }
            guard status == 200, data.object != nil else { self.row = nil; return }
            self.row = data.board
            self.render(data, selectedNewItem: false)
            self.details = data
        }
    }

    // SSE carries the live readings. Fetch measurements and evidence only on transitions.
    func update(_ next: JSValue) {
        defer { row = next }
        guard let row, row.runningCode == next.runningCode, row.serial == next.serial,
              row.isFinished == next.isFinished, row.resultCount == next.resultCount else {
            load()
            return
        }
        if let live, next.runningCode.string == target { updateProgress(live, next) }
    }

    private func render(_ data: JSValue, selectedNewItem: Bool) {
        title.textContent = data.title
        let items = entries(data.items)
        let links = document.createDocumentFragment!().object!
        func add(_ code: String, _ text: String, _ icon: JSObject, _ status: String? = nil) {
            let link = element("a", "board-link")
            link.href = .string("#board/\(id)/\(code)")
            if code == target { _ = link.setAttribute!("aria-current", "page") }
            if let status { _ = link.setAttribute!("aria-label", "\(text)，\(status)") }
            _ = link.append!(icon, element("span", "board-label", text))
            _ = links.append!(link)
        }
        for item in items {
            guard let code = item.code.string, let state = data.states.object?[code],
                  let kind = state.kind.string else { continue }
            add(code, "\(code) \(item.title.string ?? "")", boardStatus(kind), state.label.string)
        }
        add("summary", data.endingTitle.string ?? "", glyph("end-" + (data.ending.string ?? "running")))
        let focused = sidebar.contains!(document.activeElement).boolean == true
        _ = sidebar.replaceChildren!(links)
        if focused { _ = sidebar.querySelector!("[aria-current]").object?.focus!() }

        // A later item's update must not reset a completed item's disclosures or log scroll.
        let previous = details?.states.object?[target]
        if !selectedNewItem, target != "summary", let previous, previous.object != nil,
           previous.kind.string == data.states.object?[target].object?.kind.string,
           previous.kind.string != "notPassed" || data.board.isFinished == details?.board.isFinished {
            if let live { updateProgress(live, data.board) }
            return
        }
        live = nil
        let scroll = selectedNewItem ? JSValue.number(0) : detail.scrollTop
        _ = detail.replaceChildren!()
        if target == "summary" {
            renderSummary(detail, data)
        } else if let index = items.firstIndex(where: { $0.code.string == target }),
                  let state = data.states.object?[target] {
            live = renderItem(detail, data, items[index], state, index + 1, items.count)
        } else {
            _ = detail.append!(element("div", "board-missing", "未找到 \(target)"))
        }
        detail.scrollTop = scroll
    }
}

@MainActor
private func renderItem(_ container: JSObject, _ data: JSValue, _ item: JSValue,
                        _ state: JSValue, _ position: Int, _ count: Int) -> JSObject? {
    let code = item.code.string ?? ""
    let kind = state.kind.string ?? "pending"
    let page = element("article", "board-item")
    let header = element("header", "board-item-header")
    let heading = element("div", "board-heading")
    _ = heading.append!(element("span", "", "\(code) \(item.title.string ?? "")"))
    _ = header.append!(heading, element("span", "board-caption", item.method.string))
    _ = page.append!(header)
    _ = container.append!(page)

    switch kind {
    case "pending", "notRun":
        let pending = kind == "pending"
        let note = element("div", "board-placeholder")
        _ = note.append!(glyph(pending ? "clock" : "notRun"), pending ? "等待前序项完成" : "验证已终止，本项未执行")
        _ = page.append!(note)
    case "running":
        let pane = element("section", "board-progress")
        _ = page.append!(pane)
        if item.isLongRunning.boolean == true {
            _ = pane.append!(busy("正在启动"))
        } else {
            let short = element("div", "board-short")
            _ = short.append!(busy("正在执行…"), element("span", "", "本板第 \(position) 项 / 共 \(count) 项"))
            _ = pane.append!(short)
        }
        updateProgress(pane, data.board)
        return pane
    default:
        let banner = element("span", "board-outcome \(kind)")
        _ = banner.append!(boardStatus(kind), state.label)
        _ = heading.append!(banner)
        if let text = state.detail.string {
            let reason = element("div", "board-reason")
            _ = reason.append!(element("span", "", text))
            _ = page.append!(reason)
            if kind == "notPassed" {
                _ = reason.append!(element("span", "board-caption", "验证已终止，后续项未执行。报告已生成。"))
                renderReportActions(page, data)
            }
        }
        if kind == "recordOnly" {
            let note = element("div", "board-record")
            _ = note.append!(boardStatus(kind), "本项无自动判据，只记录实测值。报告会如实列出下列读数，由判定方依规格书判读。")
            _ = page.append!(note)
        }
        if let result = data.results.object?[code], result.object != nil {
            renderEvidence(page, result, state)
        }
    }
    return nil
}

@MainActor
private func busy(_ message: String) -> JSObject {
    let line = element("div", "board-busy")
    _ = line.append!(element("span", "spinner"), message)
    return line
}

@MainActor
private func updateProgress(_ pane: JSObject, _ row: JSValue) {
    if let test = row.longTest.object {
        let log: JSObject
        if let existing = pane.querySelector!(".board-log pre").object {
            log = existing
        } else {
            let info = element("div", "board-meter-info")
            _ = info.append!(element("span", "board-reading"), element("span", "board-percent"))
            let meter = element("div", "board-meter")
            _ = meter.append!(element("progress", ""), info)
            let output = logPane("运行日志", "")
            _ = pane.replaceChildren!(element("div", "board-phase"), meter, output)
            log = output.querySelector!("pre").object!
        }
        pane.querySelector!(".board-phase").object!.textContent = test.phase
        pane.querySelector!(".board-reading").object!.textContent = row.longProgressText
        pane.querySelector!("progress").object!.value = row.longFraction
        pane.querySelector!(".board-percent").object!.textContent =
            .string("\(Int((row.longFraction.number ?? 0) * 100))%")
        let text = test.logTail.string ?? ""
        let display = text.isEmpty ? "（暂无输出）" : text
        if log.textContent.string != display {
            log.textContent = .string(display)
            log.className = .string(text.isEmpty ? "board-quiet" : "")
            log.scrollTop = log.scrollHeight
        }
    } else if let step = row.step.object {
        let panel = element("div", "board-step")
        let info = element("div", "board-meter-info")
        _ = info.append!(element("span", "", step.label.string), element("span", "", step.valueText.string))
        let meter = element("progress", "")
        _ = panel.append!(info, meter)
        if let fraction = step.fraction.number {
            meter.value = .number(fraction)
            if step.seconds.boolean != true {
                _ = panel.append!(element("span", "board-percent", "\(Int(fraction * 100))%"))
            }
        }
        _ = pane.replaceChildren!(panel)
    }
}

@MainActor
private func renderEvidence(_ page: JSObject, _ result: JSValue, _ state: JSValue) {
    let measurements = entries(result.measurements)
    if !measurements.isEmpty {
        let section = element("section", "board-readings")
        _ = section.append!(element("span", "board-caption", "实测值"))
        for (measurement, value) in zip(measurements, entries(state.values)) {
            let line = element("div", "board-reading-row")
            _ = line.append!(element("span", "", measurement.name.string), element("span", "", value.string))
            _ = section.append!(line)
        }
        _ = page.append!(section)
    }
    for criteria in [true, false] {
        let checks = entries(criteria ? result.criteria : result.validity)
        if !checks.isEmpty { _ = page.append!(checkGroup(checks, criteria: criteria)) }
    }
    for entry in entries(result.evidence) {
        _ = page.append!(logPane(entry.title.string ?? "", entry.body.string ?? ""))
    }
}

@MainActor
private func logPane(_ title: String, _ text: String) -> JSObject {
    let group = element("section", "board-log")
    let log = element("pre", text.isEmpty ? "board-quiet" : "", text.isEmpty ? "（暂无输出）" : text)
    _ = group.append!(element("span", "board-caption", title), log)
    return group
}

@MainActor
private func checkGroup(_ checks: [JSValue], criteria: Bool) -> JSObject {
    let failed = checks.filter { $0.passed.boolean == false }.count
    let group = element("details", "board-checks")
    group.open = .boolean(criteria || failed > 0)
    let summary = element("summary", "")
    let count = failed > 0 ? "\(failed) / \(checks.count) 不通过" : "\(checks.count) / \(checks.count) 满足"
    _ = summary.append!(
        element("span", "", criteria ? "判据" : "前提"),
        element("span", failed > 0 ? "board-check-fail" : "board-check-pass", count),
        element("span", "", criteria ? "不通过 → 不合格，终止后续" : "不满足 → 未得结果")
    )
    let table = element("table", "")
    let head = element("tr", "")
    for title in ["检查项", "实测", criteria ? "限值" : "期望", ""] {
        _ = head.append!(element("th", "", title))
    }
    _ = table.append!(head)
    for check in checks {
        let passed = check.passed.boolean == true
        let line = element("tr", passed ? "" : "board-failed")
        let mark = element("td", "")
        _ = mark.append!(glyph(passed ? "check" : "cross"))
        _ = line.append!(element("td", "", check.name.string), element("td", "", check.actual.string),
                         element("td", "", check.expected.string), mark)
        _ = table.append!(line)
    }
    _ = group.append!(summary, table)
    return group
}
