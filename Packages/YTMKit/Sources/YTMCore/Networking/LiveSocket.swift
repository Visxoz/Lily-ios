import Foundation
import Network
import Synchronization

struct LiveSocket: Sendable {
    let task: URLSessionWebSocketTask

    init(url: URL, headers: [String: String], limit: Int) {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        task = HTTP.socket.webSocketTask(with: request)
        task.maximumMessageSize = limit
        task.resume()
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        do {
            try await task.send(message)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    func close(gracefully: Bool) {
        if gracefully {
            task.cancel(with: .normalClosure, reason: nil)
        } else {
            task.cancel()
        }
    }
}

final class SocketNetworkWatcher: Sendable {
    struct PathUpdate: Equatable, Sendable {
        let satisfied: Bool
        /// True when moving from unsatisfied back to satisfied
        let recovered: Bool
        /// True when switching between satisfied interface signatures (such as Wi-Fi, cellular, or VPN toggles)
        let interfaceChanged: Bool
    }

    /// Active bearer bitmask plus primary interface name so VPN `.other` (`utun`) toggles over Wi-Fi are detected
    struct InterfaceSignature: Equatable, Sendable {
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

    struct TransitionState: Sendable {
        var wasSatisfied: Bool?
        var lastSignature: InterfaceSignature?

        mutating func advance(satisfied: Bool, signature: InterfaceSignature?) -> PathUpdate? {
            // Ignore path churn (such as DNS or IPv6 refreshes) on the same active interface signature
            if wasSatisfied == satisfied, lastSignature == signature { return nil }
            let recovered = wasSatisfied == false && satisfied
            let interfaceChanged = satisfied && lastSignature != nil && lastSignature != signature
            wasSatisfied = satisfied
            lastSignature = signature
            return PathUpdate(satisfied: satisfied, recovered: recovered, interfaceChanged: interfaceChanged)
        }
    }

    private struct State: Sendable {
        var monitor: NWPathMonitor?
        var tracker = TransitionState()
    }

    private let queue = DispatchQueue(label: "lily.socket.network", qos: .utility)
    private let state = Mutex(State())

    deinit {
        stop()
    }

    func start(onChange: @escaping @Sendable (PathUpdate) -> Void) {
        let created: NWPathMonitor? = state.withLock { state in
            guard state.monitor == nil else { return nil }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                guard let self, let monitor else { return }
                let satisfied = path.status == .satisfied
                let signature = InterfaceSignature.from(path)
                let update = self.state.withLock { state -> PathUpdate? in
                    guard state.monitor === monitor else { return nil }
                    return state.tracker.advance(satisfied: satisfied, signature: signature)
                }
                if let update { onChange(update) }
            }
            state.monitor = monitor
            state.tracker = TransitionState()
            return monitor
        }
        created?.start(queue: queue)
    }

    func stop() {
        let monitor = state.withLock { state -> NWPathMonitor? in
            let current = state.monitor
            state.monitor = nil
            state.tracker = TransitionState()
            return current
        }
        monitor?.cancel()
    }
}
