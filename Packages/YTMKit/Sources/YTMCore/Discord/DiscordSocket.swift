import Foundation
import Network
import Synchronization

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
    private static let maxMessageSize = 8 << 20
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
        task.maximumMessageSize = Self.maxMessageSize
        task.resume()
    }

    func send(_ text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    func receive() async throws -> DiscordSocketMessage {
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
        if code == 1000 {
            task.cancel(with: .normalClosure, reason: nil)
        } else {
            // Avoid sending 1000 or 1001 on reconnect so Discord keeps the session resumable
            task.cancel()
        }
    }
}

struct LiveDiscordSocketFactory: DiscordSocketFactory {
    func connect(to url: URL) throws -> any DiscordSocket {
        guard HTTP.isAllowedSocket(url) else { throw YTMError.blocked }
        var request = URLRequest(url: url)
        request.setValue(DiscordAPI.userAgent, forHTTPHeaderField: "User-Agent")
        return LiveDiscordSocket(task: HTTP.socket.webSocketTask(with: request))
    }
}

/// Watches network recovery only while the gateway is active, firing on offline to online transitions and interface switches
final class LiveDiscordNetworkWatcher: DiscordNetworkWatching {
    /// Active bearer bitmask plus primary interface name so VPN `.other` (`utun`) toggles over Wi-Fi are detected
    private struct InterfaceSignature: Equatable, Sendable {
        static let wifi: UInt8 = 1 << 0
        static let wiredEthernet: UInt8 = 1 << 1
        static let cellular: UInt8 = 1 << 2
        static let other: UInt8 = 1 << 3

        let mask: UInt8
        let primary: String?

        static func from(_ path: NWPath) -> InterfaceSignature? {
            guard path.status == .satisfied else { return nil }
            var mask: UInt8 = 0
            if path.usesInterfaceType(.wifi) { mask |= wifi }
            if path.usesInterfaceType(.wiredEthernet) { mask |= wiredEthernet }
            if path.usesInterfaceType(.cellular) { mask |= cellular }
            if path.usesInterfaceType(.other) { mask |= other }
            return InterfaceSignature(mask: mask, primary: path.availableInterfaces.first?.name)
        }
    }

    private struct State: Sendable {
        var monitor: NWPathMonitor?
        var wasSatisfied: Bool?
        var lastSignature: InterfaceSignature?
    }

    private let queue = DispatchQueue(label: "lily.discord.network", qos: .utility)
    private let state = Mutex(State())

    deinit {
        stop()
    }

    func start(onAvailable: @escaping @Sendable () -> Void) {
        let created: NWPathMonitor? = state.withLock { state in
            guard state.monitor == nil else { return nil }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                guard let self, let monitor else { return }
                let satisfied = path.status == .satisfied
                let signature = InterfaceSignature.from(path)
                let notify = self.state.withLock { state -> Bool in
                    guard state.monitor === monitor else { return false }
                    // Ignore path churn (such as DNS or IPv6 refreshes) on the same active interface signature
                    if state.wasSatisfied == satisfied, state.lastSignature == signature { return false }
                    let recovered = state.wasSatisfied == false && satisfied
                    let interfaceChanged = satisfied && state.lastSignature != nil && state.lastSignature != signature
                    state.wasSatisfied = satisfied
                    state.lastSignature = signature
                    return recovered || interfaceChanged
                }
                if notify { onAvailable() }
            }
            state.monitor = monitor
            state.wasSatisfied = nil
            state.lastSignature = nil
            return monitor
        }
        created?.start(queue: queue)
    }

    func stop() {
        let monitor = state.withLock { state -> NWPathMonitor? in
            let current = state.monitor
            state.monitor = nil
            state.wasSatisfied = nil
            state.lastSignature = nil
            return current
        }
        monitor?.cancel()
    }
}
