// G80SD local Tizen input control. Only use the identifiers the monitor reports.
// Protocol reference: TheFab21/ha-samsungtv-smart, api/mobilebff.py.
import Foundation
import CryptoKit
import Security

typealias JSON = [String: Any]

struct InputError: Error {
    let reason: String
    init(_ message: String) { reason = message }
}

enum Input: String {
    case mac = "s/source.layer.hdmi@HDMI2"
    case windows = "s/source.layer.displayport@DISPLAYPORT"

    var label: String { self == .mac ? "HDMI 2" : "DisplayPort" }
}

struct Sources {
    let active: String?
    let ids: Set<String>

    init(_ value: Any?) throws {
        guard let list = value as? [JSON], !list.isEmpty else { throw InputError("No source list") }
        let names = list.compactMap { $0["sourceId"] as? String }
        let current = list.filter {
            ($0["currentSource"] as? String)?.lowercased() == "true" || ($0["currentSource"] as? Bool) == true
        }
        guard names.count == list.count, Set(names).count == names.count, current.count <= 1 else {
            throw InputError("Ambiguous source list")
        }
        ids = Set(names)
        active = current.first?["sourceId"] as? String
    }

    var label: String { active.flatMap(Input.init)?.label ?? "other/unknown" }
}

// A positive launch acknowledgement alone does not mean the input changed.
// Read back, never repeat the launch command or navigate a relative menu.
func selectInput(_ target: Input, initial: Sources, attempts: Int = 16,
                 pause: UInt64 = 350_000_000, launch: (String) async throws -> Void,
                 readBack: () async throws -> Sources) async throws {
    guard initial.active != target.rawValue else { return }
    guard initial.ids.contains(target.rawValue) else { throw InputError("Target not listed") }
    try await launch(target.rawValue)
    for _ in 0..<attempts {
        try await Task.sleep(nanoseconds: pause)
        if try await readBack().active == target.rawValue { return }
    }
    throw InputError("Monitor did not confirm requested input")
}

private let event = "/sec/tv/appdata/mobilebff"
private let home = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/win-mac-desk-switcher/Samsung")

func localIPv4(_ address: String) -> Bool {
    var ip = in_addr()
    guard inet_pton(AF_INET, address, &ip) == 1 else { return false }
    let v = UInt32(bigEndian: ip.s_addr)
    return v >> 24 == 10 || v >> 20 == 0xac1 || v >> 16 == 0xc0a8
}

private func read(_ file: URL) -> String? {
    try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
}

