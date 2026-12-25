// Uses synthetic Tizen responses only. No network, display or HID access.
import Foundation

@main struct InputTests {
    static func main() async throws {
        let hdmi = "s/source.layer.hdmi@HDMI2"
        let dp = "s/source.layer.displayport@DISPLAYPORT"
        func list(_ a: Bool, _ b: Bool) throws -> Sources {
            try Sources([["sourceId":hdmi, "currentSource":a] as JSON,
                         ["sourceId":dp, "currentSource":String(b)] as JSON])
        }
        let mac = try list(true, false)
        let win = try list(false, true)
        let changing = try list(false, false)
        let missing = try Sources([["sourceId":hdmi, "currentSource":"true"]])
        assert((try? list(true, true)) == nil)
        assert((try? Sources([["sourceId":dp],["sourceId":dp]])) == nil)
        assert((try? Sources([])) == nil)
        assert(localIPv4("192.168.1.50") && localIPv4("10.8.0.1") && localIPv4("172.31.254.254"))
        assert(!localIPv4("172.32.0.1") && !localIPv4("127.0.0.1") && !localIPv4("example.com"))
        var calls: [String] = []
        var reads = [mac, changing, win, mac]
        func send(_ id: String) { calls.append(id) }
        func next() -> Sources { reads.removeFirst() }
        try await selectInput(.windows, initial: mac, pause: 0, launch: send, readBack: next)
        try await selectInput(.mac, initial: win, pause: 0, launch: send, readBack: next)
        try await selectInput(.mac, initial: mac, pause: 0, launch: send, readBack: next)
        assert(calls == [dp,hdmi] && reads.isEmpty)
        do {
            try await selectInput(.windows, initial: missing, pause: 0, launch: send, readBack: next)
            fatalError("Missing input must stop before issuing a command")
        } catch is InputError {}
        assert(calls == [dp,hdmi])
        do {
            try await selectInput(.windows, initial: mac, attempts: 2, pause: 0, launch: send, readBack: { mac })
            fatalError("A stale source must never confirm DP")
        } catch is InputError {}
        assert(calls == [dp,hdmi,dp])
        print("PASS: one command per switch, validated readback, missing/ambiguous/stale sources")
    }
}
