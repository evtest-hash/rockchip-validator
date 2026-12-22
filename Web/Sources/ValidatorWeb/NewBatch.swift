import JavaScriptKit
import struct FoundationEssentials.UUID

@MainActor private let wizard = BatchWizard()

@MainActor func showNewBatch() { wizard.open() }

@MainActor func updateNewBatch(_ snapshot: JSValue) {
    guard let id = wizard.submitting,
          let receipt = snapshot.requests.array?.first(where: { $0.requestID.string?.uppercased() == id })
    else { return }
    wizard.receive(receipt)
}

// The server computes item dependencies, eligibility and duration from BatchSelection.
private struct Draft: Decodable, Equatable {
    struct Model: Decodable, Equatable { let code, displayName, chip: String }
    struct Flow: Decodable, Equatable { let id, displayName: String }
    struct Board: Decodable, Equatable { let deviceID, socket: String }
    struct Item: Decodable, Equatable {
        let code, title, method: String
        let impliedBy: String?
        let isOptional, isRecordOnly, locked, selected: Bool
    }
    struct Amount: Decodable, Equatable { let value: Int; let title: String }
    struct Phase: Decodable, Equatable { let id, title, detail: String }
    struct Selection: Decodable, Equatable {
        let model, flow: String
        var picked, burninPhases: Set<String>
        var scale: [String: Int]

        var json: JSValue {
            ["model": model.jsValue, "flow": flow.jsValue, "picked": Array(picked).jsValue,
             "burninPhases": Array(burninPhases).jsValue, "scale": scale.jsValue].jsValue
        }
    }

    var selection: Selection
    var confirmed: Set<String>
    let models: [Model]
    let flows: [Flow]
    let candidates: [Board]
    let items: [Item]
    let phases: [Phase]
    let amounts: [String: [Amount]]
    let claimedNote, estimatedDuration, phaseDuration: String
    let hasLongRun, allSelected, needsImage: Bool
}

@MainActor
private final class BatchWizard {
    private let root = document.getElementById!("new-batch").object!
    private var draft: Draft?
    private var step = 1
    private var error: String?
    private var timer: JSTimer?
    private var revision = 0
    private var loading = false
    private(set) var submitting: String?
    private var progress: JSObject?

    init() {
        listen(document, "keydown") { [weak self] event in
            guard let self, self.root.hidden.boolean == false, event.key.string == "Enter",
                  event.target.tagName.string != "BUTTON", event.target.tagName.string != "SELECT"
            else { return }
            _ = event.preventDefault()
            _ = self.root.querySelector!(".wizard-primary").object?.click!()
        }
    }

    func open() {
        step = submitting == nil ? 1 : 2
        draft?.confirmed = []
        _ = root.replaceChildren!()
        render()
        if submitting == nil { load(refresh: true, selectAll: true) }
        timer = JSTimer(millisecondsDelay: 2000, isRepeating: true) { [weak self] in
            guard let self else { return }
            if self.root.hidden.boolean == true {
                self.timer = nil
            } else if !self.loading && self.submitting == nil {
                self.load(refresh: true)
            }
        }
    }

