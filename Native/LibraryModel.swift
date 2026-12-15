import Foundation
import Combine

@MainActor
final class LibraryModel: ObservableObject {
    @Published var showingLive = true
    @Published var entries: [TripEntry] = []
    @Published var selection: URL?
    @Published var trip: TripData?
    @Published var message: String?
    @Published var loading = false
    @Published var location: URL?
    @Published private(set) var following = false
    @Published private(set) var followError: String?
    private var followTask: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var tripTask: Task<Void, Never>?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var selected: TripEntry? { entries.first { $0.id == selection } }

    func tagSelected(_ vehicle: TripVehicle) {
        guard let index = entries.firstIndex(where: { $0.id == selection }) else { return }
        entries[index].assignVehicle(vehicle, defaults: defaults)
    }

    func loadInitialLocation(recordingRoot: URL) {
        guard location == nil else { return }
        let saved = defaults.string(forKey: "TripLibraryPath")
        let adjacent = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("logs")
        let candidates = [saved, recordingRoot.path, adjacent.path].compactMap { $0 }
        if let path = candidates.first(where: FileManager.default.fileExists(atPath:)) {
            open(URL(fileURLWithPath: path), initial: true)
        }
    }

    // Keep an open trip, its cursor and any external scanner file intact.
    func recordingClosed(in folder: URL) async {
        await libraryTask?.value
        let root = folder.deletingLastPathComponent().standardizedFileURL
        guard let location else {
            open(root, initial: true)
            return
        }
        guard location.standardizedFileURL.path == root.path else { return }
        let file = folder.appendingPathComponent("measurements.csv")
        var entry = await Task.detached(priority: .utility) { TripEntry(file: file) }.value
        entry.restoreVehicle(defaults: defaults)
        guard self.location == location else { return }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            let index = entries.firstIndex(where: { $0.date < entry.date }) ?? entries.count
            entries.insert(entry, at: index)
        }
    }

    func open(_ url: URL, focus: URL? = nil, initial: Bool = false) {
        stopFollowing()
        libraryTask?.cancel()
        tripTask?.cancel()
        let previous = focus?.standardizedFileURL ?? selection
        location = url
        entries = []
        selection = nil
        trip = nil
        message = nil
        loading = true
        libraryTask = Task {
            do {
                var files = try await Task.detached(priority: .userInitiated) { try TripEntry.list(at: url) }.value
                guard !Task.isCancelled else { return }
                for i in files.indices { files[i].restoreVehicle(defaults: defaults) }
                entries = files
                // The live screen needs the sidebar only. Avoid loading an entire trip at launch.
                if initial && showingLive {
                    loading = false
                    return
                }
                let next = files.first(where: { $0.id == previous }) ?? files.first(where: { !$0.simulated }) ?? files.first
                select(next?.file)
                if !initial { defaults.set(url.path, forKey: "TripLibraryPath") }
            } catch {
                guard !Task.isCancelled else { return }
                loading = false
                message = error.localizedDescription
            }
        }
    }

    func select(_ url: URL?) {
        stopFollowing()
        tripTask?.cancel()
        selection = url
        trip = nil
        message = nil
        loading = url != nil
        guard let url else { return }
        tripTask = Task {
            do {
                let loaded = try await Task.detached(priority: .userInitiated) { try TripData.load(url) }.value
                guard !Task.isCancelled else { return }
                if loaded.afmSimulated, let index = entries.firstIndex(where: { $0.id == url && !$0.simulated }) {
                    entries[index].simulated = true
                }
                trip = loaded
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
            loading = false
        }
    }

    func stopFollowing() {
        followTask?.cancel()
        followTask = nil
        following = false
        followError = nil
    }

    /// The scanner owns the file. Refresh only after a size or modification change;
    /// keep the previous complete snapshot visible during a partial write.
    func followScannerLog() {
        guard !following, trip?.externalAFM == true, let file = selection else { return }
        following = true
        followTask = Task {
            var previous: URLResourceValues?
            while !Task.isCancelled {
                do {
                    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
                    let current = try URL(fileURLWithPath: file.path).resourceValues(forKeys: keys)
                    if previous == nil || previous?.contentModificationDate != current.contentModificationDate
                        || previous?.fileSize != current.fileSize {
                        let refreshed = try await Task.detached(priority: .utility) { try AFMScannerLog.load(file, completedRowsOnly: true) }.value
                        try Task.checkCancellation()
                        trip = refreshed
                        previous = current
                        followError = nil
                    }
                } catch {
                    if Task.isCancelled { return }
                    followError = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}
