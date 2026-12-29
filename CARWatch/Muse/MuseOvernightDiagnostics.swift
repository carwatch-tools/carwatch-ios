import Foundation

final class MuseOvernightDiagnostics {
    private static let checkpointInterval: TimeInterval = 10
    private static let csvFilename = "signals.csv"
    private static let csvHeader = Data("timestamp_unix_us,signal,TP9_uV,AF7_uV,AF8_uV,TP10_uV,gyro_magnitude_deg_s\n".utf8)

    struct Recording: Codable, Identifiable {
        let id: UUID
        let startedAt: Date
        let backupAt: Date
        let systemVersion: String
        let firmware: String?
        let detectorVersion: String
        var endedAt: Date?
        var endReason: String?
        var wakeupEstimate: AthenaWakeDetector.Estimate?
        var confirmedWakeup: Date?
        var usedMuseEstimate: Bool?
        var lastSignalAt: Date?
        var hasSamples: Bool?
    }

    struct Frame {
        private var rows: [String] = []

        mutating func addEEG(_ a: Double, _ b: Double, _ c: Double, _ d: Double) {
            rows.append(",EEG,\(Float(a)),\(Float(b)),\(Float(c)),\(Float(d)),\n")
        }

        mutating func addMotion(_ magnitude: Double) {
            rows.append(",motion,,,,,\(Float(magnitude))\n")
        }

        fileprivate func append(to data: inout Data, at micros: Int64) {
            let timestamp = String(micros)
            for row in rows {
                data.append(contentsOf: timestamp.utf8)
                data.append(contentsOf: row.utf8)
            }
        }

        var isEmpty: Bool { rows.isEmpty }
    }

    private let directory: URL
    private var recording: Recording
    private let file: FileHandle
    private var pendingRows = Data()
    private var pendingSince: Date?
    private var lastSignalAt: Date?

