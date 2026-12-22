import Foundation

protocol JamTransport: Sendable {
    func send(_ bytes: Data) async throws
    func receive() async throws -> Data
    func ping(_ reply: @escaping @Sendable (Bool) -> Void)
    func close()
}

struct JamSocket: JamTransport {
    private let socket: LiveSocket

    init(room: Data) throws {
        guard JamConfiguration.enabled, room.count == 16,
              let url = URL(string: "wss://\(JamConfiguration.relayHost)/v1/room/\(room.hex)"), HTTP.isJamRelay(url)
        else { throw YTMError.blocked }
        // iOS would name the app's version and the phone's language and system
        let headers = ["Sec-WebSocket-Protocol": "lily-jam.1", "User-Agent": "Lily", "Accept-Language": "*"]
        socket = LiveSocket(url: url, headers: headers, limit: JamFrame.limit)
    }

    func send(_ bytes: Data) async throws {
        guard bytes.count <= JamFrame.limit else { throw YTMError.unreadable }
        try await socket.send(.data(bytes))
    }

    func receive() async throws -> Data {
        guard case .data(let bytes) = try await socket.task.receive() else { throw YTMError.unreadable }
        return bytes
    }

    func ping(_ reply: @escaping @Sendable (Bool) -> Void) {
        socket.task.sendPing { reply($0 == nil) }
    }

    func close() {
        socket.close(gracefully: true)
    }
}
