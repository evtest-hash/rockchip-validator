import JavaScriptKit

private struct PastBatch: Decodable {
    let startedText, model, flow, tally: String
    let runs: [Run]

    struct Run: Decodable {
        let id, board, outcome: String
        let reportName: String?
    }
}

@MainActor
func showHistory() {
    let page = document.getElementById!("history").object!
    let bar = element("header", "history-bar")
    let back = element("button", "history-back", "返回")
    listen(back, "click") { _ in navigate("") }
    let progress = element("span", "spinner")
    _ = bar.append!(back, element("span", "history-heading", "以往批次"), progress)
    let list = element("div", "history-list")
    _ = page.replaceChildren!(bar, list)

    api("/api/history") { _, json in
        guard list.isConnected.boolean == true else { return }
        _ = progress.remove!()
        let batches = (try? JSValueDecoder().decode([PastBatch].self, from: json)) ?? []
        if batches.isEmpty {
            _ = list.append!(element("div", "history-empty", "还没有已完成的批次"))
        } else {
            for batch in batches { _ = list.append!(historyRow(batch)) }
        }
    }
}

@MainActor
private func historyRow(_ batch: PastBatch) -> JSObject {
    let section = element("details", "history-batch")
    let header = element("summary", "history-batch-header")
    _ = header.append!(element("span", "history-time", batch.startedText),
                       element("span", "chip model", batch.model),
                       element("span", "chip", batch.flow),
                       element("span", "history-count", "\(batch.runs.count) 块板"),
                       element("span", "history-tally", batch.tally))
    _ = section.append!(header)
    for run in batch.runs {
        let line = element("div", "history-board")
        _ = line.append!(element("span", "history-serial", run.board),
                         element("span", "history-outcome", run.outcome))
        appendReportActions(to: line, id: run.id, reportName: run.reportName, canArchive: true)
        _ = section.append!(line)
    }
    return section
}