    private func load(refresh: Bool = false, selectAll: Bool = false) {
        var body: JSValue?
        if let draft {
            // A board click can supersede a picker request before its response arrives.
            let model = document.getElementById!("choose-model").object?.value.string ?? draft.selection.model
            let flow = document.getElementById!("choose-flow").object?.value.string ?? draft.selection.flow
            var input = ["model": model.jsValue, "flow": flow.jsValue,
                         "selection": draft.selection.json, "refresh": refresh.jsValue]
            if !selectAll { input["confirmed"] = Array(draft.confirmed).jsValue }
            body = input.jsValue
        }
        // A changed picker can already display the new value while the server
        // still has to resolve its items. Don't advance using the previous draft.
        let detect = root.querySelector!(".wizard-detect").object
        let idleText = detect?.textContent.string
        if !refresh, let action = root.querySelector!(".wizard-primary").object { action.disabled = .boolean(true) }
        if refresh, draft?.claimedNote.isEmpty == true { detect?.textContent = "正在检测设备" }
        loading = true
        revision += 1
        let current = revision
        api("/api/draft", body: body) { [self] status, data in
            // A scan may return after a click changed the draft or started a batch.
            guard current == revision, submitting == nil else { return }
            loading = false
            guard root.hidden.boolean == false else { return }
            if let idleText { detect?.textContent = .string(idleText) }
            guard status == 200, let next = try? JSValueDecoder().decode(Draft.self, from: data) else {
                if let message = data.object?.error.string {
                    error = message
                    if let banner = root.querySelector!(".wizard-error").object {
                        banner.textContent = .string(message)
                    } else {
                        _ = root.querySelector!(".wizard-header").after(element("div", "wizard-error", message))
                    }
                }
                if !refresh { render() }
                return
            }
            if refresh && next == draft { return }
            // Replacing a native select closes its popup. Scans only affect
            // the board list and footer, even when devices appear or vanish.
            let updateBoards = draft != nil && (refresh || step == 1)
            draft = next
            if updateBoards {
                if step == 1 {
                    _ = root.querySelector!(".wizard-list").replaceWith(boardList(next))
                }
                _ = root.querySelector!(".wizard-footer").replaceWith(footer())
            } else {
                render()
            }
        }
    }

    private func submit() {
        guard let draft, submitting == nil, !draft.confirmed.isEmpty,
              draft.items.contains(where: \.selected) else { return }
        let id = UUID().uuidString
        submitting = id
        error = nil
        progress = nil
        render()
        let body = ["requestID": id.jsValue, "selection": draft.selection.json,
                    "deviceIDs": Array(draft.confirmed).jsValue].jsValue
        api("/api/batches", body: body) { [self] status, data in
            guard submitting == id else { return }
            if status == 202 {
                receive(data)
            } else if status == 0 {
                // The server can have accepted the POST even if its reply was lost.
                api("/api/requests/\(id)") { [self] code, receipt in
                    guard submitting == id else { return }
                    if code == 200 { receive(receipt) }
                    else { failed(receipt.object?.error.string) }
                }
            } else {
                failed(data.object?.error.string)
            }
        }
    }

    func receive(_ receipt: JSValue) {
        switch receipt.status.string {
        case "preparing":
            guard draft?.needsImage == true else { return }
            progress = receipt.object
            render()
        case "running", "finished":
            submitting = nil
            progress = nil
            if root.hidden.boolean == false { navigate("") }
        case "failed", "interrupted":
            failed(receipt.error.string)
        default: break
        }
    }

    private func failed(_ message: String?) {
        submitting = nil
        progress = nil
        error = message
        if root.hidden.boolean == false { render(); load(refresh: true) }
    }

    private func render() {
        let scroll = root.querySelector!(".wizard-page").object?.scrollTop
        let focus = document.activeElement.id.string
        let header = element("header", "wizard-header")
        let subtitle = step == 1 ? "第 1 步 / 共 2 步 · 选型号与待测板" : "第 2 步 / 共 2 步 · 选测试项"
        _ = header.append!(element("strong", "", "新建验证批次"), element("span", "", subtitle))
        _ = root.replaceChildren!(header)
        if let error { _ = root.append!(element("div", "wizard-error", error)) }

        if submitting != nil, draft?.needsImage == true {
            _ = root.append!(fetchingPanel())
        } else {
            let page = element("div", "wizard-page")
            if let draft {
                _ = page.append!(step == 1 ? boards(draft) : checklist(draft))
            } else {
                _ = page.append!(element("div", "wizard-column wizard-detect", "正在检测设备"))
            }
            _ = root.append!(page)
            if let scroll { page.scrollTop = scroll }
        }
        _ = root.append!(footer())
        if let focus, !focus.isEmpty { _ = document.getElementById!(focus).object?.focus!() }
    }

    private func button(_ title: String, _ classes: String, disabled: Bool, action: @escaping () -> Void) -> JSObject {
        let button = element("button", classes, title)
        button.disabled = disabled.jsValue
        listen(button, "click") { _ in action() }
        return button
    }

