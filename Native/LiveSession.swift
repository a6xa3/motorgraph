import Foundation
import Combine

@MainActor
protocol OBDTransport: AnyObject {
    var onExchange: ((String, String, String?, OBDExchangeTime) -> Void)? { get set }
    var deviceIdentifier: UUID? { get }
    var scannerInfo: ScannerInfo? { get }
    var gate: CommandGate { get set }
    func connect() async throws
    func ask(_ command: String) async throws -> String
    func close()
}

extension BLETransport: OBDTransport {}
extension SimulatedTransport: OBDTransport {
    var scannerInfo: ScannerInfo? { nil }
}

enum LivePhase {
    case idle, connecting, preparing, recording, stopping, finished, failed

    var busy: Bool { [.connecting, .preparing, .recording, .stopping].contains(self) }
}

@MainActor
final class LiveSession: ObservableObject {
    var onFolder: ((URL) -> Void)?
    var onRecordingClosed: ((URL) -> Void)?
    var onReadings: ((String, [LiveReading]) -> Void)?
    @Published private(set) var phase = LivePhase.idle
    @Published private(set) var message = ""
    @Published private(set) var folder: URL?
    @Published private(set) var calibration: EngineCalibration?
    @Published private(set) var revision = 0
    private(set) var vehicle = TripVehicle.unspecified
    private(set) var profile = OBDProfile.analysis
    private(set) var dashboard = DashboardSnapshot()
    private var rateWindow: [(time: Double, count: Int)] = []
    private(set) var rate: Double?
    private(set) var count = 0
    private(set) var lastResponseMS: Double?
    private(set) var affectedPackets = 0
    private(set) var canErrorPackets = 0
    private(set) var elapsed = 0.0
    private(set) var lastPacketEvent: HostInstant?
    private var task: Task<Void, Never>?
    private var transport: (any OBDTransport)?
    private var lastDisplay: HostInstant?
    private var afmOrigin: HostInstant?
    private var afmJournal: AFMJournal?
    private(set) var afm: AFMTimeline?
    private(set) var simulated = false
    private(set) var scannerLabel = ""
    @Published private(set) var afmError: String?
    var canMarkAFM: Bool { phase == .recording && afmJournal != nil && !simulated }

    func markAFM(_ mode: AFMMode) {
        guard canMarkAFM else { return }
        storeAFM(mode, source: .cluster, at: .now())
    }

    private func storeAFM(_ mode: AFMMode, source: AFMSource, at instant: HostInstant) {
        guard let journal = afmJournal, let origin = afmOrigin else { return }
        let event = AFMEvent(time: instant.seconds(since: origin), utc: instant.utc, mode: mode, source: source)
        do {
            try journal.append(event)
            afm?.append(event)
            revision += 1
        } catch {
            afmError = error.localizedDescription
            journal.close()
            afmJournal = nil
        }
    }


    func start(atRest: Bool = false, vehicle: TripVehicle = .unspecified, simulated: Bool = false,
               profile: OBDProfile = .analysis, duration: Double? = nil, interval: Double = 0,
               root: URL? = nil, scanner: ScannerChoice = .automatic, scanSeconds: Double = 5) {
        guard task == nil else { return }
        let selectedVehicle: TripVehicle = simulated && vehicle == .unspecified ? .audiQ3 : vehicle
        self.vehicle = selectedVehicle
        self.profile = profile
        folder = nil
        calibration = nil
        afm = selectedVehicle == .escalade ? AFMTimeline() : nil
        afmError = nil
        self.simulated = simulated
        scannerLabel = simulated ? "Симуляция" : scanner.label
        dashboard = DashboardSnapshot()
        rateWindow.removeAll()
        rate = nil
        count = 0
        lastResponseMS = nil
        affectedPackets = 0
        canErrorPackets = 0
        elapsed = 0
        lastPacketEvent = nil
        lastDisplay = nil
        message = ""
        do { try LiveOBD.validateTiming(duration: duration, interval: interval) }
        catch {
            phase = .failed
            message = error.localizedDescription
            return
        }
        phase = .connecting
        let link: any OBDTransport = simulated
            ? SimulatedTransport(vehicle: selectedVehicle, driving: true, coldStart: profile == .thermostat)
            : scanner.transport(scanSeconds: scanSeconds)
        task = Task {
            await run(link: link, atRest: atRest, vehicle: selectedVehicle, simulated: simulated, profile: profile,
                      duration: duration, interval: interval, root: root ?? Self.logsFolder())
        }
    }

    func waitUntilFinished() async { await task?.value }

