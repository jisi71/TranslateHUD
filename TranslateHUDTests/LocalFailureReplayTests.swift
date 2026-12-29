#if TRANSLATEHUD_LOCAL_FAILURES
import AppKit
import Darwin
import ImageIO
import XCTest
@testable import TranslateHUD

/// Read-only offline probes. A historical failure has neither a reference translation
/// nor an OCR transcript verified by a user. Never count a completed probe as a fix.
@MainActor
final class LocalFailureReplayTests: XCTestCase {
    private struct Record: Codable {
        let schemaVersion: Int
        let caseID: UUID
        let id: UUID
        let surface: String
        let stage: String
        let original: String
        let target: String?
        let category: String
        let reason: String
        let hasScreenshot: Bool
    }

    private struct Counts {
        var cases = 0, records = 0, invalid = 0
        var network = 0, service = 0, interaction = 0
        var prepared = 0, counted = 0, overTrialLimit = 0, noText = 0, unsafeText = 0
        var validatorChecks = 0, unknownTarget = 0, invariantFailures = 0
        var images = 0, ready = 0, empty = 0, qrOnly = 0, unavailable = 0, recognitionErrors = 0

        var summary: String {
            "LOCAL_FAILURE_REPLAY cases=\(cases) records=\(records) invalid=\(invalid) " +
            "unverified=\(records) network=\(network) service=\(service) interaction=\(interaction) " +
            "prepared=\(prepared) counted=\(counted) overTrialLimit=\(overTrialLimit) " +
            "noText=\(noText) unsafeText=\(unsafeText) validatorChecks=\(validatorChecks) " +
            "unknownTarget=\(unknownTarget) invariantFailures=\(invariantFailures) images=\(images) ready=\(ready) " +
            "empty=\(empty) qrOnly=\(qrOnly) unavailable=\(unavailable) recognitionErrors=\(recognitionErrors)"
        }
    }

    func testReplayLocalFailureHistory() async throws {
        let counts = await replay(LocalFailureStore.historyRoot)
        XCTAssertEqual(counts.invalid, 0)
        print(counts.summary)
        XCTAssertEqual(counts.invariantFailures, 0)
        guard counts.counted + counts.images > 0 else {
            throw XCTSkip("No replayable local inputs")
        }
    }

    /// Open once per directory. Never resolve a path from JSON, and never re-open
    /// an absolute pathname after checking its metadata.
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY

