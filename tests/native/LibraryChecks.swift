import Foundation

@MainActor
@main
private enum LibraryChecks {
    static func waitForLoad(_ model: LibraryModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.loading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(!model.loading && model.message == nil, model.message ?? "Archive timed out")
    }

    static func main() async throws {
        let key = "motorgraph-library-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: base)
        }
        let root = base.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("previous.csv")
        let csv = "timestamp_utc,elapsed_s,pid,parameter,value,unit,status\nx,0,0C,rpm,800,rpm,ok\n"
        try csv.write(to: first, atomically: true, encoding: .utf8)
        defaults.set(base.appendingPathComponent("missing").path, forKey: "TripLibraryPath")
        let model = LibraryModel(defaults: defaults)
        model.loadInitialLocation(recordingRoot: root)
        try await waitForLoad(model)
        precondition(model.entries.map(\.id) == [first] && model.trip == nil && model.selection == nil)

        model.showingLive = false
        model.select(first)
        try await waitForLoad(model)
        precondition(model.trip?.rowCount == 1)
        model.tagSelected(.audiQ3)
        var tagged = TripEntry(file: first)
        tagged.restoreVehicle(defaults: defaults)
        precondition(model.selected?.vehicle == .audiQ3 && tagged.vehicle == .audiQ3)
        model.tagSelected(.unspecified)
        tagged.restoreVehicle(defaults: defaults)
        precondition(tagged.vehicle == .unspecified)
        let unchanged = try String(contentsOf: first, encoding: .utf8)
        precondition(unchanged == csv)
        let session = LiveSession()
        var closed: URL?
        session.onRecordingClosed = { closed = $0 }
        session.start(vehicle: .escalade, simulated: true, duration: 0.1, root: root)
        await session.waitUntilFinished()
        guard let closed, closed == session.folder else { preconditionFailure("Missing completion callback") }
        await model.recordingClosed(in: closed)
        await model.recordingClosed(in: closed)
        precondition(model.entries.count == 2 && model.entries.filter(\.simulated).count == 1)
        var explicit = model.entries.first(where: \.simulated)!
        explicit.assignVehicle(.audiQ3, defaults: defaults)
        precondition(explicit.vehicle == .escalade)
        precondition(model.selection == first && model.trip?.rowCount == 1 && !model.showingLive)

        let outside = base.appendingPathComponent("other.csv")
        try csv.write(to: outside, atomically: true, encoding: .utf8)
        model.open(outside)
        try await waitForLoad(model)
        await model.recordingClosed(in: closed)
        precondition(model.entries.map(\.id) == [outside] && model.selection == outside)
        let reopened = LibraryModel(defaults: defaults)
        reopened.loadInitialLocation(recordingRoot: root)
        try await waitForLoad(reopened)
        precondition(reopened.entries.map(\.id) == [outside] && reopened.trip == nil)

        let fresh = LibraryModel(defaults: defaults)
        await fresh.recordingClosed(in: closed)
        try await waitForLoad(fresh)
        precondition(fresh.entries.count == 2 && fresh.trip == nil)
        print("Проверены каталог записи при запуске, обновление без потери открытой поездки и отдельный CSV.")
    }
}
