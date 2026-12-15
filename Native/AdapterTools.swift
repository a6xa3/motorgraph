import Combine
import Foundation

enum AdapterTool: String {
    case scan, inspect, diagnose, modules, faults, clear

    var reportKind: String {
        switch self {
        case .diagnose: return "check_engine"
        case .clear: return "clear_dtc"
        case .modules: return "obd_modules"
        case .faults: return "module_faults"
        default: return rawValue
        }
    }
}

@MainActor
enum AdapterTools {
    static func run(_ tool: AdapterTool, vehicle: TripVehicle, simulated: Bool, root: URL,
                    scanner: ScannerChoice, scanSeconds: Double, confirmed: Bool = false,
                    onFolder: (URL) -> Void) async throws -> String {
        if tool == .scan || tool == .inspect {
            guard !simulated else { throw OBDIssue("Поиск BLE и просмотр GATT доступны для физических устройств.") }
            guard !scanner.isClassic || tool == .scan else { throw OBDIssue("Просмотр GATT доступен только для BLE.") }
            let adapter = BLETransport(device: scanner.bleID, scanSeconds: scanSeconds, purpose: tool == .scan ? .scan : .inspect)
            defer { adapter.close() }
            try await adapter.connect()
            if tool == .scan, scanner.bleID == nil {
                let paired = ClassicTransport.pairedScanners().map { "\($0.id)  \($0.name)  Bluetooth Classic · SPP" }
                return ([adapter.inventory] + paired).joined(separator: "\n")
            }
            return adapter.inventory
        }
        let selectedVehicle: TripVehicle = simulated && vehicle == .unspecified ? .audiQ3 : vehicle
        let action: OBDDiagnosticAction
        switch tool {
        case .clear:
            guard confirmed || simulated else { throw OBDIssue("Сброс ошибок меняет данные автомобиля. Сначала подтвердите его.") }
            action = .clear(vehicle: vehicle)
        case .diagnose: action = .checkEngine
        case .modules: action = .modules(vehicle: vehicle)
        case .faults:
            guard selectedVehicle != .unspecified else { throw OBDIssue("Выберите автомобиль: адреса блоков у Audi и Cadillac разные.") }
            action = .faults(vehicle: selectedVehicle)
        default: throw OBDIssue("Неизвестный вид отчёта.")
        }

        let adapter: any OBDTransport = simulated
            ? SimulatedTransport(vehicle: selectedVehicle, engineOff: tool == .clear)
            : scanner.transport(scanSeconds: scanSeconds)
        defer { adapter.close() }
        if tool == .clear { adapter.gate.allowClearOnce() }
        try await adapter.connect()
        let writer = try LiveRecording(root: root, vehicle: selectedVehicle, simulated: simulated, reportKind: tool.reportKind)
        defer { adapter.onExchange = nil; writer.close() }
        onFolder(writer.folder)
        if let id = adapter.deviceIdentifier { try writer.setDevice(id, info: adapter.scannerInfo) }
        var lastStamp = HostInstant.now().utc
        var writeError: Error?
        adapter.onExchange = { command, reply, error, timing in
            do { lastStamp = try writer.exchange(command, reply, error, timing: timing).timestamp }
            catch { writeError = error }
        }
        do {
            let report = try await OBDDiagnostics.run(action, in: writer.folder, simulation: simulated, sampleTime: { lastStamp },
                                                      onCalibration: writer.setCalibration) { command in
                try Task.checkCancellation()
                if let writeError { throw writeError }
                do {
                    let reply = try await adapter.ask(command)
                    if let writeError { throw writeError }
                    return reply
                } catch { throw writeError ?? error }
            }
            return DTCText.shared.explain(report, vehicle: selectedVehicle)
        } catch let issue as OBDIssue {
            // A clear that left codes behind reports them as an error.
            throw OBDIssue(DTCText.shared.explain(issue.localizedDescription, vehicle: selectedVehicle))
        }
    }
}

@MainActor
final class AdapterPanelModel: ObservableObject {
    @Published var simulated = false
    @Published var profile = OBDProfile.analysis
    @Published var showingOil = false
    @Published var showingVehicle = false
    @Published var showingTools = false
    @Published var showingScanner = false
    @Published var askingToClear = false
    @Published private(set) var scanner: ScannerChoice
    @Published private(set) var busy = false
    @Published private(set) var output = ""
    @Published private(set) var folder: URL?
    private var task: Task<Void, Never>?
    private var initialOptions: MotorgraphOptions?
    private var profileVehicle: TripVehicle?
    private let defaults: UserDefaults
    var scanSeconds = 5.0
    var root: URL { outputRoot ?? LiveSession.logsFolder() }
    private var outputRoot: URL?
    private var duration: Double?
    private var interval = 0.0

    init(options: MotorgraphOptions? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        scanner = options?.scanner ?? ScannerChoice.saved(in: defaults)
        initialOptions = options
        guard let options else { return }
        simulated = options.simulated
        profile = options.profile
        outputRoot = options.root
        scanSeconds = options.scanSeconds
        duration = options.seconds
        interval = options.interval
    }

    func applyInitial(to session: LiveSession, vehicle: inout TripVehicle) {
        let options = initialOptions
        initialOptions = nil
        if let selected = options?.vehicle { vehicle = selected }
        if options?.hasExplicitProfile == true {
            profileVehicle = vehicle
        } else {
            selectVehicle(vehicle)
        }
        if options?.record == true { startRecording(session, vehicle: vehicle) }
    }

    func selectVehicle(_ vehicle: TripVehicle) {
        guard vehicle != profileVehicle else { return }
        profileVehicle = vehicle
        profile = VehiclePreferences(vehicle: vehicle).profile ?? .analysis
    }

    func selectScanner(_ choice: ScannerChoice, session: LiveSession) {
        guard !busy, !session.phase.busy else { return }
        scanner = choice
        choice.save(in: defaults)
        resetReport()
    }

    func startRecording(_ session: LiveSession, vehicle: TripVehicle) {
        guard !busy, !showingScanner, !session.phase.busy else { return }
        session.start(atRest: true, vehicle: vehicle, simulated: simulated, profile: profile, duration: duration,
                      interval: interval, root: root, scanner: scanner, scanSeconds: scanSeconds)
    }

    func run(_ tool: AdapterTool, vehicle: TripVehicle, confirmed: Bool = false) {
        guard !busy, !showingScanner else { return }
        resetReport()
        busy = true
        output = "Выполняется…"
        task = Task {
            defer { busy = false; task = nil }
            do {
                output = try await AdapterTools.run(tool, vehicle: vehicle, simulated: simulated, root: root,
                                                    scanner: tool == .scan ? .automatic : scanner, scanSeconds: scanSeconds,
                                                    confirmed: confirmed) { folder = $0 }
            } catch { output = error is CancellationError ? "Операция остановлена." : error.localizedDescription }
        }
    }

    func resetReport() {
        guard !busy else { return }
        output = ""
        folder = nil
    }
    func stop() { task?.cancel() }
}
