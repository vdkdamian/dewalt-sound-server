import Foundation
import MCP

/// Tools that change the radio. Only registered on the endpoint that requires the API token.
func addRadioTools(to server: MCP.Server, service: any RadioServing) async {
    @Sendable func schema(_ properties: MCP.Value = [:], required: [MCP.Value] = []) -> MCP.Value {
        ["type": "object", "properties": properties, "required": .array(required), "additionalProperties": false]
    }
    @Sendable func integer(_ range: ClosedRange<Int>, _ description: String) -> MCP.Value {
        ["type": "integer", "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound),
         "description": .string(description)]
    }
    // The radio confirms changes over Bluetooth afterwards, so a snapshot here could still show old values.
    let sent = CallTool.Result.text("Accepted. Read radio_state for the state confirmed by the radio.")

    await server.addTool(Tool(name: "radio_state", description: "Full radio state: volume, source, equalizer, battery, current station, presets and DAB stations.",
                              inputSchema: schema(), annotations: .init(readOnlyHint: true))) { _, _ in
        .text(try diagnosticJSON(await service.snapshot()))
    }
    await server.addTool(Tool(name: "list_radios", description: "Radios found by discovery and the selected radio, with the IDs needed by connect_radio.",
                              inputSchema: schema(), annotations: .init(readOnlyHint: true))) { _, _ in
        .text(try diagnosticJSON(await service.radios()))
    }

    let simple: [(name: String, description: String, run: @Sendable () async throws -> Void)] = [
        ("start_discovery", "Scan for nearby radios. Read list_radios for results.", { try await service.startDiscovery() }),
        ("stop_discovery", "Stop scanning for radios.", { await service.stopDiscovery() }),
        ("disconnect_radio", "Disconnect the radio and stay disconnected until reconnect_radio.", { await service.disconnect() }),
        ("reconnect_radio", "Reconnect to the selected radio.", { try await service.reconnect() }),
        ("refresh_state", "Ask the radio to report its current state.", { try await service.requestCurrentState() }),
        ("scan_dab", "Start a DAB station scan on the radio. Interrupts DAB playback.", { try await service.scanDAB() }),
        ("refresh_dab_stations", "Ask the radio for its DAB station list.", { try await service.requestDABStationList() }),
    ]
    for tool in simple {
        await server.addTool(Tool(name: tool.name, description: tool.description, inputSchema: schema(),
                                  annotations: .init(readOnlyHint: false))) { _, _ in
            try await tool.run()
            return sent
        }
    }

    await server.addTool(Tool(name: "connect_radio", description: "Connect to a radio found by start_discovery.",
                              inputSchema: schema(["radioID": ["type": "string", "format": "uuid"]], required: ["radioID"]),
                              annotations: .init(readOnlyHint: false)), arguments: ConnectRequest.self) { input, _ in
        try await service.connect(to: input.radioID)
        return sent
    }
    await server.addTool(Tool(name: "release_radio", description: "Free the Bluetooth link so another device can connect, then reconnect after the given time or the server default.",
                              inputSchema: schema(["durationSeconds": integer(1...86_400, "Seconds before reconnecting.")]),
                              annotations: .init(readOnlyHint: false)), arguments: ReleaseRequest.self) { input, _ in
        try await service.release(durationSeconds: input.durationSeconds)
        return sent
    }
    await server.addTool(Tool(name: "submit_pairing_code", description: "Submit the four-digit code shown on the radio display.",
                              inputSchema: schema(["code": ["type": "string", "pattern": "^[0-9]{4}$"]], required: ["code"]),
                              annotations: .init(readOnlyHint: false)), arguments: AuthorizationRequest.self) { input, _ in
        try await service.submitAuthorizationCode(input.code)
        return sent
    }
    await server.addTool(Tool(name: "set_volume", description: "Set the radio volume.",
                              inputSchema: schema(["volume": integer(0...31, "0 is silent, 31 is loudest.")], required: ["volume"]),
                              annotations: .init(readOnlyHint: false)), arguments: VolumeRequest.self) { input, _ in
        guard (0...31).contains(input.volume) else { throw RadioToolError.volume }
        try await service.setVolume(input.volume)
        return sent
    }
    await server.addTool(Tool(name: "set_power", description: "Turn the radio on or off.",
                              inputSchema: schema(["isOn": ["type": "boolean"]], required: ["isOn"]),
                              annotations: .init(readOnlyHint: false)), arguments: PowerRequest.self) { input, _ in
        try await service.setPower(input.isOn)
        return sent
    }
    await server.addTool(Tool(name: "set_source", description: "Select the audio source.",
                              inputSchema: schema(["source": ["type": "string", "enum": ["fm", "dab", "am", "auxiliary", "bluetooth", "off"]]],
                                                  required: ["source"]),
                              annotations: .init(readOnlyHint: false)), arguments: SourceRequest.self) { input, _ in
        try await service.setSource(input.source)
        return sent
    }
    await server.addTool(Tool(name: "set_equalizer", description: "Set all three equalizer bands.",
                              inputSchema: schema(["bass": integer(0...8, "Bass level."), "middle": integer(0...8, "Middle level."),
                                                   "treble": integer(0...8, "Treble level.")], required: ["bass", "middle", "treble"]),
                              annotations: .init(readOnlyHint: false)), arguments: EqualizerRequest.self) { input, _ in
        try await service.setEqualizer(bass: input.bass, middle: input.middle, treble: input.treble)
        return sent
    }
    await server.addTool(Tool(name: "tune_fm", description: "Tune to an FM frequency in hundredths of a MHz, for example 10060 for 100.60 MHz.",
                              inputSchema: schema(["frequencyHundredthsMHz": ["type": "integer"]], required: ["frequencyHundredthsMHz"]),
                              annotations: .init(readOnlyHint: false)), arguments: FMTuneRequest.self) { input, _ in
        try await service.tuneFM(to: input.frequencyHundredthsMHz)
        return sent
    }
    await server.addTool(Tool(name: "scan_fm", description: "Seek the next FM station up or down.",
                              inputSchema: schema(["upward": ["type": "boolean"]], required: ["upward"]),
                              annotations: .init(readOnlyHint: false)), arguments: FMScanRequest.self) { input, _ in
        try await service.scanFM(upward: input.upward)
        return sent
    }
    await server.addTool(Tool(name: "select_dab_station", description: "Play a DAB station by its stationIndex from radio_state.",
                              inputSchema: schema(["index": integer(0...255, "The stationIndex value.")], required: ["index"]),
                              annotations: .init(readOnlyHint: false)), arguments: DABStationRequest.self) { input, _ in
        try await service.selectDABStation(index: input.index)
        return sent
    }
    await server.addTool(Tool(name: "radio_action", description: """
        Run one action. pair: show a new pairing code on the radio. retry: retry a failed authorization. \
        indoor, outdoor: equalizer presets. saveFM: store the current FM station as a favorite. \
        toggleDAB: add or remove the current DAB station as a favorite. \
        selectFM, selectDAB, removeDAB: play or remove the favorite in the given preset.
        """, inputSchema: schema([
            "operation": ["type": "string", "enum": ["pair", "retry", "indoor", "outdoor", "saveFM", "toggleDAB", "removeDAB", "selectFM", "selectDAB"]],
            "preset": integer(1...255, "Preset number from radio_state. Required by selectFM, selectDAB and removeDAB."),
        ], required: ["operation"]), annotations: .init(readOnlyHint: false, destructiveHint: true)), arguments: RadioAction.self) { input, _ in
        try await service.control(input)
        return sent
    }
}

private enum RadioToolError: Error, LocalizedError {
    case volume
    var errorDescription: String? { "Volume must be between 0 and 31." }
}