// Use the existing device certificate pin. Install a new one only during
// explicit setup for a user-specified local address, never after a mismatch.
final class MonitorTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private(set) var fingerprint: String?
    init(pin: String?) { fingerprint = pin }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let trust = challenge.protectionSpace.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let leaf = chain.first {
            let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                .map { String(format: "%02x", $0) }.joined()
            if fingerprint == nil || fingerprint == hash {
                fingerprint = hash
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class Monitor {
    let host: String
    let trust: MonitorTrust
    let session: URLSession
    var socket: URLSessionWebSocketTask?
    private var sequence = 0

    init(host: String, pin: String?) throws {
        guard localIPv4(host) else { throw InputError("Expected a private IPv4 address") }
        self.host = host
        trust = MonitorTrust(pin: pin)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 20
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
    }

    func close() {
        socket?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    func identify() async throws -> String {
        let (data, response) = try await session.data(from: URL(string: "https://\(host):8002/api/v2/")!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, trust.fingerprint != nil,
              let info = try JSONSerialization.jsonObject(with: data) as? JSON,
              let id = info["id"] as? String, id.hasPrefix("uuid:"),
              let uuid = UUID(uuidString: String(id.dropFirst(5))),
              let device = info["device"] as? JSON,
              let model = device["modelName"] as? String, model.hasPrefix("LS32DG80"),
              device["PowerState"] as? String == "on" else { throw InputError("Expected an awake G80SD") }
        return uuid.uuidString.lowercased()
    }

    private func receive(until deadline: Date) async throws -> JSON {
        guard let socket, deadline.timeIntervalSinceNow > 0 else { throw InputError("Response timeout") }
        let timer = DispatchWorkItem { socket.cancel(with: .goingAway, reason: nil) }
        DispatchQueue.global().asyncAfter(deadline: .now() + deadline.timeIntervalSinceNow, execute: timer)
        defer { timer.cancel() }
        let data: Data
        switch try await socket.receive() {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: throw InputError("Bad WebSocket message")
        }
        return try JSONSerialization.jsonObject(with: data) as? JSON ?? [:]
    }

    func open() async throws {
        let name = Data("Mac Desk Switcher".utf8).base64EncodedString()
        let url = URL(string: "wss://\(host):8002/api/v2/channels/com.samsung.tv.mobilebff?name=\(name)")!
        let ws = session.webSocketTask(with: url)
        socket = ws
        ws.resume()
        let deadline = Date().addingTimeInterval(4)
        while true {
            let message = try await receive(until: deadline)
            switch message["event"] as? String {
            case "ms.channel.ready": return
            case "ms.channel.unauthorized", "ms.error", "ms.channel.timeOut":
                throw InputError("Local source control unavailable")
            default: continue
            }
        }
    }

    func request(_ method: String, params: JSON = [:]) async throws -> Any? {
        guard let socket else { throw InputError("No connection") }
        sequence += 1
        let seq = String(sequence)
        let body: JSON = ["version":"0.2", "id":method, "seqId":seq, "params":params]
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let frame: JSON = ["method":"ms.channel.emit","params":["event":event,"to":"host","data":encoded]]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        try await socket.send(.string(text))
        let deadline = Date().addingTimeInterval(3)
        while true {
            let message = try await receive(until: deadline)
            guard message["event"] as? String == event else { continue }
            var content = message["data"]
            if let raw = content as? String { content = try JSONSerialization.jsonObject(with: Data(raw.utf8)) }
            guard let reply = content as? JSON, reply["seqId"] as? String == seq,
                  reply["id"] as? String == method else { continue }
            return reply["response"]
        }
    }

    func sources() async throws -> Sources { try await Sources(request("get.extsources")) }
}

// Look up the paired UUID, not the first Samsung on the network.
@MainActor
private func discover(_ id: String) -> String? {
    let service = NetService(domain: "local.", type: "_samsungmsf._tcp.", name: "uuid:" + id)
    service.resolve(withTimeout: 2)
    defer { service.stop() }
    let deadline = Date().addingTimeInterval(2)
    repeat {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        for data in service.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            let address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard address.sin_family == AF_INET else { continue }
            let host = String(cString: inet_ntoa(address.sin_addr))
            if localIPv4(host) { return host }
        }
    } while Date() < deadline
    return nil
}

private func connect(_ setupHost: String?) async throws -> (Monitor, Sources) {
    var id: String?
    var pin: String?
    var host = setupHost
    if setupHost == nil {
        let files = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        let pins = files.filter { $0.pathExtension == "sha256" }
        guard pins.count == 1, let file = pins.first,
              let uuid = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
              let saved = read(file), saved.count == 64 else { throw InputError("Missing unique Samsung pairing") }
        pin = saved
        id = uuid.uuidString.lowercased()
        host = read(file.deletingPathExtension().appendingPathExtension("host"))
    }
    for attempt in 0...1 {
        if attempt == 1, let id { host = await discover(id) }
        guard let host, localIPv4(host) else { continue }
        let monitor = try Monitor(host: host, pin: pin)
        do {
            let actual = try await monitor.identify()
            guard id == nil || id == actual else { throw InputError("Monitor identity mismatch") }
            try await monitor.open()
            let state = try await monitor.sources()
            guard let fingerprint = monitor.trust.fingerprint else { throw InputError("Missing fingerprint") }
            if setupHost != nil {
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let file = home.appendingPathComponent(actual + ".sha256")
                let existing = try FileManager.default.contentsOfDirectory(atPath: home.path)
                if existing.contains(where: { $0.hasSuffix(".sha256") && $0 != file.lastPathComponent }) {
                    throw InputError("Another monitor is already configured")
                }
                if let known = read(file), known != fingerprint { throw InputError("Certificate changed") }
                try fingerprint.write(to: file, atomically: true, encoding: .utf8)
            }
            if setupHost != nil || attempt == 1 {
                try host.write(to: home.appendingPathComponent(actual + ".host"), atomically: true, encoding: .utf8)
            }
            return (monitor, state)
        } catch {
            monitor.close()
            if attempt == 1 || setupHost != nil { throw error }
            // Allow time for the first macOS local network consent prompt.
            if (error as? URLError)?.code == .notConnectedToInternet {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }
    throw InputError("Paired Samsung unavailable on local network")
}

#if !TESTING
@main struct SamsungInput {
    static func main() async {
        umask(0o077)
        let args = Array(CommandLine.arguments.dropFirst())
        guard let action = args.first,
              (args.count == 1 && ["--check","--dp","--mac"].contains(action)) ||
              (args.count == 2 && action == "--setup") else { exit(2) }
        var sent = false
        do {
            let (monitor, state) = try await connect(action == "--setup" ? args[1] : nil)
            defer { monitor.close() }
            print("Samsung G80SD local control: current=\(state.label), DP listed=\(state.ids.contains(Input.windows.rawValue))")
            guard action == "--dp" || action == "--mac" else { return }
            let target: Input = action == "--dp" ? .windows : .mac
            try await selectInput(target, initial: state, launch: { id in
                sent = true
                let reply = try await monitor.request("launch.extsource", params: ["requestId":id])
                let ok = (reply as? JSON)?["status"] as? String == "ok"
                print("Requested \(target.label), acknowledged=\(ok)")
            }, readBack: monitor.sources)
            print("Verified \(target.label)")
        } catch {
            print((error as? InputError)?.reason ?? "Samsung network error \((error as NSError).code)")
            exit(sent ? 21 : 20)
        }
    }
}
#endif
