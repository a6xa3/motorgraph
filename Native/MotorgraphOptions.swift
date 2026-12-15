import Foundation

struct MotorgraphOptions {
    enum Command: String { case gui, log, simulate, diagnose, modules, faults, scan, inspect, clear }
    var command: Command
    var simulated = false
    var record = false
    var confirmed = false
    var vehicle: TripVehicle?
    var profile = OBDProfile.analysis
    private(set) var hasExplicitProfile = false
    var scanner: ScannerChoice?
    var seconds: Double?
    var interval = 0.0
    var scanSeconds = 5.0
    var root: URL?

    static let help = """
    Моторограф · диагностика и запись OBD-II для macOS

    gui        Открыть панель. --record сразу начинает выбранную запись.
    simulate   Записать синтетическую поездку без Bluetooth.
    log        Записать показания через ELM327, начав на стоянке.
    diagnose   Прочитать Check Engine, коды и стоп-кадр.
    modules    Прочитать ответившие стандартные OBD-блоки.
    faults     Прочитать память ошибок кузова, ABS, коробки и других блоков.
    scan       Устройства BLE и сопряжённые Bluetooth Classic SPP.
    inspect    Сервисы GATT и свойства характеристик.
    clear      Сбросить ошибки OBD. На автомобиле нужен --confirm.

    --vehicle generic|audi-q3|escalade
    --profile analysis|thermostat|basic|extended|pressure|fuel|load
    thermostat  Прогрев с холодного запуска. Подключайтесь до пуска двигателя.
    --seconds СЕК    по умолчанию 30 с, для log --profile thermostat 1200 с
    --interval СЕК   дополнительная пауза между запросами
    --output ПАПКА   каталог для сеансов
    --device UUID    BLE из scan или "BROM S10" для автопоиска
    --classic АДРЕС  сопряжённый ELM327 с SPP из scan
    --scan-seconds СЕК   длительность поиска BLE
    --simulate       симулятор для gui, diagnose, modules, faults или clear
    --confirm        подтвердить сброс ошибок на автомобиле
    --help           показать справку
    --version        показать версию
    """

    static func parse(_ args: [String]) throws -> Self {
        guard let verb = args.first, let command = Command(rawValue: verb) else {
            throw OBDIssue("Неизвестная команда. Список команд доступен через --help.")
        }
        let inventory = command == .scan || command == .inspect
        let recording = [.log, .simulate, .gui].contains(command)
        var allowed: Set<String> = []
        if !inventory { allowed.formUnion(["--vehicle", "--output"]) }
        if command != .simulate { allowed.formUnion(["--device", "--scan-seconds"]) }
        if [.gui, .log, .diagnose, .modules, .faults, .clear].contains(command) { allowed.insert("--classic") }
        if command == .clear { allowed.insert("--confirm") }
        if recording { allowed.formUnion(["--profile", "--seconds", "--interval"]) }
        if [.gui, .diagnose, .modules, .faults, .clear].contains(command) { allowed.insert("--simulate") }
        if command == .gui { allowed.insert("--record") }
        var result = Self(command: command)
        var seen = Set<String>()
        var iterator = args.dropFirst().makeIterator()
        func number(_ input: String, _ option: String, zeroAllowed: Bool) throws -> Double {
            guard let value = Double(input), value.isFinite, (zeroAllowed ? value >= 0 : value > 0),
                  value < Double(Int64.max) / 1e9 else { throw OBDIssue("Недопустимое значение \(option): \(input)") }
            return value
        }
        while let key = iterator.next() {
            if key == "--rx" || key == "--tx" {
                throw OBDIssue("Уберите --tx и --rx. Моторограф проверяет характеристики сканера по UUID и свойствам.")
            }
            guard allowed.contains(key), seen.insert(key).inserted else { throw OBDIssue("Лишний или повторный аргумент: \(key)") }
            if key == "--simulate" { result.simulated = true; continue }
            if key == "--record" { result.record = true; continue }
            if key == "--confirm" { result.confirmed = true; continue }
            guard let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw OBDIssue("Укажите значение \(key).")
            }
            switch key {
            case "--vehicle":
                if value == "generic" { result.vehicle = .unspecified }
                else if let selected = TripVehicle(rawValue: value) { result.vehicle = selected }
                else { throw OBDIssue("Неизвестный автомобиль: \(value)") }
            case "--profile":
                guard let selected = OBDProfile(rawValue: value) else { throw OBDIssue("Неизвестный профиль: \(value)") }
                result.profile = selected
                result.hasExplicitProfile = true
            case "--device":
                if value.caseInsensitiveCompare("BROM S10") == .orderedSame {
                    result.scanner = .automatic
                } else {
                    guard let id = UUID(uuidString: value) else { throw OBDIssue("Укажите UUID устройства из scan или имя BROM S10.") }
                    result.scanner = .ble(id: id, name: "Сканер")
                }
            case "--classic":
                guard let address = ClassicTransport.canonicalAddress(value) else {
                    throw OBDIssue("Укажите адрес сопряжённого сканера из scan в формате AA:BB:CC:DD:EE:FF.")
                }
                result.scanner = .classic(address: address, name: "Сканер")
            case "--seconds": result.seconds = try number(value, key, zeroAllowed: false)
            case "--scan-seconds": result.scanSeconds = try number(value, key, zeroAllowed: false)
            case "--interval": result.interval = try number(value, key, zeroAllowed: true)
            case "--output": result.root = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
            default: throw OBDIssue("Неизвестный аргумент: \(key)")
            }
        }
        if command == .simulate { result.simulated = true }
        if seen.contains("--classic") && !seen.isDisjoint(with: ["--device", "--scan-seconds"]) {
            throw OBDIssue("Для Bluetooth Classic уберите параметры BLE.")
        }
        if result.simulated && !seen.isDisjoint(with: ["--device", "--classic", "--scan-seconds"]) {
            throw OBDIssue("Для симулятора уберите параметры Bluetooth.")
        }
        if command == .clear && !result.simulated && !result.confirmed {
            throw OBDIssue("Сброс ошибок на автомобиле требует --confirm. Для репетиции добавьте --simulate.")
        }
        if command == .faults && !result.simulated && (result.vehicle ?? .unspecified) == .unspecified {
            throw OBDIssue("Укажите автомобиль: --vehicle audi-q3 или --vehicle escalade.")
        }
        if command == .simulate || command == .log {
            result.seconds = result.seconds ?? (command == .log && result.profile == .thermostat ? 1200 : 30)
            if !seen.contains("--profile") {
                result.profile = result.vehicle == .escalade ? .analysis : .fuel
            }
        }
        if result.simulated && !seen.contains("--interval") {
            result.interval = result.vehicle == .escalade ? 0.05 : 0.15
        }
        return result
    }
}
