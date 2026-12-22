import Foundation

enum DiscordSocketMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

struct DiscordSocketClose: Error, Equatable, Sendable {
    let code: Int
}

protocol DiscordSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> DiscordSocketMessage
    func close(code: Int)
}

protocol DiscordSocketFactory: Sendable {
    func connect(to url: URL) throws -> any DiscordSocket
}

protocol DiscordNetworkWatching: Sendable {
    func start(onAvailable: @escaping @Sendable () -> Void)
    func stop()
}

final class LiveDiscordSocket: DiscordSocket {
    private let socket: LiveSocket

    init(url: URL) {
        socket = LiveSocket(url: url, headers: ["User-Agent": DiscordAPI.userAgent], limit: 8 << 20)
    }

    func send(_ text: String) async throws {
        try await socket.send(.string(text))
    }

    func receive() async throws -> DiscordSocketMessage {
        let task = socket.task
        do {
            switch try await task.receive() {
            case .string(let text):
                return .text(text)
            case .data(let data):
                return .data(data)
            @unknown default:
                throw DiscordSocketClose(code: 1006)
            }
        } catch {
            if task.closeCode != .invalid {
                throw DiscordSocketClose(code: task.closeCode.rawValue)
            }
            if let urlError = error as? URLError, urlError.code == .cancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    func close(code: Int) {
        // A normal close would stop Discord resuming after a drop
        socket.close(gracefully: code == 1000)
    }
}

struct LiveDiscordSocketFactory: DiscordSocketFactory {
    func connect(to url: URL) throws -> any DiscordSocket {
        guard HTTP.isAllowedSocket(url) else { throw YTMError.blocked }
        return LiveDiscordSocket(url: url)
    }
}

final class LiveDiscordNetworkWatcher: DiscordNetworkWatching {
    private let watcher = SocketNetworkWatcher()

    static func shouldNotify(for update: SocketNetworkWatcher.PathUpdate) -> Bool {
        update.recovered || update.interfaceChanged
    }

    func start(onAvailable: @escaping @Sendable () -> Void) {
        watcher.start { update in
            if Self.shouldNotify(for: update) { onAvailable() }
        }
    }

    func stop() {
        watcher.stop()
    }
}
