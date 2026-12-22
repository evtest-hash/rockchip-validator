import Foundation
import Hummingbird
import ServiceLifecycle
import ValidationCore
import ValidationSession

@main
struct ValidatorServer {
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let host = env["RKVAL_HOST"] ?? "127.0.0.1"
        let port = env["RKVAL_PORT"].flatMap(Int.init) ?? 8080
        let web = env["RKVAL_WEB_ROOT"] ?? "/usr/share/rockchip-validator/web"
        let archive = Archive(root: ArchiveRoot.default)
        let station = try Station(root: archive.root)

        let router = Router()
        router.add(middleware: FileMiddleware(web, searchForIndexHtml: true))
        router.get("api/state") { _, _ in
            try await json(station.snapshot())
        }
        router.get("api/events") { _, _ in
            Response(status: .ok, headers: [.contentType: "text/event-stream", .cacheControl: "no-cache"],
                     body: .init { writer in
                // Finish the open SSE response when Hummingbird drains active requests.
                for await _ in (await station.events()).cancelOnGracefulShutdown() {
                    let data = try await encode(station.snapshot())
                    try await writer.write(ByteBuffer(string: "data: \(String(decoding: data, as: UTF8.self))\n\n"))
                }
                try await writer.finish(nil)
            })
        }

        router.get("api/devices") { _, _ in
            try await json(station.devices())
        }
        router.get("api/draft") { _, _ in
            try await json(station.draft(DraftInput()))
        }
        router.post("api/draft") { request, context in
            let input = try await request.decode(as: DraftInput.self, context: context)
            do { return try await json(station.draft(input)) }
            catch is BatchSession.Failure { throw HTTPError(.badRequest) }
        }
        router.post("api/batches") { request, context -> Response in
            guard request.headers[.contentType]?.split(separator: ";").first == "application/json"
            else { throw HTTPError(.unsupportedMediaType) }
            let input = try await request.decode(as: StartBatch.self, context: context)
            do {
                return try await json(station.submit(input), status: .accepted)
            } catch let failure as BatchSession.Failure {
                let status: HTTPResponse.Status
                switch failure {
                case .unavailable: status = .conflict
                case .invalidSelection: status = .badRequest
                case .toolsMissing: status = .serviceUnavailable
                }
                return try json(["error": failure.localizedDescription + "。验证未开始。"], status: status)
            }
        }
        router.get("api/requests/:id") { _, context -> Response in
            let id = try context.parameters.require("id", as: UUID.self)
            guard let receipt = try await station.receipt(id) else { throw HTTPError(.notFound) }
            return try json(receipt)
        }
        router.get("api/boards/:id") { _, context -> Response in
            let id = try context.parameters.require("id")
            guard let details = await station.details(id) else { throw HTTPError(.notFound) }
            return try json(details)
        }

        router.get("api/history") { _, _ in try await json(archive.history()) }
        @Sendable func record(_ context: BasicRequestContext) async throws -> Archive.Record {
            let id = try context.parameters.require("id")
            guard let past = await archive.record(id: id)
            else { throw HTTPError(.notFound) }
            return past
        }
        router.get("api/archive") { _, context in
            try await download(archive.export(), context: context)
        }
        router.get("api/runs/:id/archive") { _, context -> Response in
            let past = try await record(context)
            return try await download(archive.export(past), name: past.archiveName, context: context)
        }
        router.get("api/runs/:id") { _, context in
            try await json(record(context).run)
        }
        router.get("api/runs/:id/report") { _, context -> Response in
            let past = try await record(context)
            guard let url = past.report else { throw HTTPError(.notFound) }
            return try await file(url, type: "text/plain; charset=utf-8", context: context)
        }
        router.get("api/runs/:id/logs") { _, context in
            try await json(archive.logs(record(context)))
        }
        router.get("api/runs/:id/logs/:item/:name") { _, context -> Response in
            let past = try await record(context)
            let item = try context.parameters.require("item")
            let name = try context.parameters.require("name")
            guard let url = archive.log(past, item: item, name: name) else { throw HTTPError(.notFound) }
            let type = name.hasSuffix(".gz") ? "application/gzip" : "text/plain; charset=utf-8"
            return try await file(url, type: type, context: context)
        }

        let app = Application(router: router, configuration: .init(address: .hostname(host, port: port)),
                              onServerRunning: { _ in await station.persistRecovery() })
        try await app.runService()
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    private static func json(_ value: some Encodable, status: HTTPResponse.Status = .ok) throws -> Response {
        let data = try encode(value)
        return Response(status: status, headers: [.contentType: "application/json", .cacheControl: "no-store"],
                        body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    private static func download(_ url: URL, name: String = "rockchip-validator.tar.gz",
                                 context: BasicRequestContext) async throws -> Response {
        do {
            let file = try await FileIO().loadFile(path: url.path, context: context)
            return Response(status: .ok, headers: [.contentType: "application/gzip",
                            .contentDisposition: "attachment; filename=\(name)"],
                            body: .init { writer in
                defer { try? FileManager.default.removeItem(at: url) }
                try await file.write(writer)
            })
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func file(_ url: URL, type: String, context: BasicRequestContext) async throws -> Response {
        let body = try await FileIO().loadFile(path: url.path, context: context)
        return Response(status: .ok, headers: [.contentType: type, .cacheControl: "no-store"], body: body)
    }
}
