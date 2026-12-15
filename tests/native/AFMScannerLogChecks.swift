import Foundation

@main
struct AFMScannerLogChecks {
    static func main() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("afm-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        func load(_ content: String) throws -> TripData {
            try content.write(to: file, atomically: true, encoding: .utf8)
            return try TripData.load(file)
        }
        let relative = try load("""
        elapsed_s,Cylinder Mode,Engine RPM,Vehicle Speed (km/h),Engine Fuel Rate (L/h)
        0.000,V8,1450,64,7.2
        0.250, V4 ,1430,65,4.2
        0.500,,1420,65,4.3
        0.750,Transitioning from V4 to V8,1410,65,6
        1.000,On,0,0,
        1.250,Off,0,0,
        1.500,50%,0,0,
        1.750,Inactive,0,0,
        """)
        precondition(relative.afm?.events.map(\.mode) == [.v8, .v4, .unknown, .unknown, .unknown, .unknown, .unknown, .unknown])
        precondition(relative.externalAFM && !relative.afmSimulated && relative.afmChannelName == "Cylinder Mode")
        precondition(relative.duration == 1.75 && relative.rowCount == 8)
        precondition(relative.afm?.events.allSatisfy { $0.utc.isEmpty && $0.source == .ecu } == true)
        precondition(relative.dashboard.packet(at: 0.5)?.utcMicroseconds == nil)
        precondition(relative.dashboard.lastSample(.rpm, at: 1.7)?.value == 0)
        precondition(relative.dashboard.lastSample(.fuelRate, at: 0.25)?.value == 4.2)
        precondition(relative.dashboard.lastSample(.speed, at: 0.25)?.value == 65)

        let absolute = try load("""
        timestamp_utc,Cylinder Deactivation System Command
        2025-03-01T04:04:59.999999+01:00,All Cylinder
        2025-03-01T03:05:00.010000Z,Cylinder Deactivation
        2025-03-01T03:05:01.100000Z,8 Cylinder Active
        2025-03-01T03:05:12.000000Z,4 Cylinder Active
        """)
        precondition(absolute.afm?.events.map(\.mode) == [.v8, .v4, .v8, .v4])
        precondition(abs(absolute.duration - 12.000001) < 1e-9)
        precondition(absolute.afm?.events[1].utc == "2025-03-01T03:05:00.010000Z")
        precondition(absolute.dashboard.packet(at: 0.1)?.fractionalDigits == 6)

        let hp = try load("""
        HP Tuners CSV Log File
        Version: 1.0

        [Log Information]
        Creation Time: 3/1/2025 4:00:00 AM

        [Channel Information]
        0,500,700,501,502
        Offset,Engine RPM (SAE),Cylinder Mode,Vehicle Speed (SAE),Ambient Air Temperature
        s,rpm,,mph,°F

        [Channel Data]
        0.125,850,V8,10,87.0
        1.125,,V4,11,87.0
        5.125,,N/A,12,87.0
        """)
        precondition(hp.afm?.events.map(\.mode) == [.v8, .v4, .unknown])
        precondition(hp.duration == 5.125 && hp.afm?.last(at: 0) == nil)
        precondition(abs((hp.dashboard.lastSample(.speed, at: 1.125)?.value ?? 0) - 17.702784) < 1e-9)
        precondition(hp.dashboard.lastSample(.rpm, at: 1.125)?.value == nil)
        precondition(hp.dashboard.packet(at: 1.125)?.utcMicroseconds == nil)

        let simulated = try load("Time (s),Cylinder Mode,source\n0,V8,simulation\n1,V4,simulation")
        precondition(simulated.afmSimulated && simulated.afm?.events.last?.source == .simulation)
        let reduced = try load("elapsed_s,timestamp_utc,Cylinder Mode\n0,,V8\n1,,")
        precondition(reduced.afm?.events.map(\.mode) == [.v8, .unknown])
        let unknownContext = try load("elapsed_s,Cylinder Mode,Vehicle Speed,Engine Fuel Rate\n0,V8,10,12")
        precondition(unknownContext.dashboard.channels.isEmpty)
        let ambiguousContext = try load("elapsed_s,Cylinder Mode,Engine RPM,Engine RPM\n0,V8,1000,2000")
        precondition(ambiguousContext.dashboard.channels.isEmpty)
        precondition(AFMScannerLog.recognizes(["HP Tuners CSV Log File"]))
        precondition(AFMScannerLog.recognizes(["[Channel Information]"]))
        precondition(AFMScannerLog.recognizes(["elapsed_s", " Cylinder Mode "]))
        precondition(!AFMScannerLog.recognizes(["elapsed_s", "AFM Inhibit"]))
        let switches = try load("elapsed_s,Cylinder Deactivation System Command\n0,Active\n1,Inactive\n2,On\n3,Malfunction")
        precondition(switches.afm?.events.allSatisfy { $0.mode == .unknown } == true)
        let growing = "elapsed_s,Cylinder Mode\n0,V8\n1,V4"
        try growing.write(to: file, atomically: true, encoding: .utf8)
        let first = try AFMScannerLog.load(file, completedRowsOnly: true)
        precondition(first.afm?.events.map(\.mode) == [.v8] && first.duration == 0)
        try (growing + "\n").write(to: file, atomically: true, encoding: .utf8)
        let next = try AFMScannerLog.load(file, completedRowsOnly: true)
        precondition(next.afm?.events.map(\.mode) == [.v8, .v4] && next.duration == 1)
        let invalid = [
            "elapsed_s,Cylinder Mode,timestamp_utc\n0,V8,today",
            "elapsed_s,Cylinder Mode\n0,V4,extra",
            "elapsed_s,Cylinder Mode,Engine RPM\n0,V4",
            "elapsed_s,Cylinder Mode\n9e18,V4",
            "elapsed_s,Cylinder Mode\n0,V4\n-1,V8",
            "elapsed_s,Cylinder Mode\n0,V4\nnan,V8",
            "elapsed_s,Cylinder Mode\n0,V4\ninf,V8",
            "elapsed_s,Cylinder Mode\n3,V4\n2,V8",
            "elapsed_s,Cylinder Mode,Cylinder Deactivation System Command\n0,V4,Inactive",
            "elapsed_s,Engine Load (%)\n1,4",
            "elapsed_s,AFM Inhibit\n1,Off",
            "elapsed_s,Cylinder Mode,source\n1,V4,ecu\n2,V8,simulation",
            "elapsed_s,Cylinder Mode,source\n1,V4,manual",
            "Time,Cylinder Mode\n4,V4",
            "[Channel Information]\n0,1\nOffset,Cylinder Mode\nms,\n[Channel Data]\n100,V4",
            "elapsed_s,Cylinder Mode\n",
        ]
        for content in invalid {
            do {
                _ = try load(content)
                preconditionFailure("Accepted invalid AFM log: \(content)")
            } catch {}
        }
        print("AFM scanner CSV: timestamps, source, transitions, HP Tuners, units and invalid rows verified")
    }
}
