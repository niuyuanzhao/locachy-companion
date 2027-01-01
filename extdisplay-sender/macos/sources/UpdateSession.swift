// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

struct UpdateHostState: Decodable, Equatable, Sendable {
    enum Phase: String, Decodable, Sendable {
        case idle, checking, queued, downloading, building, applying, failed
        case trustNeeded = "trust_needed", choicesNeeded = "choices_needed"
        case appliedLive = "applied_live", reconnectToApply = "reconnect_to_apply", restartNeeded = "restart_needed"
    }

    struct TrustKey: Decodable, Equatable, Sendable {
        let package: String
        let fingerprint: String
        let origin: String
        let owner: String
    }

    struct Choice: Decodable, Equatable, Sendable {
        let capability: String
        let spec: String
        let options: [String]
        let command: String
    }

    private let type: String
    let phase: Phase
    let summary: String
    let detail: String
    let locked: Bool
    let pendingCount: Int
    let canReload: Bool
    let canCancel: Bool
    let stalePrograms: String
    let restartWhy: String
    let kernel: String
    let method: String
    let methodReason: String
    let blockers: String
    let trustCommand: String
    let trustKeys: [TrustKey]
    let choices: [Choice]
    private let logCapability: Bool?

    private enum CodingKeys: String, CodingKey {
        case type, phase, summary, detail, locked, pendingCount, canReload, canCancel, stalePrograms
        case restartWhy, kernel, method, methodReason, blockers, trustCommand, trustKeys, choices
        case logCapability = "canLog"
    }

    var canLog: Bool { logCapability == true }

    static func parse(_ payload: Data) throws -> Self {
        let state = try JSONDecoder().decode(Self.self, from: payload)
        guard state.type == "state", state.pendingCount >= 0 else { throw SenderError("Invalid update state") }
        return state
    }

    static func formatBlockers(_ raw: String) -> String {
        raw.split(separator: ",").map { item -> String in
            guard let colon = item.firstIndex(of: ":") else { return String(item) }
            let name = item[item.index(after: colon)...]
            switch item[..<colon] {
            case "job": return name.isEmpty ? "a system job" : "system job \(name)"
            case "handover": return name.isEmpty ? "a screen handover" : "screen handover (\(name))"
            case "lock": return name.isEmpty ? "the lock screen" : "lock screen (\(name))"
            case "program": return name.isEmpty ? "a program" : "program \(name)"
            case "container": return name.isEmpty ? "a container" : "container \(name)"
            case "ssh": return name.isEmpty ? "an SSH session" : "SSH session (\(name))"
            case "compute": return name.isEmpty ? "a compute environment" : "compute environment \(name)"
            default: return String(item)
            }
        }.joined(separator: ", ")
    }

    var formattedBlockers: String { Self.formatBlockers(blockers) }

    var canStartUpdate: Bool {
        switch phase {
        case .idle, .appliedLive, .failed, .restartNeeded: return !canCancel
        default: return false
        }
    }

    var phaseLabel: String {
        switch phase {
        case .idle:
            if pendingCount == 1 { return "1 update" }
            if pendingCount > 1 { return "\(pendingCount) updates" }
            return summary.isEmpty ? "Ready" : summary
        case .checking: return "Checking…"
        case .queued: return "Queued"
        case .downloading: return "Downloading…"
        case .building: return "Building…"
        case .applying: return "Applying…"
        case .trustNeeded: return "Trust needed"
        case .choicesNeeded: return "Choice needed"
        case .appliedLive: return "Applied live"
        case .reconnectToApply: return "Reconnect to apply"
        case .restartNeeded: return "Restart needed"
        case .failed: return "Failed"
        }
    }
}

struct UpdateLogFrame: Decodable, Equatable, Sendable {
    private let type: String
    let job: UInt64
    let start: Bool
    let text: String

    static func parse(_ payload: Data) throws -> Self {
        let frame = try JSONDecoder().decode(Self.self, from: payload)
        guard frame.type == "log" else { throw SenderError("Invalid update log") }
        return frame
    }
}

// Like ViewSession, lifecycle and UI callbacks are confined to the main queue.
final class UpdateSession {
    enum Redial: Equatable, Sendable { case reload }

    var onState: ((UpdateHostState) -> Void)?
    var onLog: ((_ start: Bool, _ text: String) -> Void)?
    var onReloading: (() -> Void)?
    var onEnd: ((_ reason: String, _ authFailed: Bool, _ refusal: UpdateRefusal?, _ redial: Redial?) -> Void)?
    private(set) var state: UpdateHostState?
    private(set) var reloading = false
    private let transport: SecureTransport
    private var accepted = false
    private enum LogFollow { case off, waitingForStart, streaming }
    private var logFollow = LogFollow.off
    private var refusal: UpdateRefusal?
    private var ended = false

    init(endpoint: ReceiverEndpoint, peer: StoredPeer) throws {
        transport = try SecureTransport(endpoint: endpoint, peer: peer, role: .update)
        transport.onUpdate = { [weak self] event, payload in
            // Decode on the connection queue, then deliver only typed values to the main queue.
            let state = event == .state ? try UpdateHostState.parse(payload) : nil
            let log = event == .log ? try UpdateLogFrame.parse(payload) : nil
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                switch event {
                case .accepted:
                    self.accepted = true
                    self.send(.status)
                case .state:
                    guard !self.reloading, let state, state != self.state else { return }
                    self.state = state
                    if !state.canLog { self.logFollow = .off }
                    self.onState?(state)
                case .log:
                    guard self.logFollow != .off, let log, log.start || self.logFollow == .streaming else { return }
                    self.logFollow = .streaming
                    self.onLog?(log.start, log.text)
                case .reloading:
                    guard !self.reloading else { return }
                    self.reloading = true
                    self.onReloading?()
                case .refused(let refusal): self.refusal = refusal
                case .ignore: break
                }
            }
        }
        transport.onEnd = { [weak self] reason, authFailed, _ in
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                self.ended = true
                self.onEnd?(self.reloading ? ReloadRedial.detail : self.refusal?.detail ?? reason,
                            !self.reloading && authFailed, self.refusal, self.reloading ? .reload : nil)
                self.onEnd = nil
            }
        }
    }

    var readyState: UpdateHostState? { accepted && !ended && !reloading ? state : nil }

    func start() { transport.start() }
    func stop(_ reason: String) {
        accepted = false
        transport.stop(reason)
    }

    func check() { if readyState?.canStartUpdate == true { send(.check) } }
    func update() {
        guard let state = readyState,
              state.canStartUpdate || state.phase == .trustNeeded || state.phase == .choicesNeeded else { return }
        send(.update)
    }
    func cancel() { if readyState?.canCancel == true { send(.cancel) } }
    func reload() { if readyState?.canReload == true { send(.reload) } }
    func follow(_ on: Bool) {
        guard readyState?.canLog == true, on != (logFollow != .off) else { return }
        logFollow = on ? .waitingForStart : .off
        transport.sendObject(["type": "log", "follow": on])
    }

    private enum Command: String { case status, check, update, cancel, reload }
    private func send(_ command: Command) {
        guard accepted, !ended, !reloading else { return }
        transport.sendObject(["type": command.rawValue])
    }
}
