import Foundation
import HTTPTypes
import MCP
import Vapor

// Only publish connection metadata. Never include radio identifiers, tokens or raw error text.
struct LinkSample: Encodable, Sendable {
    let time = Date()
    let state: String
    let bluetooth: String
    let desired: String
    let live: Bool
    let lastErrorCategory: String?
    let lastRSSI: Int?

    init(_ radio: RadioResponse) {
        state = radio.connection.state
        bluetooth = radio.connection.bluetoothAvailability
        desired = radio.connection.desiredState
        live = radio.stateIsLive
        lastErrorCategory = radio.lastError.map { $0.contains("D-Bus") ? "dbus" : "radio" }
        lastRSSI = radio.connectedRadio?.rssi.flatMap { $0 < 0 ? $0 : nil }
    }
}

struct LinkHistory {
    private(set) var changes: [LinkSample] = []

    mutating func record(_ radio: RadioResponse) {
        let next = LinkSample(radio)
        if let last = changes.last, last.state == next.state, last.bluetooth == next.bluetooth,
           last.desired == next.desired, last.live == next.live,
           last.lastErrorCategory == next.lastErrorCategory { return }
        if changes.count == 64 { changes.removeFirst() }
        changes.append(next)
    }
}

private struct DiagnosticsLifecycle: LifecycleHandler {
    let server: MCP.Server
    let transport: StatelessHTTPServerTransport

    func didBoot(_ application: Application) async throws {
        try await server.start(transport: transport)
    }

    func shutdown(_ application: Application) async {
        await server.stop()
    }
}

private func diagnosticJSON(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

func registerDiagnostics(_ app: Application, service: any RadioServing, port: Int) async {
    let server = MCP.Server(name: "dewalt-sound", version: "1.0.0")
    let host = ProcessInfo.processInfo.hostName.components(separatedBy: ".")[0]
    let allowed = ["localhost", "127.0.0.1", "[::1]", host, host + ".local"]
    let transport = StatelessHTTPServerTransport(validators: [
        OriginValidator(allowedHosts: allowed.map { "\($0):\(port)" }, allowedOrigins: []),
        AcceptHeaderValidator(mode: .requiresJSON), ContentTypeValidator(), ProtocolVersionValidator()
    ])
    let schema: MCP.Value = ["type": "object", "properties": [:], "additionalProperties": false]
    await server.addTool(Tool(name: "radio_status", description: "Current Bluetooth, desired and actual radio state. Last error and RSSI may be historical.",
                              inputSchema: schema, annotations: .init(readOnlyHint: true))) { args, _ in
        guard args.isEmpty else { throw MCPError.invalidParams("No arguments expected") }
        return .text(try diagnosticJSON(LinkSample(await service.snapshot())))
    }
    await server.addTool(Tool(name: "connection_history", description: "Last 64 radio link changes in UTC since this server started. Recorded even while the client is offline.",
                              inputSchema: schema, annotations: .init(readOnlyHint: true))) { args, _ in
        guard args.isEmpty else { throw MCPError.invalidParams("No arguments expected") }
        let changes = await (service as? RadioService)?.history.changes ?? []
        return .text(try diagnosticJSON(changes))
    }
    await server.addTool(Tool(name: "wifi_status", description: "Pi wlan0 driver statistics and signal when available. Counters are cumulative.",
                              inputSchema: schema, annotations: .init(readOnlyHint: true))) { args, _ in
        guard args.isEmpty else { throw MCPError.invalidParams("No arguments expected") }
        return .text(try diagnosticJSON(WiFiStatus.current()))
    }
    app.addLifecycleHandler(DiagnosticsLifecycle(server: server, transport: transport))
    app.get("mcp") { _ -> Vapor.Response in Vapor.Response(status: .methodNotAllowed, headers: [.allow: "POST"]) }
    app.post("mcp") { request -> Vapor.Response in
        let fields = request.headers.map { (name: $0.name.rawName, value: $0.value) }
        let input = MCP.HTTPRequest(method: "POST", headerFields: fields,
                                    body: try await request.body.collect(), path: "/mcp")
        let output = await transport.handleRequest(input)
        var headers = HTTPFields()
        for (name, value) in output.headers {
            if let key = HTTPField.Name(name) { headers[key] = value }
        }
        let body: Vapor.Response.Body
        switch output.body {
        case .empty: body = .empty
        case .data(let data): body = .init(data: data)
        case .stream(let chunks):
            body = .init(stream: { writer in
                for try await chunk in chunks { try await writer.write(chunk) }
            })
        }
        return Vapor.Response(status: .init(code: output.statusCode), headers: headers, body: body)
    }
}

struct WiFiStatus: Encodable {
    let time = Date()
    var signalDBm: Int?
    var rxErrors: UInt64?
    var rxDropped: UInt64?
    var txErrors: UInt64?
    var txDropped: UInt64?

    static func current() -> Self {
        func read(_ path: String) -> String {
            (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        }
        return parse(wireless: read("/proc/net/wireless"), devices: read("/proc/net/dev"))
    }

    static func parse(wireless: String, devices: String) -> Self {
        func fields(_ text: String) -> [Substring] {
            for line in text.split(whereSeparator: \.isNewline) {
                let values = line.split(whereSeparator: \.isWhitespace)
                if values.first == "wlan0:" { return values }
            }
            return []
        }
        var result = Self()
        let signal = fields(wireless)
        if signal.count > 3, let value = Double(signal[3]), (-150..<0).contains(value) {
            result.signalDBm = Int(value)
        }
        let counters = fields(devices)
        if counters.count >= 13 {
            result.rxErrors = UInt64(counters[3])
            result.rxDropped = UInt64(counters[4])
            result.txErrors = UInt64(counters[11])
            result.txDropped = UInt64(counters[12])
        }
        return result
    }
}
