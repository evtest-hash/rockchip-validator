import JavaScriptKit

@MainActor
func appendReportActions(to bar: JSObject, id: String, reportName: String?, canArchive: Bool) {
    let base = "/api/runs/\(id)"
    func action(_ title: String, _ style: String, enabled: Bool) -> JSObject {
        let link = element(enabled ? "a" : "button", style, title)
        if !enabled { link.disabled = .boolean(true) }
        _ = bar.append!(link)
        return link
    }

    let open = action("打开报告", "report-open", enabled: reportName != nil)
    let download = action("下载报告", "report-download", enabled: reportName != nil)
    let archive = action("下载归档", "archive-download", enabled: canArchive)
    if let reportName {
        open.href = .string("#report/\(id)")
        open.target = "_blank"
        open.rel = "noopener"
        download.href = .string(base + "/report")
        download.download = .string(reportName)
    }
    if canArchive {
        archive.href = .string(base + "/archive")
        archive.download = ""
    }
}

@MainActor
func showReport(_ id: String) {
    let page = document.getElementById!("report").object!
    let article = element("div", "report-sheet")
    _ = page.replaceChildren!(article)
    api("/api/runs/\(id)/report", responseType: "text") { status, data in
        guard article.isConnected.boolean == true, route == "report" else { return }
        guard status == 200, let markdown = data.string else {
            article.textContent = "无法打开报告"
            return
        }
        renderReport(markdown, in: article)
    }
}

// Render the Markdown emitted by ReportRenderer. Device output is always text,
// including anything that looks like an HTML tag inside a log.
@MainActor
private func renderReport(_ markdown: String, in article: JSObject) {
    var lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
    var section = article
    let start = "<details><summary>"
    let end = "</summary>"
    while let line = lines.popFirst() {
        if line.isEmpty { continue }
        if line.hasPrefix("# ") {
            let title = String(line.dropFirst(2))
            document.title = .string(title)
            _ = section.append!(element("h1", "", title))
        } else if line.hasPrefix("## ") {
            _ = section.append!(element("h2", "", String(line.dropFirst(3))))
        } else if line.hasPrefix(start), line.hasSuffix(end) {
            let title = line.dropFirst(start.count).dropLast(end.count)
            section = element("details", "")
            _ = section.append!(element("summary", "", String(title)))
            _ = article.append!(section)
        } else if line == "</details>" {
            section = article
        } else if line.hasPrefix("```") {
            let log = lines.prefix { $0 != "```" }
            lines = lines.dropFirst(log.count + 1)
            _ = section.append!(element("pre", "", log.joined(separator: "\n")))
        } else if line.hasPrefix("|"), let separator = lines.first,
                  separator.contains("-"), separator.allSatisfy({ "|-: ".contains($0) }) {
            lines.removeFirst()
            let table = element("table", "")
            _ = table.append!(reportRow(line, cell: "th"))
            while let row = lines.first, row.hasPrefix("|") {
                _ = table.append!(reportRow(row, cell: "td"))
                lines.removeFirst()
            }
            let wrapper = element("div", "report-table")
            _ = wrapper.append!(table)
            _ = section.append!(wrapper)
        } else {
            let quote = line.hasPrefix("> ")
            let paragraph = element(quote ? "blockquote" : "p", "")
            inlineText(quote ? line.dropFirst(2) : line, in: paragraph)
            _ = section.append!(paragraph)
        }
    }
}

@MainActor
private func reportRow(_ line: Substring, cell: String) -> JSObject {
    let row = element("tr", "")
    var value = ""
    for char in line.dropFirst() {
        if char == "|", value.last == "\\" {
            value.removeLast()
            value.append(char)
        } else if char == "|" {
            let column = element(cell, "")
            inlineText(value[...], in: column)
            _ = row.append!(column)
            value = ""
        } else {
            value.append(char)
        }
    }
    return row
}

@MainActor
private func inlineText(_ text: Substring, in parent: JSObject) {
    var rest = text
    while let i = rest.firstIndex(where: { $0 == "`" || $0 == "*" }) {
        let code = rest[i] == "`"
        let delimiter = code ? "`" : "**"
        let after = rest[i...].dropFirst(delimiter.count)
        guard rest[i...].hasPrefix(delimiter), let close = after.firstRange(of: delimiter) else { break }
        _ = parent.append!(String(rest[..<i]), element(code ? "code" : "strong", "", String(after[..<close.lowerBound])))
        rest = after[close.upperBound...]
    }
    _ = parent.append!(String(rest))
}