    static func storageDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        return support.appendingPathComponent("MuseOvernightDiagnostics", isDirectory: true)
    }

    static func completedRecordings(in root: URL) -> [Recording] {
        guard let directories = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }
        return directories.compactMap { directory -> Recording? in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
                  var recording = try? JSONDecoder.overnightDiagnostics.decode(Manifest.self, from: data).recording,
                  directory.lastPathComponent == recording.id.uuidString,
                  recording.endedAt != nil else { return nil }
            if recording.hasSamples == nil {
                if let size = try? directory.appendingPathComponent(csvFilename)
                    .resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    recording.hasSamples = size > csvHeader.count
                } else {
                    recording.hasSamples = try? !legacyChunks(in: directory).isEmpty
                }
            }
            return recording
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    static func recordingDirectory(_ id: UUID, in root: URL) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func csvForExport(_ id: UUID, in root: URL) throws -> URL {
        try ensureCSV(in: recordingDirectory(id, in: root))
    }

    static func addWakeupConfirmation(
        recordingID: UUID, in root: URL, at wakeup: Date, usedMuseEstimate: Bool
    ) throws {
        let url = recordingDirectory(recordingID, in: root).appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var manifest = try JSONDecoder.overnightDiagnostics.decode(Manifest.self, from: Data(contentsOf: url))
        guard manifest.recording.endedAt != nil else { return }
        manifest.recording.confirmedWakeup = wakeup
        manifest.recording.usedMuseEstimate = usedMuseEstimate
        try writeManifest(manifest, to: url)
    }

    init(recording: Recording, in root: URL) throws {
        self.recording = recording
        directory = Self.recordingDirectory(recording.id, in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var storage = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try storage.setResourceValues(values)
        #endif
        let manifestURL = directory.appendingPathComponent("manifest.json")
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            let manifest = try JSONDecoder.overnightDiagnostics.decode(Manifest.self, from: Data(contentsOf: manifestURL))
            guard manifest.recording.endedAt == nil else { throw CocoaError(.fileWriteFileExists) }
            self.recording = manifest.recording
        }
        let csv = try Self.ensureCSV(in: directory)
        file = try FileHandle(forUpdating: csv)
        lastSignalAt = try Self.prepareForAppend(file)
        try writeManifest()
    }

    func append(_ frame: Frame, at date: Date) throws {
        guard !frame.isEmpty else { return }
        if let pendingSince, date.timeIntervalSince(pendingSince) >= Self.checkpointInterval || date < pendingSince {
            try checkpoint()
        }
        if pendingSince == nil { pendingSince = date }
        frame.append(to: &pendingRows, at: Int64((date.timeIntervalSince1970 * 1_000_000).rounded()))
        lastSignalAt = max(lastSignalAt ?? date, date)
    }

    func checkpoint() throws {
        guard !pendingRows.isEmpty else { return }
        try Self.append(pendingRows, to: file)
        pendingRows.removeAll(keepingCapacity: true)
        pendingSince = nil
    }

    func finish(
        at date: Date, reason: String, estimate: AthenaWakeDetector.Estimate?,
        confirmedWakeup: Date?, usedMuseEstimate: Bool?
    ) throws {
        try checkpoint()
        recording.lastSignalAt = lastSignalAt
        recording.hasSamples = lastSignalAt != nil
        recording.endedAt = date
        recording.endReason = reason
        recording.wakeupEstimate = estimate
        recording.confirmedWakeup = confirmedWakeup
        recording.usedMuseEstimate = usedMuseEstimate
        try writeManifest()
    }

    private static func append(_ data: Data, to file: FileHandle) throws {
        let offset = try file.seekToEnd()
        do {
            try file.write(contentsOf: data)
        } catch {
            try? file.truncate(atOffset: offset)
            throw error
        }
    }

    private static func prepareForAppend(_ file: FileHandle) throws -> Date? {
        let size = try file.seekToEnd()
        let tailSize = min(size, 4096)
        try file.seek(toOffset: size - tailSize)
        guard let tail = try file.read(upToCount: Int(tailSize)), let newline = tail.lastIndex(of: 10) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let completeSize = size - tailSize + UInt64(newline + 1)
        if completeSize < size { try file.truncate(atOffset: completeSize) }
        if completeSize == UInt64(csvHeader.count) { return nil }
        guard let previousNewline = tail[..<newline].lastIndex(of: 10),
              let comma = tail[(previousNewline + 1)..<newline].firstIndex(of: 44),
              let micros = Int64(String(decoding: tail[(previousNewline + 1)..<comma], as: UTF8.self)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Date(timeIntervalSince1970: Double(micros) / 1_000_000)
    }

    private static func legacyChunks(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func ensureCSV(in directory: URL) throws -> URL {
        let csv = directory.appendingPathComponent(csvFilename)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: csv.path) else { return csv }
        let chunks = try legacyChunks(in: directory)
        if chunks.isEmpty {
            try csvHeader.write(to: csv, options: writeOptions)
            return csv
        }

        let temporary = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? manager.removeItem(at: temporary) }
        try csvHeader.write(to: temporary, options: writeOptions)
        let output = try FileHandle(forWritingTo: temporary)
        do {
            for chunk in chunks {
                let rows = try legacyCSVRows(from: Data(contentsOf: chunk))
                try append(rows, to: output)
            }
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        try manager.moveItem(at: temporary, to: csv)
        return csv
    }

    private static func legacyCSVRows(from data: Data) throws -> Data {
        try data.withUnsafeBytes { bytes in
            var rows = Data()
            var offset = 0
            while offset < bytes.count {
                guard bytes.count - offset >= 12 else { throw CocoaError(.fileReadCorruptFile) }
                let micros = Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int64.self))
                let size = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)))
                offset += 12
                guard size <= bytes.count - offset else { throw CocoaError(.fileReadCorruptFile) }
                let end = offset + size
                var frame = Frame()
                while offset < end {
                    let tag = bytes[offset]
                    offset += 1
                    switch tag {
                    case 1:
                        guard end - offset >= 8 else { throw CocoaError(.fileReadCorruptFile) }
                        func microvolts(at index: Int) -> Double {
                            let code = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt16.self))
                            return (Double(code) - 8192) * 1450 / 16383
                        }
                        frame.addEEG(microvolts(at: offset), microvolts(at: offset + 2),
                                     microvolts(at: offset + 4), microvolts(at: offset + 6))
                        offset += 8
                    case 2:
                        guard end - offset >= 4 else { throw CocoaError(.fileReadCorruptFile) }
                        let bits = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                        frame.addMotion(Double(Float(bitPattern: bits)))
                        offset += 4
                    default:
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                frame.append(to: &rows, at: micros)
            }
            return rows
        }
    }

    private func writeManifest() throws {
        try Self.writeManifest(Manifest(recording: recording), to: directory.appendingPathComponent("manifest.json"))
    }

    private static func writeManifest(_ manifest: Manifest, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: url, options: writeOptions)
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        .atomic
        #endif
    }

    private struct Manifest: Codable {
        var recording: Recording
        var formatVersion = 2
        var sampleRateHz = AthenaWakeDetector.sampleRate
        var channelOrder = AthenaWakeDetector.electrodeNames
        var retentionSeconds: TimeInterval?
        var filterCenterHz = Athena50HzNotch.centerFrequency
        var filterBandwidthHz = Athena50HzNotch.bandwidth
        var recordingTimestampUnits = "Unix milliseconds"
        var binaryLayout: String?
    }
}

private extension JSONDecoder {
    static var overnightDiagnostics: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