    private func footer() -> JSObject {
        let footer = element("footer", "wizard-footer")
        let count = draft?.confirmed.count ?? 0
        let busy = submitting != nil
        let previous = button(step == 1 ? "取消" : "上一步", "wizard-back", disabled: busy) { [self] in
            if step == 1 { navigate("") }
            else { step = 1; render() }
        }
        let action: String
        if step == 1 { action = "下一步" }
        else if busy && draft?.needsImage == true { action = "正在准备镜像…" }
        else { action = count > 1 ? "开始验证 \(count) 块" : "开始验证" }
        let disabled = count == 0 || busy || (step == 2 && draft?.items.contains(where: \.selected) != true)
        let next = button(action, step == 1 ? "wizard-primary" : "wizard-primary wizard-submit",
                          disabled: disabled) { [self] in
            if step == 1 { step = 2; render() } else { submit() }
        }
        _ = footer.append!(previous, next)
        return footer
    }

    private func fetchingPanel() -> JSObject {
        let panel = element("div", "wizard-fetch")
        _ = panel.append!(element("strong", "", "正在准备镜像"))
        if let total = progress?.total.number, total > 0 {
            let bar = element("progress", "")
            bar.max = .number(total)
            bar.value = .number(progress?.done.number ?? 0)
            _ = panel.append!(bar)
        } else {
            _ = panel.append!(element("span", "spinner"))
        }
        var text = progress?.doneText.string ?? "正在获取镜像信息…"
        if let total = progress?.totalText.string { text += " / " + total }
        _ = panel.append!(element("span", "", text))
        if let name = progress?.asset.string, !name.isEmpty {
            _ = panel.append!(element("small", "", name))
        }
        _ = panel.append!(element("small", "wizard-note", "镜像就绪后自动开始验证"))
        return panel
    }
}

private extension BatchWizard {
    func groupHeader(_ title: String, all: Bool, action: @escaping () -> Void) -> JSObject {
        let header = element("div", "wizard-group")
        _ = header.append!(element("span", "", title), button("全选", "wizard-all", disabled: all, action: action))
        return header
    }

    func check(_ id: String, title: String, on: Bool, locked: Bool = false, help: String,
               change: @escaping (Bool) -> Void) -> JSObject {
        let label = element("label", "wizard-check")
        let box = element("input", "")
        box.id = .string("choose-\(id)")
        box.type = "checkbox"
        box.checked = on.jsValue
        box.disabled = locked.jsValue
        label.title = .string(help)
        _ = label.append!(box, element("span", "", title))
        if locked { _ = label.append!(element("span", "wizard-lock")) }
        else { listen(box, "change") { change($0.target.checked.boolean == true) } }
        return label
    }

    func picker(_ id: String, value: String, options: [(String, String)],
                change: @escaping (String) -> Void) -> JSObject {
        let wrapper = element("span", "wizard-picker")
        let select = element("select", "")
        select.id = .string("choose-\(id)")
        for (key, title) in options {
            let option = element("option", "", title)
            option.value = .string(key)
            _ = select.append!(option)
        }
        select.value = .string(value)
        listen(select, "change") { event in
            if let key = event.target.value.string { change(key) }
        }
        _ = wrapper.append!(select)
        return wrapper
    }

    func boards(_ data: Draft) -> JSObject {
        let page = element("div", "wizard-column")
        let fields = element("div", "wizard-fields")
        let selection = data.selection
        for (name, id, value, options) in [
            ("型号", "model", selection.model, data.models.map { ($0.code, $0.displayName) }),
            ("流程", "flow", selection.flow, data.flows.map { ($0.id, $0.displayName) }),
        ] {
            let label = element("label", "wizard-field")
            let control = picker(id, value: value, options: options) { [self] _ in load() }
            _ = label.append!(element("span", "", name), control)
            _ = fields.append!(label)
        }
        _ = page.append!(fields, boardList(data))
        return page
    }

