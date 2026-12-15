import CoreBluetooth
import Foundation

@main @MainActor
private enum ScannerChecks {
    static func main() async throws {
        try discovery()
        try routes()
        try await preferences()
        try await compatibility()
        print("Scanner selection, GATT profiles, ELM identity checks, simulator isolation and metadata passed.")
    }

    private static func discovery() throws {
        let first = UUID(), second = UUID(), third = UUID()
        var scan = BLEDiscovery()
        scan.record(id: first, localName: "ELM327", cachedName: "BROM S10", rssi: -38, services: ["FFF0"])
        scan.record(id: first, cachedName: "BROM S10", connected: true)
        precondition(scan.devices.count == 1 && (try? scan.resolve(nil)) == nil)
        let found = try scan.resolve(first)
        precondition(found.name == "ELM327" && found.connected && found.rssi == -38 && found.services == ["FFF0"])
        scan.record(id: second, cachedName: "brom s10", rssi: -74)
        precondition((try? scan.resolve(nil))?.id == second && (try? scan.resolve(third)) == nil)
        scan.record(id: third, cachedName: "BROM S10", rssi: -12)
        precondition((try? scan.resolve(nil)) == nil && (try? scan.resolve(second))?.id == second)
        scan.record(id: third, localName: "ELM327", cachedName: "BROM S10", connectable: false)
        precondition((try? scan.resolve(third)) == nil && (try? scan.resolve(first))?.id == first)
        let unnamed = UUID()
        scan.record(id: unnamed, cachedName: nil, rssi: 127, services: ["18F0"])
        let ad = try scan.resolve(unnamed)
        precondition(ad.isCandidate && ad.rssi == nil && ad.choice.bleID == unnamed)
    }

    private static func routes() throws {
        typealias Service = BLEProfile.Service
        func check(_ input: [Service], automatic: Bool = false) -> BLEProfile.Route? {
            try? BLEProfile.resolve(input, automatic: automatic)
        }
        let brom = Service(id: "FFF0", characteristics: [("FFF1", .notify), ("FFF2", [.write, .writeWithoutResponse])])
        let unknown = Service(id: "ABCD", characteristics: brom.characteristics)
        let vlink = Service(id: "18F0", characteristics: [("2AF1", .writeWithoutResponse), ("2AF0", .notify)])
        precondition(check([brom], automatic: true)?.writeType == .withResponse)
        precondition(check([vlink], automatic: true) == nil)
        let route = try BLEProfile.resolve([unknown, vlink], automatic: false)
        precondition(route.serviceIndex == 1 && route.txIndex == 0 && route.rxIndex == 1 && route.writeType == .withoutResponse)
        precondition(check([unknown]) == nil && check([brom, vlink]) == nil && check([brom, brom]) == nil)
        for profile in BLEProfile.known {
            var properties: [(String, CBCharacteristicProperties)] = [(profile.tx, .write), (profile.rx, .notify)]
            if profile.tx == profile.rx { properties = [(profile.tx, [.write, .notify])] }
            let service = Service(id: profile.service, characteristics: properties)
            precondition(check([service])?.profile == profile)
            precondition(check([Service(id: profile.service, characteristics: properties + properties)]) == nil)
        }
        let invalid: [[(String, CBCharacteristicProperties)]] = [
            [("FFF2", .notify), ("FFF1", .write)], [("FFF1", .read), ("FFF2", .write)],
            [("FFF1", .notify), ("FFF2", .read)], [("FFF1", .notify), ("FFFF", .write)],
            [("FFF1", .notify), ("FFF2", .write), ("FFF2", .write)]
        ]
        for items in invalid { precondition(check([Service(id: "FFF0", characteristics: items)]) == nil) }
        let split = Service(id: "FFE0", characteristics: [("FFE1", [.notify, .write]), ("FFE2", .write)])
        precondition(check([split]) == nil)
        let noAck = Service(id: "FFF0", characteristics: [("FFF1", .notify), ("FFF2", .writeWithoutResponse)])
        precondition(check([noAck], automatic: true) == nil && check([noAck])?.writeType == .withoutResponse)
    }

