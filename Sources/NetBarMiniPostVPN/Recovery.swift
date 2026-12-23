import Foundation

/// Only an observed on -> off edge can open a window. No persisted ticket can
/// survive a reboot or be used to enable sharing that was already off at launch.
struct Recovery {
    struct Sample {
        var wall: Date
        var uptime: TimeInterval
        var forwarding: Bool?
        var healthy: Bool
        var confirmedLoss: Bool
        var environment: Set<String>?
    }
    struct Evidence: Equatable {
        let logout: Date
        let detached: String
    }
    enum Outcome: String {
        case observing, waiting, rejected, attempted, failed
    }
    private struct Window {
        let start: Sample
        let evidence: Evidence
        var samples = 1
    }
    private var baseline: Sample?
    private var previous: Sample?
    private var window: Window?

    mutating func sample(
        _ current: Sample,
        confirmExit: () -> Evidence?,
        stillOffline: (Evidence) -> Bool,
        preflight: (Evidence, Set<String>) -> Bool,
        restore: () -> Bool
    ) -> Outcome {
        let prior = previous
        previous = current
        if current.forwarding == true {
            window = nil
            if current.healthy, current.environment != nil { baseline = current }
            else if !current.healthy { baseline = nil }
            return .observing
        }
        func recent(_ earlier: Sample, within limit: Double) -> Bool {
            let gap = current.uptime - earlier.uptime
            return gap >= 0 && gap <= limit && abs(current.wall.timeIntervalSince(earlier.wall) - gap) <= 2
        }
        let armed = baseline
        baseline = nil
        guard current.forwarding == false, current.healthy, let prior, recent(prior, within: 22),
              let network = current.environment else {
            window = nil
            return .rejected
        }
        if prior.forwarding == true {
            guard let armed, recent(armed, within: 3600), armed.environment == network,
                  let evidence = confirmExit(), !network.contains(evidence.detached),
                  evidence.logout > armed.wall,
                  (0...22).contains(current.wall.timeIntervalSince(evidence.logout)) else { return .rejected }
            window = Window(start: current, evidence: evidence)
            return .waiting
        }
        guard var pending = window else { return .observing }
        // Consume before validation or write. Errors never schedule another write.
        window = nil
        guard recent(pending.start, within: 145), network == pending.start.environment,
              stillOffline(pending.evidence) else { return .rejected }
        pending.samples += 1
        guard current.uptime - pending.start.uptime >= 90, pending.samples >= 6, current.confirmedLoss else {
            window = pending
            return .waiting
        }
        guard preflight(pending.evidence, network) else { return .rejected }
        return restore() ? .attempted : .failed
    }
}

/// Consume structured service messages only. The last service/status poll can
/// precede an entire login/logout cycle. It is not sufficient proof of logout.
enum VPNHistory {
    struct Session: Equatable {
        let preparing: Date
        let logout: Date
    }
    static func session(in records: String, through cutoff: Date? = nil) -> Session? {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var available = false
        var preparing: Date?
        var exit: Session?
        var previous = Date.distantPast
        for line in records.split(separator: "\n") {
            guard line.contains("/v1/service/events") || line.contains("/v1/service/status") else { continue }
            // The file interleaves truncated request/response traces and service events.
            // A broken service record invalidates the session, never a positive signal.
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                if let cutoff, let stamp = line.firstMatch(of: #/"time": *"([0-9:. -]+)"/#),
                   let time = clock.date(from: String(stamp.1)), time > cutoff { continue }
                preparing = nil
                available = false
                exit = nil
                continue
            }
            guard let content = entry["content"] as? [String: Any],
                  let path = content["path"] as? String,
                  path == "/v1/service/events" || path == "/v1/service/status" else { continue }
            guard let raw = entry["time"] as? String, let date = clock.date(from: raw),
                  let payload = content["data"] as? [String: Any] else { return nil }
            if let cutoff, date > cutoff { continue }
            guard date >= previous else { return nil }
            previous = date
            let messages: [[String: Any]]
            if path == "/v1/service/status" {
                messages = [["event": "status", "data": payload]]
            } else {
                guard let events = payload["events"] as? [[String: Any]] else { return nil }
                messages = events
            }
            for message in messages {
                let data = message["data"] as? [String: Any]
                guard let event = message["event"] as? String else {
                    if message["code"] as? Int == 0, data?["currentProcessWorkspace"] != nil,
                       data?["resourceReady"] != nil, data?["status"] == nil,
                       data?["tunnelStatus"] == nil { continue }
                    preparing = nil
                    available = false
                    exit = nil
                    continue
                }
                let status = data?["status"] as? String
                let tunnel = (data?["data"] as? [String: Any])?["tunnelStatus"] as? String
                if event == "enterInitial" {
                    guard status == "logout", tunnel == "tunnelUnavailable" else { return nil }
                    exit = available ? preparing.map { Session(preparing: $0, logout: date) } : nil
                    preparing = nil
                    available = false
                } else if status == "online", tunnel == "tunnelPreparing" {
                    preparing = date
                    available = false
                    exit = nil
                } else if status == "online", tunnel == "tunnelAvailable" {
                    available = true
                    exit = nil
                } else if event == "status", status == "logout", tunnel == "tunnelUnavailable" {
                    available = false // a poll may corroborate an exit, never create one
                } else if ["leaveInitial", "login", "enterOnline", "enterOnlineRun", "beginConsult"].contains(event) {
                    if event != "beginConsult" { preparing = nil }
                    available = false
                    exit = nil
                } else if status != nil || tunnel != nil {
                    preparing = nil
                    available = false
                    exit = nil
                } else if exit != nil && !["logout", "uemStatus", "uemStatusV2", "resourceReady", "supportWorkspace"].contains(event) {
                    exit = nil // Unrecognized activity after logout must not unlock a write.
                }
            }
        }
        return exit
    }

    static func device(in log: String, at event: Date, attaching: Bool) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        var devices: [String] = []
        for line in log.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  row["processID"] as? Int == 0, row["processImagePath"] as? String == "/kernel",
                  let time = row["timestamp"] as? String, let stamp = formatter.date(from: time),
                  abs(stamp.timeIntervalSince(event)) <= 2,
                  let text = row["eventMessage"] as? String else { continue }
            if attaching, let match = text.wholeMatch(of: #/(utun[0-9]+): attached(?: \(recycled\))?/#) {
                devices.append(String(match.1))
            } else if !attaching, let match = text.wholeMatch(of: #/(utun[0-9]+) detached/#) {
                devices.append(String(match.1))
            }
        }
        return devices.count == 1 ? devices.first : nil
    }
}
