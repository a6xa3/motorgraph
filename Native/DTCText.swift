import Foundation

/// Short Russian names of fault codes. The list comes from OBDScanner, see THIRD_PARTY.md.
struct DTCText {
    static let shared = DTCText(Bundle.main.url(forResource: "dtc", withExtension: "tsv"))
    private var names = [Substring: Substring]()

    init(_ file: URL?) {
        guard let file, let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1)
            if fields.count == 2 { names[fields[0]] = fields[1] }
        }
    }

    /// Adds the names of all codes the report mentions. A maker's own code means something else on another make.
    func explain(_ report: String, vehicle: TripVehicle) -> String {
        let make: Substring = switch vehicle {
        case .audiQ3: "vag/"
        case .escalade: "gm/"
        case .unspecified: "-/"
        }
        var lines = [String](), seen = Set<Substring>()
        for match in report.matches(of: #/\b[PCBU][0-3][0-9A-F]{3}\b/#) where seen.insert(match.output).inserted {
            if let name = names[make + match.output] ?? names[match.output] { lines.append("\(match.output) — \(name)") }
        }
        return lines.isEmpty ? report : report + "\n\n" + lines.joined(separator: "\n")
    }
}
