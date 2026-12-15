import Foundation

@main
struct CommandLineChecks {
    static func main() throws {
        let options = try MotorgraphOptions.parse(["gui", "--vehicle", "escalade", "--simulate", "--record",
                                                  "--seconds", "0.5", "--interval", "0", "--profile", "pressure"])
        precondition(options.vehicle == .escalade && options.simulated && options.record && options.profile == .pressure)
        precondition(options.seconds == 0.5 && options.interval == 0)
        let defaults = try MotorgraphOptions.parse(["gui"])
        precondition(!defaults.record && !defaults.simulated && defaults.vehicle == nil && defaults.seconds == nil)
        let device = UUID()
        let inventory = try MotorgraphOptions.parse(["inspect", "--device", device.uuidString])
        precondition(inventory.scanner?.bleID == device && !inventory.simulated)
        let classic = try MotorgraphOptions.parse(["log", "--classic", "ab-cd-ef-12-34-56"])
        precondition(classic.scanner?.id == "AB:CD:EF:12:34:56")
        let brom = try MotorgraphOptions.parse(["gui", "--device", "brom s10"])
        precondition(brom.scanner == .automatic && defaults.scanner == nil)
        let simulation = try MotorgraphOptions.parse(["simulate", "--vehicle", "escalade"])
        precondition(simulation.profile == .analysis && simulation.simulated && simulation.seconds == 30)
        let recording = try MotorgraphOptions.parse(["log", "--vehicle", "escalade"])
        precondition(recording.profile == .analysis && !recording.simulated)
        let explicit = try MotorgraphOptions.parse(["log", "--vehicle", "escalade", "--profile", "pressure"])
        precondition(explicit.profile == .pressure)
        let cold = try MotorgraphOptions.parse(["log", "--vehicle", "escalade", "--profile", "thermostat"])
        precondition(cold.profile == .thermostat && cold.seconds == 1200 && !cold.simulated)
        let short = try MotorgraphOptions.parse(["simulate", "--profile", "thermostat", "--seconds", "8"])
        precondition(short.profile == .thermostat && short.seconds == 8 && short.simulated)
        let audi = try MotorgraphOptions.parse(["log", "--vehicle", "audi-q3"])
        precondition(audi.profile == .fuel)
        let clear = try MotorgraphOptions.parse(["clear", "--vehicle", "escalade", "--confirm"])
        precondition(clear.confirmed && !clear.simulated && clear.vehicle == .escalade)
        let rehearsal = try MotorgraphOptions.parse(["clear", "--simulate", "--vehicle", "escalade"])
        precondition(rehearsal.simulated && !rehearsal.confirmed)
        let viaClassic = try MotorgraphOptions.parse(["clear", "--confirm", "--classic", classic.scanner!.id])
        precondition(viaClassic.scanner == classic.scanner)
        let faults = try MotorgraphOptions.parse(["faults", "--vehicle", "escalade"])
        precondition(faults.command == .faults && faults.vehicle == .escalade && !faults.simulated)
        for args in [["clear"], ["faults"], ["faults", "--vehicle", "generic"], ["faults", "--vehicle", "escalade", "--confirm"], ["clear", "--vehicle", "audi-q3"], ["diagnose", "--confirm"], ["gui", "--confirm"],
                     ["scan", "--simulate"], ["gui", "--simulate", "--device", "BROM S10"], ["log", "--tx", "29"],
                     ["inspect", "--classic", classic.scanner!.id], ["log", "--classic", "/dev/cu.debug-console"],
                     ["gui", "--classic", classic.scanner!.id, "--simulate"],
                     ["log", "--classic", classic.scanner!.id, "--device", device.uuidString],
                     ["gui", "--classic", classic.scanner!.id, "--scan-seconds", "3"],
                     ["log", "--seconds", "nan"], ["simulate", "--seconds", "-1"], ["log", "--seconds", "0"],
                     ["gui", "--profile", "x"], ["simulate", "--output"], ["log", "--vehicle", "audi"],
                     ["log", "--interval", "0", "--interval", "1"]] {
            precondition((try? MotorgraphOptions.parse(args)) == nil, args.joined(separator: " "))
        }
        print("Native launch options, hardware/simulation selection and invalid arguments passed.")
    }
}
