import Foundation

private func check(_ condition: Bool, _ message: String) {
    if !condition { fatalError(message) }
}

@main
enum ReadOnlyCommandChecks {
    /// No link is open here, so a permitted command only gets as far as the connection check.
    @MainActor static func refused(_ command: String, _ link: any OBDTransport) async -> Bool {
        do { _ = try await link.ask(command) }
        catch { return error.localizedDescription.contains("Команда отклонена") }
        fatalError("Sent without a connection")
    }

    @MainActor static func main() async throws {
        let links: [any OBDTransport] = [BLETransport(), ClassicTransport(address: "AA:BB:CC:DD:EE:FF"), SimulatedTransport()]
        for link in links {
            for command in ["04", "04 1", "0400", "08", "0801", "10", "1003", "1101", "14FFFFFF", "2701", "2E1133", "2F1133",
                            "3101", "3B00", "3E00", "AE00", "221133", "010", "01 0C", "010C\r04", "010C\n", "010C 04", "", "AT",
                            "ATPP2CSV81", "AT@3X", "ATSH7E0\r04", "ATSH101", "ATCRA", "ATSP0", "ATMA", "ATBRD10"] {
                let blocked = await refused(command, link)
                check(blocked, "\(type(of: link)) would send \(command.debugDescription)")
            }
            for command in ["ATWS", "ATSH7E0", "ATCRA7E8", "0100", "010C0D 2", "03", "0904"] {
                let blocked = await refused(command, link)
                check(!blocked, "\(type(of: link)) would refuse \(command)")
            }
        }

        // Clearing codes needs a permission, and one permission lets exactly one command through.
        for link in links {
            link.gate.allowClearOnce()
            var passed: [Bool] = []
            for command in ["04 1", "0400", "04", "04"] { passed.append(!(await refused(command, link))) }
            check(passed == [false, false, true, false], "\(type(of: link)): \(passed)")
        }

        // One adapter serves one session at a time.
        let id = UUID()
        var lease: AdapterLease? = try AdapterLease(identifier: id)
        check((try? AdapterLease(identifier: id)) == nil, "Two sessions share one adapter")
        withExtendedLifetime(lease) {}
        lease = nil
        check((try? AdapterLease(identifier: id)) != nil, "The adapter stays busy after its session")

        // The simulator applies the same filter, so every simulated session for
        // both cars proves that the real one would not be stopped halfway.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motorgraph-read-only-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for vehicle in [TripVehicle.audiQ3, .escalade] {
            for profile in OBDProfile.allCases {
                let session = LiveSession()
                session.start(vehicle: vehicle, simulated: true, profile: profile, duration: 0.3, root: root)
                await session.waitUntilFinished()
                check(session.phase == .finished, "\(profile.rawValue): \(session.message)")
            }
            for tool in [AdapterTool.diagnose, .modules, .faults, .clear] {
                _ = try await AdapterTools.run(tool, vehicle: vehicle, simulated: true, root: root,
                                               scanner: .automatic, scanSeconds: 1, onFolder: { _ in })
            }
        }
        print("Read-only command checks passed")
    }
}
