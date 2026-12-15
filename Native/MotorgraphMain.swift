import CoreFoundation
import Darwin
import Foundation
import SwiftUI

@main
enum MotorgraphMain {
    @MainActor static var guiOptions: MotorgraphOptions?

    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args.first?.hasPrefix("-psn_") == true || args.first?.hasPrefix("-NS") == true {
            MotorgraphApp.main()
            return
        }
        if args.contains("--help") || args == ["-h"] || args == ["help"] { print(MotorgraphOptions.help); return }
        if args == ["--version"] {
            print("Моторограф", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
            return
        }
        do {
            let options = try MotorgraphOptions.parse(args)
            if options.command == .gui {
                guiOptions = options
                MotorgraphApp.main()
                return
            }
            let work = Task {
                do {
                    try await execute(options)
                    try Task.checkCancellation()
                    exit(0)
                } catch {
                    if error is CancellationError { exit(130) }
                    fail(error, code: 1)
                }
            }
            signal(SIGINT, SIG_IGN)
            let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            interrupt.setEventHandler { work.cancel() }
            interrupt.resume()
            // RFCOMM uses a run loop, in addition to the main queue used by BLE.
            withExtendedLifetime(interrupt) { CFRunLoopRun() }
        } catch { fail(error, code: 2) }
    }

    private static func fail(_ error: Error, code: Int32) -> Never {
        FileHandle.standardError.write(Data(("Моторограф: " + error.localizedDescription + "\n").utf8))
        exit(code)
    }

    @MainActor private static func execute(_ options: MotorgraphOptions) async throws {
        let vehicle = options.vehicle ?? .unspecified
        if options.command == .simulate || options.command == .log {
            let session = LiveSession()
            session.onFolder = { folder in
                print(folder.path)
                fflush(stdout)
            }
            session.onReadings = { stamp, rows in
                for row in rows {
                    let display = row.value.map { String($0) } ?? "—"
                    print("\(stamp)  \(row.name)  \(display) \(row.unit)  [\(row.status)]")
                }
                fflush(stdout)
            }
            session.start(atRest: true, vehicle: vehicle, simulated: options.simulated, profile: options.profile,
                          duration: options.seconds, interval: options.interval, root: options.root, scanner: options.scanner ?? .automatic,
                          scanSeconds: options.scanSeconds)
            await withTaskCancellationHandler {
                await session.waitUntilFinished()
            } onCancel: { Task { @MainActor in session.stop() } }
            if let info = session.calibration { print(info.summary(simulation: session.simulated)) }
            if session.profile == .thermostat, session.count > 0 {
                print(ThermostatAnalysis(snapshot: session.dashboard, vehicle: session.vehicle).summary)
            }
            if session.phase == .failed { throw OBDIssue(session.message) }
            print("Записано измерений:", session.count)
            return
        }
        guard let tool = AdapterTool(rawValue: options.command.rawValue) else { throw OBDIssue("Неизвестная команда.") }
        let result = try await AdapterTools.run(tool, vehicle: vehicle, simulated: options.simulated,
                                                root: options.root ?? LiveSession.logsFolder(), scanner: options.scanner ?? .automatic,
                                                scanSeconds: options.scanSeconds, confirmed: options.confirmed) { print($0.path) }
        print(result)
    }
}
