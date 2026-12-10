import AVFoundation
import AppKit
import Foundation

struct RecordingEntry: Identifiable, Hashable {
    let id: URL
    let name: String
    let createdAt: Date
    let byteSize: Int64
    /// Filled in asynchronously; `nil` until the asset has been inspected.
    var duration: TimeInterval?

    var url: URL { id }

    // Formatters are costly to build and these labels are re-read on every panel
    // render, so each is made once.
    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB, .useKB]
        formatter.countStyle = .file
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var sizeLabel: String {
        Self.sizeFormatter.string(fromByteCount: byteSize)
    }

    var dateLabel: String {
        Self.dateFormatter.string(from: createdAt)
    }

    var subtitle: String {
        guard let duration else { return "\(dateLabel) · \(sizeLabel)" }
        return "\(dateLabel) · \(duration.recordingClockString) · \(sizeLabel)"
    }
}

/// Lists finished recordings in the output folder so users can find, play, or delete
/// them without leaving the app. Purely a view over the filesystem — nothing is cached
/// to disk, so deleting a file in Finder is reflected on the next refresh.
@MainActor
final class RecordingLibrary: ObservableObject {
    @Published private(set) var entries: [RecordingEntry] = []
    @Published private(set) var isLoading = false

    /// Newest first; the panel only ever shows a handful.
    private let maximumEntries = 12
    private var durationTask: Task<Void, Never>?

    func refresh(in directory: URL, excluding excludedURL: URL? = nil) {
        isLoading = true
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let excludedPath = excludedURL?.standardizedFileURL.path
        let found = contents
            // GIF exports belong in the list; the cursor-track `.json` sidecars do not.
            .filter { url in
                guard ["mp4", "gif"].contains(url.pathExtension.lowercased()) else { return false }
                if let excludedPath, url.standardizedFileURL.path == excludedPath { return false }
                return true
            }
            .compactMap { url -> RecordingEntry? in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let createdAt = values?.contentModificationDate ?? .distantPast
                let byteSize = Int64(values?.fileSize ?? 0)
                return RecordingEntry(
                    id: url,
                    name: url.lastPathComponent,
                    createdAt: createdAt,
                    byteSize: byteSize,
                    duration: existingDuration(for: url, modifiedAt: createdAt, byteSize: byteSize)
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(maximumEntries)

        entries = Array(found)
        isLoading = false
        loadMissingDurations()
    }

    func reveal(_ entry: RecordingEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
    }

    func open(_ entry: RecordingEntry) {
        NSWorkspace.shared.open(entry.url)
    }

    /// Moves the file to the Trash so a mis-click stays recoverable.
    func moveToTrash(_ entry: RecordingEntry) throws {
        try FileManager.default.trashItem(at: entry.url, resultingItemURL: nil)
        entries.removeAll { $0.id == entry.id }
    }

    private func existingDuration(for url: URL, modifiedAt: Date, byteSize: Int64) -> TimeInterval? {
        guard let existing = entries.first(where: { $0.id == url }),
              existing.createdAt == modifiedAt,
              existing.byteSize == byteSize
        else { return nil }
        return existing.duration
    }

    private func loadMissingDurations() {
        let pending = entries.filter { $0.duration == nil }.map(\.url)
        guard !pending.isEmpty else { return }

        durationTask?.cancel()
        durationTask = Task { [weak self] in
            for url in pending {
                if Task.isCancelled { return }
                let asset = AVURLAsset(url: url)
                guard let duration = try? await asset.load(.duration),
                      duration.isNumeric
                else { continue }
                let seconds = CMTimeGetSeconds(duration)
                guard seconds.isFinite, seconds >= 0 else { continue }
                guard let self, !Task.isCancelled else { return }
                if let index = self.entries.firstIndex(where: { $0.id == url }) {
                    self.entries[index].duration = seconds
                }
            }
        }
    }
}
