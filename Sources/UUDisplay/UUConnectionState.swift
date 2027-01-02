import Foundation

/// 合并覆盖窗口与 UU 被控设备表格，保留切屏期间的断开防抖（显式状态机，杜绝 disconnected 残留控制端名或 lastSeen）。
struct UUConnectionState {
    enum Event: Equatable { case connected, controllerChanged, disconnected }

    enum PhaseKind: Equatable {
        case disconnected
        case connected
        case debouncing
    }

    enum Phase: Equatable {
        case disconnected
        case connected(controller: String?, lastSeen: Date)
        case debouncing(controller: String?, lastSeen: Date)

        var kind: PhaseKind {
            switch self {
            case .disconnected: return .disconnected
            case .connected: return .connected
            case .debouncing: return .debouncing
            }
        }
    }

    private(set) var phase: Phase = .disconnected
    private let debounce: TimeInterval

    var connected: Bool { phase != .disconnected }

    var controller: String? {
        switch phase {
        case .disconnected: return nil
        case .connected(let name, _), .debouncing(let name, _): return name
        }
    }

    init(debounce: TimeInterval = 1.5) {
        self.debounce = max(0, debounce)
    }

    static func canTransition(from: PhaseKind, to: PhaseKind) -> Bool {
        switch (from, to) {
        case (.disconnected, .disconnected),
             (.disconnected, .connected),
             (.connected, .connected),
             (.connected, .debouncing),
             (.connected, .disconnected),
             (.debouncing, .connected),
             (.debouncing, .debouncing),
             (.debouncing, .disconnected):
            return true
        default:
            return false
        }
    }

    private mutating func transition(to next: Phase) {
        precondition(
            Self.canTransition(from: phase.kind, to: next.kind),
            "Invalid UUConnectionState transition: \(phase.kind) -> \(next.kind)"
        )
        phase = next
    }

    mutating func update(overlay: Bool, controllers: [String]?, now: Date) -> Event? {
        let name = controllers?.first
        if overlay || name != nil {
            switch phase {
            case .disconnected:
                transition(to: .connected(controller: name, lastSeen: now))
                return .connected
            case .connected(let existing, _), .debouncing(let existing, _):
                if let name, name != existing {
                    transition(to: .connected(controller: name, lastSeen: now))
                    return .controllerChanged
                }
                transition(to: .connected(controller: existing, lastSeen: now))
                return nil
            }
        }
        switch phase {
        case .disconnected:
            return nil
        case .connected(let existing, let lastSeen), .debouncing(let existing, let lastSeen):
            if now.timeIntervalSince(lastSeen) > debounce {
                transition(to: .disconnected)
                return .disconnected
            }
            transition(to: .debouncing(controller: existing, lastSeen: lastSeen))
            return nil
        }
    }
}
