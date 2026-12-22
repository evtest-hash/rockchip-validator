import JavaScriptKit

@MainActor
func listen(_ node: JSObject, _ event: String, _ handler: @escaping (JSValue) -> Void) {
    let callback = JSClosure { args in
        handler(args[0])
        return .undefined
    }
    _ = node.addEventListener!(event, JSValue.object(callback))
}

@MainActor
func api(_ path: String, body: JSValue? = nil, responseType: String = "json",
         completion: @escaping (Int, JSValue) -> Void) {
    let request = JSObject.global.XMLHttpRequest.function!.new()
    _ = request.open!(body == nil ? "GET" : "POST", path)
    request.responseType = .string(responseType)
    request.onloadend = .object(JSOneshotClosure { events in
        let result: JSValue = events[0].target
        completion(Int(result.status.number ?? 0), result.response)
        return .undefined
    })
    if let body {
        _ = request.setRequestHeader!("Content-Type", "application/json")
        _ = request.send!(JSObject.global.JSON.stringify(body))
    } else {
        _ = request.send!()
    }
}