    func boardList(_ data: Draft) -> JSObject {
        let selection = data.selection
        let list = element("div", "wizard-list")
        let ids = Set(data.candidates.map(\.deviceID))
        _ = list.append!(groupHeader("待测板", all: data.confirmed == ids) { [self] in
            draft?.confirmed = ids
            load()
        })
        if ids.isEmpty {
            let text = "未检测到可用的 \(selection.model)，请将待测板置于 MASKROM 模式"
            _ = list.append!(element("div", "wizard-detect", text))
        }
        let chip = data.models.first { $0.code == selection.model }?.chip
        for device in data.candidates {
            let id = device.deviceID
            let row = check(id, title: "插座 \(device.socket)", on: data.confirmed.contains(id),
                            help: "确认后本批次固定为已勾选的板，之后插拔不影响") { [self] on in
                if on { draft?.confirmed.insert(id) } else { draft?.confirmed.remove(id) }
                load()
            }
            _ = row.append!(element("span", "wizard-detail", chip))
            _ = list.append!(row)
        }
        if !data.claimedNote.isEmpty { _ = list.append!(element("div", "wizard-claimed", data.claimedNote)) }
        return list
    }

    func checklist(_ data: Draft) -> JSObject {
        let page = element("div", "wizard-column")
        let list = element("div", "wizard-list")
        let rows = data.items.filter { $0.impliedBy == nil }
        let optional = rows.filter(\.isOptional)
        _ = list.append!(groupHeader("测试项", all: data.allSelected) { [self] in
            draft?.selection.picked = Set(optional.map(\.code))
            draft?.selection.burninPhases = Set(data.phases.map(\.id))
            load()
        })
        for item in rows {
            if item.code == optional.first?.code { _ = list.append!(element("hr", "")) }
            _ = list.append!(itemRow(item, data: data))
            if item.code == "T06" && item.selected {
                for phase in data.phases {
                    let id = phase.id
                    let row = check(id, title: phase.title, on: data.selection.burninPhases.contains(id),
                                    help: phase.detail) { [self] on in
                        if on { draft?.selection.burninPhases.insert(id) }
                        else { draft?.selection.burninPhases.remove(id) }
                        load()
                    }
                    _ = row.classList.add("wizard-phase")
                    _ = row.append!(element("span", "wizard-detail", data.phaseDuration))
                    _ = list.append!(row)
                }
            }
            for child in data.items where child.impliedBy == item.code && child.selected {
                let row = element("div", "wizard-implied", "\(child.code) \(child.title)")
                row.title = .string("\(child.title)：\(child.method)")
                _ = row.append!(element("span", "wizard-detail", "随 \(item.code) 自动执行"))
                _ = list.append!(row)
            }
        }
        let cost = element("div", "wizard-cost")
        _ = cost.append!(element("div", "wizard-clock", data.estimatedDuration))
        if data.hasLongRun {
            _ = cost.append!(element("div", "wizard-power", "测试期间请保持电脑开机，不要合上盖子"))
        }
        _ = page.append!(list, cost)
        return page
    }

    func itemRow(_ item: Draft.Item, data: Draft) -> JSObject {
        let row = element("div", "wizard-item")
        let title = "\(item.code) \(item.title)"
        let lock = item.isOptional ? "已选了板载测试项，刷机不可取消：板载测试要跑在刷入的固件上"
                                   : "结论的地基，不可取消：\(item.title)"
        let toggle = check(item.code, title: title, on: item.selected, locked: item.locked,
                           help: item.locked ? lock : "点击选择是否执行本项") { [self] on in
            if on { draft?.selection.picked.insert(item.code) }
            else { draft?.selection.picked.remove(item.code) }
            load()
        }
        let status = item.locked ? "必跑" : (item.selected ? "已选" : "未选")
        _ = toggle.firstChild.setAttribute("aria-label", "\(title)，\(status)")
        _ = row.append!(toggle)
        guard item.selected else { return row }
        let key: String
        switch item.code {
        case "T06": key = "burninSeconds"
        case "T07", "T08": key = "cycles"
        case "E05": key = "emmcTargetN"
        default:
            if item.isRecordOnly { _ = row.append!(element("span", "wizard-detail", "仅记录")) }
            return row
        }
        guard let amount = data.selection.scale[key], let choices = data.amounts[key] else { return row }
        let options = choices.map { (String($0.value), $0.title) }
        let field = picker("amount-\(item.code)", value: String(amount), options: options) { [self] value in
            draft?.selection.scale[key] = Int(value)
            load()
        }
        _ = row.append!(field)
        return row
    }
}