    private static func preferences() async throws {
        let domain = "ScannerChecks-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: folder) }
        let tools = AdapterPanelModel(defaults: defaults)
        let session = LiveSession()
        let id = UUID()
        let ble = ScannerChoice.ble(id: id, name: "My ELM")
        let spp = ScannerChoice.classic(address: "02:1A:2B:3C:4D:5E", name: "My ELM")
        precondition(tools.scanner == .automatic)
        tools.selectScanner(ble, session: session)
        precondition(AdapterPanelModel(defaults: defaults).scanner == ble)
        let cli = try MotorgraphOptions.parse(["gui", "--classic", spp.id])
        precondition(AdapterPanelModel(options: cli, defaults: defaults).scanner.id == spp.id)
        let auto = try MotorgraphOptions.parse(["gui", "--device", "BROM S10"])
        precondition(AdapterPanelModel(options: auto, defaults: defaults).scanner == .automatic)
        precondition(ScannerChoice.saved(in: defaults) == ble)
        precondition(ble.transport(scanSeconds: 1) is BLETransport && spp.transport(scanSeconds: 1) is ClassicTransport)
        tools.selectScanner(spp, session: session)
        precondition(AdapterPanelModel(defaults: defaults).scanner == spp)
        session.start(atRest: true, simulated: true, duration: 0.1, root: folder, scanner: spp)
        tools.selectScanner(ble, session: session)
        precondition(tools.scanner == spp)
        await session.waitUntilFinished()
        precondition(session.phase == .finished && session.count > 0 && session.scannerLabel == "Симуляция")
        func metadata(_ url: URL) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("meta.json"))) as! [String: Any]
        }
        let simulated = try metadata(session.folder!)
        precondition(simulated["device"] is NSNull && simulated["transport"] == nil)
        tools.selectScanner(.automatic, session: session)
        precondition(AdapterPanelModel(defaults: defaults).scanner == .automatic)
        let writer = try LiveRecording(root: folder)
        try writer.setDevice(id, info: ScannerInfo(name: ble.name, transport: "bluetooth_le",
                                                   service: "FFF0", tx: "FFF2", rx: "FFF1"))
        try writer.setSupportedMode01([12, 13])
        writer.close()
        let meta = try metadata(writer.folder)
        precondition(meta["device"] as? String == id.uuidString && meta["device_name"] as? String == ble.name)
        precondition(meta["transport"] as? String == "bluetooth_le" && meta["service"] as? String == "FFF0")
        precondition(meta["tx"] as? String == "FFF2" && meta["rx"] as? String == "FFF1")
        let archived = TripEntry(file: writer.folder.appendingPathComponent("measurements.csv"))
        precondition(archived.scannerLabel == ble.label)
    }

    private static func compatibility() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var sent = [String]()
        for reply in ["?\r>", "OK\r>", "ELM327 v1.5 garbage\r>", "ELM327 v1.5\rOK\r>", "ATI\rATI\rELM327 v1.5\r>"] {
            sent = []
            do {
                try await LiveOBD.run(ask: { sent.append($0); return reply }, onPacket: { _ in })
                preconditionFailure("Accepted an unverified adapter")
            } catch { precondition(sent == ["ATI"]) }
        }
        for action: OBDDiagnosticAction in [.checkEngine, .modules(vehicle: .audiQ3)] {
            sent = []
            do {
                _ = try await OBDDiagnostics.run(action, in: folder) { sent.append($0); return "OK\r>" }
                preconditionFailure("Diagnostic commands sent without ELM identity")
            } catch { precondition(sent == ["ATI"]) }
        }
        sent = []
        do {
            try await LiveOBD.setup { sent.append($0); return $0 == "ATI" ? "ATI\rELM327 v1.4b\r>" : "?\r>" }
            preconditionFailure("Accepted an invalid reset banner")
        } catch { precondition(sent == ["ATI", "ATWS"]) }
    }
}
