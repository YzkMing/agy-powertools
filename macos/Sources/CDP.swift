import Foundation

@MainActor final class CDPConnection {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var sequence = 0
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var reader: Task<Void, Never>?
    private(set) var closed = false
    var onEvent: ((Object) async -> Void)?
    var onClose: (() -> Void)?

    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 64 * 1024 * 1024
        socket.resume()
        reader = Task { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    let data: Data
                    switch message {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let value): data = value
                    @unknown default: throw HostError("Unknown CDP message")
                    }
                    let event = try object(data)
                    if let id = event["id"] as? Int, let continuation = pending.removeValue(forKey: id) {
                        deadlines.removeValue(forKey: id)?.cancel()
                        if let error = event["error"] as? Object { continuation.resume(throwing: HostError(text(error["message"]))) }
                        else { continuation.resume(returning: dict(event["result"])) }
                    } else if event["method"] != nil {
                        // Request handlers must not block the reader: they send CDP replies themselves.
                        Task { [weak self] in await self?.onEvent?(event) }
                    }
                }
            } catch { finish(error) }
        }
    }

    func send(_ method: String, _ params: Object = [:], timeout: UInt64 = 15) async throws -> Object {
        guard !closed else { throw HostError("CDP disconnected") }
        sequence += 1
        let id = sequence
        let payload = try json(["id": id, "method": method, "params": params])
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            deadlines[id] = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: timeout * 1_000_000_000) } catch { return }
                guard let self, let waiting = pending.removeValue(forKey: id) else { return }
                deadlines.removeValue(forKey: id)
                waiting.resume(throwing: HostError("CDP \(method) timed out"))
            }
            Task { [weak self] in
                do { try await self?.socket.send(.string(payload)) }
                catch { self?.finish(error) }
            }
        }
    }

    func evaluate(_ expression: String, context: Int? = nil) async throws -> Any {
        var params: Object = ["expression": expression, "awaitPromise": true, "returnByValue": true]
        if let context { params["contextId"] = context }
        let reply = try await send("Runtime.evaluate", params)
        if let exception = reply["exceptionDetails"] as? Object {
            throw HostError(text(dict(exception["exception"])["description"]).isEmpty ? text(exception["text"]) : text(dict(exception["exception"])["description"]))
        }
        return dict(reply["result"])["value"] ?? null
    }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true
        for continuation in pending.values { continuation.resume(throwing: error) }
        pending.removeAll()
        for task in deadlines.values { task.cancel() }
        deadlines.removeAll()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        onClose?()
    }

    func close() {
        reader?.cancel()
        reader = nil
        finish(HostError("CDP connection closed"))
    }
}