    private func entries(_ fd: Int32) -> [String]? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        guard let directory = fdopendir(copy) else { close(copy); return nil }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? result : nil }
            let size = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(size), as: UTF8.self)
            }
            if !name.hasPrefix(".") { result.append(name) }
        }
    }

    private func uuid(_ name: String) -> UUID? {
        guard name.utf8.count == 36, let value = UUID(uuidString: name),
              value.uuidString.lowercased() == name.lowercased() else { return nil }
        return value
    }

    private func readFile(_ name: String, in fd: Int32, limit: Int) -> Data? {
        guard name == "screenshot.png" || (name.hasSuffix(".json") && uuid(String(name.dropLast(5))) != nil)
        else { return nil }
        let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { return nil }
        return data
    }

    private func replay(_ root: URL) async -> Counts {
        var counts = Counts()
        let directory = Darwin.open(root.path, Self.directoryFlags)
        guard directory >= 0 else {
            if errno != ENOENT { counts.invalid += 1 }
            return counts
        }
        defer { close(directory) }
        guard let folders = entries(directory) else { counts.invalid += 1; return counts }
        for folder in folders {
            guard let caseID = uuid(folder) else { counts.invalid += 1; continue }
            let fd = openat(directory, folder, Self.directoryFlags)
            guard fd >= 0 else { counts.invalid += 1; continue }
            defer { close(fd) }
            guard let names = entries(fd) else { counts.invalid += 1; continue }
            counts.cases += 1
            var needsOCR = false
            for name in names where name.hasSuffix(".json") {
                guard let id = uuid(String(name.dropLast(5))),
                      let data = readFile(name, in: fd, limit: 4 * 1024 * 1024),
                      String(data: data, encoding: .utf8) != nil,
                      let record = try? JSONDecoder().decode(Record.self, from: data),
                      record.schemaVersion == 1, record.id == id, record.caseID == caseID,
                      ["selection_translate", "screenshot_ocr_translate"].contains(record.surface),
                      ["capture", "recognition", "selection", "translation"].contains(record.stage)
                else { counts.invalid += 1; continue }
                counts.records += 1
                switch record.category {
                case "network", "timeout": counts.network += 1
                case "quota", "rate_limit", "auth", "config", "unavailable": counts.service += 1
                default: break
                }
                if record.stage == "selection" || record.stage == "capture" || record.category == "permission" {
                    counts.interaction += 1
                }
                let selection = record.surface == "selection_translate"
                if !selection {
                    if record.hasScreenshot { needsOCR = true } else { counts.unavailable += 1 }
                }
                probeText(record, selection: selection, counts: &counts)
            }
            // Retries share one screenshot but may each have a different edited draft.
            if needsOCR {
                guard let data = readFile("screenshot.png", in: fd, limit: 64 * 1024 * 1024),
                      let image = decodePNG(data) else { counts.unavailable += 1; continue }
                counts.images += 1
                switch await recognize(image) {
                case .ready: counts.ready += 1
                case .empty: counts.empty += 1
                case .qrOnly: counts.qrOnly += 1
                case .error: counts.recognitionErrors += 1
                }
            }
        }
        return counts
    }

    private func probeText(_ record: Record, selection: Bool, counts: inout Counts) {
        let text = record.original
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { counts.noText += 1; return }
        // Reject unbounded parser input and forged internal marker references.
        guard text.utf8.count <= 65_536, !text.contains("⟦MD:") else { counts.unsafeText += 1; return }
        counts.counted += 1
        if TrialSourceUnits.count(text) > TrialPricing.maximumSourceUnits { counts.overTrialLimit += 1 }
        if selection {
            let prepared = SelectionFormatPipeline.prepare(text)
            counts.prepared += 1
            if prepared.displayOriginal != text { counts.invariantFailures += 1 }
        }
        let target = record.target.flatMap(TargetLanguage.init(rawValue:))
        if target == nil { counts.unknownTarget += 1 }
        // Schema 1 has no output. Exercise the validator's empty-candidate invariant
        // without inventing a historical response or contacting a model. The fallback
        // language is only for this language-independent negative control.
        counts.validatorChecks += 1
        if TranslationValidator.validate(input: text, output: "", target: target ?? .chinese) != [.emptyOutput] {
            counts.invariantFailures += 1
        }
    }

    private func decodePNG(_ data: Data) -> NSImage? {
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 40_000_000,
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private enum Recognition { case ready, empty, qrOnly, error }

    private func recognize(_ image: NSImage) async -> Recognition {
        let codes = await ScreenshotQRCode.recognize(image: image)
        guard let masked = ScreenshotQRCode.textImage(image, excluding: codes),
              let prepared = try? await ScreenshotDeskew.prepare(image: masked) else { return .error }
        let lines = ScreenshotTextLayout.deduplicatedLines(prepared.lines)
        if !codes.isEmpty && lines.isEmpty { return .qrOnly }
        switch await ScreenshotTablePipeline.makePlan(image: prepared.tableAnalysisImage ?? prepared.image, lines: lines) {
        case .empty: return .empty
        case .unrenderable: return .error
        case .ready(let result): return result.plan.sourceIsRepresentable ? .ready : .error
        }
    }

    func testTemporaryArchiveExercisesRealSelectionAndScreenshotPaths() async throws {
        let fm = FileManager.default
        // Foundation normalizes /private/var back to /var, which O_NOFOLLOW_ANY rejects.
        // Canonicalize only the trusted temporary parent, never an archive or its entries.
        let path = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func makeCase() throws -> URL {
            let folder = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
        func add(_ folder: URL, text: String, screenshot: Bool, category: String) throws -> URL {
            let key = try XCTUnwrap(UUID(uuidString: folder.lastPathComponent))
            let record = Record(schemaVersion: 1, caseID: key, id: UUID(),
                                surface: screenshot ? "screenshot_ocr_translate" : "selection_translate",
                                stage: screenshot ? "recognition" : "translation",
                                original: text, target: TargetLanguage.chinese.rawValue,
                                category: category, reason: "fixture", hasScreenshot: screenshot)
            let url = folder.appendingPathComponent(record.id.uuidString + ".json")
            try JSONEncoder().encode(record).write(to: url)
            return url
        }
        let selection = try makeCase()
        let json = try add(selection, text: "Review [changes](https://example.org).", screenshot: false, category: "network")
        _ = try add(selection, text: "⟦MD:link:0⟧", screenshot: false, category: "unknown")
        let image = NSImage(size: NSSize(width: 800, height: 240))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        ("Please restart the service." as NSString).draw(at: NSPoint(x: 45, y: 95),
            withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
        image.unlockFocus()
        let store = LocalFailureStore(root: root)
        let session = LocalFailureSession(store: store, image: image)
        session.recognition()
        session.original = "Please restart the service."
        session.translation(TranslationTimeoutError(), id: UUID(), surface: .screenshotOCRTranslate, target: .chinese)
        store.flush()
        let picture = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("screenshot.png") }.first { fm.fileExists(atPath: $0.path) })
        let missing = try makeCase()
        _ = try add(missing, text: "", screenshot: true, category: "ocr")
        let linked = try makeCase()
        _ = try add(linked, text: "", screenshot: true, category: "ocr")
        try fm.createSymbolicLink(at: linked.appendingPathComponent("screenshot.png"), withDestinationURL: picture)
        try fm.createSymbolicLink(at: selection.appendingPathComponent(UUID().uuidString + ".json"), withDestinationURL: json)
        try fm.createSymbolicLink(at: root.appendingPathComponent(UUID().uuidString), withDestinationURL: selection)
        try Data("{}".utf8).write(to: selection.appendingPathComponent(UUID().uuidString + ".json"))
        let counts = await replay(root)
        XCTAssertEqual(counts.cases, 4)
        XCTAssertEqual(counts.records, 6)
        XCTAssertEqual(counts.network, 2)
        XCTAssertEqual(counts.prepared, 1)
        XCTAssertEqual(counts.counted, 2)
        XCTAssertEqual(counts.validatorChecks, 2)
        XCTAssertEqual(counts.invariantFailures, 0)
        XCTAssertEqual(counts.images, 1)
        XCTAssertEqual(counts.ready, 1)
        XCTAssertEqual(counts.unavailable, 2)
        XCTAssertEqual(counts.invalid, 3)
        XCTAssertEqual(counts.noText, 3)
        XCTAssertEqual(counts.unsafeText, 1)
    }
}
#endif
