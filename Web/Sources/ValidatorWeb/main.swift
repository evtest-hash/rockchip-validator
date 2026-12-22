import JavaScriptKit

// The service sends complete snapshots, including on reconnect. Only changes to
// fields the console displays should invalidate its board rows.
struct Snapshot: Decodable, Equatable {
    let batches: [Batch]
    let tabStatus: String?

    var title: String {
        tabStatus.map { "\($0) · \(appName)" } ?? appName
    }
}

struct Batch: Decodable, Equatable {
    let id, model, flow, startedText: String
    let benches: [Bench]
}

struct Bench: Decodable, Equatable {
    enum Tone: String, Decodable { case normal, stalled, finished, noResult }

    let id: String
    let serial: String?
    let portChain, stateText, chipTitle, processTarget: String
    let isFinished: Bool
    let tone: Tone
}

private let appName = "Rockchip 物料验证台"
let document = JSObject.global.document.object!
var latest: JSValue?
var stream: JSObject?
var previous: Snapshot?

@MainActor
func connect() {
    guard stream == nil else { return }
    let events = JSObject.global.EventSource.function!.new("/api/events")
    stream = events
    events.onmessage = .object(JSClosure { args in
        do {
            let json = try JSObject.global.JSON.parse.function!.throws(args[0].data)
            latest = json
            if route == "new-batch" { updateNewBatch(json) }
            if route == "board" { updateBoard(json) }
            let state = try JSValueDecoder().decode(Snapshot.self, from: json)
            if state != previous {
                if route != "report" { document.title = .string(state.title) }
                if state.batches != previous?.batches { render(state) }
                previous = state
            }
        } catch {
            _ = JSObject.global.console.error(String(describing: error))
        }
        return .undefined
    })
}

let shortcut = JSClosure { args in
    let key = args[0]
    if route == "console", key.key.string == "n", key.metaKey.boolean == true || key.ctrlKey.boolean == true,
       key.altKey.boolean == false, key.shiftKey.boolean == false {
        _ = key.preventDefault()
        _ = document.getElementById!("start").click()
    }
    return .undefined
}
_ = document.addEventListener!("keydown", JSValue.object(shortcut))

var route = "console"

@MainActor
func navigate(_ hash: String) {
    let location: JSValue = JSObject.global.location
    location.object!["hash"] = hash.jsValue
}

@MainActor
func showRoute() {
    let hash = JSObject.global["location"].object?["hash"].string ?? ""
    let path = hash.dropFirst().split(separator: "/").map(String.init)
    let next = path.first ?? "console"
    let known = next == "new-batch" || next == "history" || (next == "board" && path.count == 3)
        || (next == "report" && path.count == 2)
    route = known ? next : "console"
    for id in ["console", "new-batch", "history", "board", "report"] {
        document.getElementById!(id).object!.hidden = .boolean(id != route)
    }
    if route == "report" {
        showReport(path[1])
        return
    }
    document.title = .string(previous?.title ?? appName)
    connect()
    switch route {
    case "new-batch":
        showNewBatch()
        if let latest { updateNewBatch(latest) }
    case "history": showHistory()
    case "board": showBoard(path[1], target: path[2])
    default: break
    }
}

listen(JSObject.global, "hashchange") { _ in showRoute() }
showRoute()