    private func run(link: any OBDTransport, atRest: Bool, vehicle: TripVehicle, simulated: Bool,
                     profile: OBDProfile, duration: Double?, interval: Double, root: URL) async {
        transport = link
        var writer: LiveRecording?
        // Idle sleep would drop Bluetooth and end the trip. A closed lid still sleeps the Mac.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                          reason: "Motorgraph recording")
        defer {
            ProcessInfo.processInfo.endActivity(awake)
            link.close()
            link.onExchange = nil
            afmJournal?.close()
            afmJournal = nil
            afmOrigin = nil
            writer?.close()
            if count > 0, let folder {
                if profile == .thermostat {
                    var report = ThermostatAnalysis(snapshot: dashboard, vehicle: vehicle).report
                    report["simulation"] = simulated
                    if phase == .failed { report["recording_error"] = message }
                    do {
                        try DiagnosticSession.save(report, at: folder.appendingPathComponent("thermostat.json"))
                    } catch {
                        phase = .failed
                        message += " Не удалось сохранить отчёт прогрева. " + error.localizedDescription
                    }
                }
                onRecordingClosed?(folder)
            }
            transport = nil
            task = nil
            revision += 1
        }
        do {
            try Task.checkCancellation()
            try await link.connect()
            try Task.checkCancellation()
            let origin = HostInstant.now()
            let recording = try LiveRecording(root: root, started: origin, vehicle: vehicle, simulated: simulated,
                                              profile: profile.rawValue, massKG: VehiclePreferences(vehicle: vehicle).massKG)
            writer = recording
            if vehicle == .escalade {
                afmOrigin = origin
                do { afmJournal = try AFMJournal(folder: recording.folder, simulated: simulated) }
                catch { afmError = error.localizedDescription }
            }
            folder = recording.folder
            onFolder?(recording.folder)
            if let id = link.deviceIdentifier {
                try recording.setDevice(id, info: link.scannerInfo)
                if let info = link.scannerInfo, info.transport == "bluetooth_le" {
                    scannerLabel = ScannerChoice.ble(id: id, name: info.name).label
                }
            }
            phase = .preparing
            var logError: Error?
            var wireReceipt: LiveRecording.RecordedExchange?
            var packetReceipt: LiveRecording.RecordedExchange?
            link.onExchange = { command, response, error, timing in
                do { wireReceipt = try recording.exchange(command, response, error, timing: timing) }
                catch let failure { logError = failure }
            }
            let receiver = ELMFastReader()
            func wireExchange(_ command: String) async throws -> String {
                wireReceipt = nil
                try Task.checkCancellation()
                if let logError { throw logError }
                let response = try await link.ask(command)
                if let logError { throw logError }
                return response
            }
            let diagnostic = DiagnosticSession(ask: { try await wireExchange($0) },
                                               sampleTime: { wireReceipt?.timestamp ?? HostInstant.now().utc })
            try await LiveOBD.run(profile: profile, duration: duration, interval: interval,
                                 requireStationaryAtStart: atRest, onEngineAddress: recording.setEngineAddress, onSupported: { pids in
                try recording.setSupportedMode01(pids)
                self.dashboard.setSupportedMode01(pids)
            }, beforePolling: { address in
                // Mode 09 needs the full, spaced CAN replies before the first ATS0.
                try await diagnostic.readCalibration(requestAddress: address) { info in
                    try recording.setCalibration(info)
                    self.calibration = info
                }
            }, onReady: {
                if self.phase == .preparing { self.phase = .recording }
            }, ask: { command in
                wireReceipt = nil
                packetReceipt = nil
                defer {
                    if let wireReceipt, wireReceipt.belongs(to: command) { packetReceipt = wireReceipt }
                }
                return try await receiver.ask(command, exchange: wireExchange)
            }, onPacket: { packet in
                if let logError { throw logError }
                receiver.didDecode(packet)
                let point = try recording.record(packet, exchange: packetReceipt)
                self.lastResponseMS = packetReceipt?.responseMS
                if packet.contains(where: { $0.status != "ok" || $0.value?.isFinite != true }) {
                    self.affectedPackets += 1
                    if packet.contains(where: { $0.status == "CAN ERROR" }) { self.canErrorPackets += 1 }
                }
                packetReceipt = nil
                self.dashboard.notePacket(at: point.time, utcMicroseconds: point.event.unixMicroseconds, source: point.source)
                self.lastPacketEvent = point.event
                self.ingest(packet, time: point.time, power: point.power, mafFuel: point.mafFuel)
                if let mode = (link as? SimulatedTransport)?.simulatedCylinderMode, self.afmJournal != nil,
                   self.afm?.events.last?.mode != mode {
                    self.storeAFM(mode, source: .simulation, at: point.event)
                }
                self.onReadings?(point.event.utc, packet)
            })
            guard count > 0 else { throw OBDIssue("За время записи не получено ни одного корректного измерения.") }
            phase = .finished
            message = "Сеанс завершён."
        } catch {
            if Task.isCancelled {
                phase = .finished
                message = folder == nil ? "Подключение отменено." : "Сеанс завершён."
            } else {
                phase = .failed
                message = error.localizedDescription
            }
        }
    }

    func stop() {
        guard let task else { return }
        phase = .stopping
        task.cancel()
        transport?.close()
    }

    static func logsFolder() -> URL {
        let fm = FileManager.default
        if let resource = Bundle.main.url(forResource: "DefaultLogsPath", withExtension: "txt"),
           let path = try? String(contentsOf: resource, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty, fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("VAG Logger/logs", isDirectory: true)
    }

    private func ingest(_ packet: [LiveReading], time: Double, power: Double?, mafFuel: Double?) {
        elapsed = time
        for reading in packet {
            let value = reading.status == "ok" ? reading.value.flatMap { $0.isFinite ? $0 : nil } : nil
            if value != nil { count += 1 }
            if let channel = DashChannel.from(pid: reading.pid, name: reading.name, unit: reading.unit) {
                dashboard.append(Sample(time: time, value: value.map { $0 * channel.scale }), to: channel)
            }
        }
        dashboard.updateAirPerRevolution()
        if packet.contains(where: { [0x0C, 0x0D, 0x10, 0x24, 0x34, 0x44, 0x5E].contains($0.pid) }) {
            dashboard.append(Sample(time: time, value: power), to: .power)
            dashboard.append(Sample(time: time, value: mafFuel), to: .mafFuel)
        }
        // A multi-PID response contains several independent channel readings.
        rateWindow.removeAll { time - $0.time > 5 }
        rateWindow.append((time, count))
        if let first = rateWindow.first, time - first.time >= 1 {
            rate = Double(count - first.count) / (time - first.time)
        } else {
            rate = nil
        }
        let now = HostInstant.now()
        if lastDisplay.map({ now.seconds(since: $0) >= 0.18 }) ?? true {
            revision += 1
            lastDisplay = now
        }
    }
}
