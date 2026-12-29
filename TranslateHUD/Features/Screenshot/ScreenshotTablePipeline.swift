import AppKit
import Vision

enum ScreenshotTablePipeline {
    struct Observation {
        let stage: String
        let lines: [OCRService.Line]
        var plain: ScreenshotPlainText.Observation? = nil
    }

    // Optional external OCR boundary for deterministic generated fixtures; all structure,
    // reconciliation and recovery remain the real pipeline. Default route is unchanged.
    static func makePlan(image: NSImage, lines: [OCRService.Line],
                         recognizeTableText: ((NSImage) async throws -> [OCRService.Line])? = nil,
                         observe: ((Observation) throws -> Void)? = nil) async -> ScreenshotAutoPlan.Outcome {
        try? observe?(Observation(stage: "makePlanInput", lines: lines))
        guard let imageData = OCRService.cgImage(from: image) else { return plainPlan(lines, rejected: false, observe: observe) }
        var cells = [CGRect]()
        let result = await assemble(image: image, imageData: imageData, lines: lines,
                                    recognizeTableText: recognizeTableText, observe: observe) { table in
            for row in table.cellRects { cells.append(contentsOf: row.compactMap { $0 }) }
        }
        return await ScreenshotFocusedOCR.verify(result, lines: lines, image: imageData, cells: cells)
    }

    private static func assemble(image: NSImage, imageData: CGImage, lines: [OCRService.Line],
                                 recognizeTableText: ((NSImage) async throws -> [OCRService.Line])?,
                                 observe: ((Observation) throws -> Void)?,
                                 onTable: (ScreenshotTable) -> Void) async -> ScreenshotAutoPlan.Outcome {
        if let columns = ScreenshotProseColumns.detect(lines, image: imageData),
           let paragraphs = await columns.paragraphs(image: imageData) {
            let plan = ScreenshotTranslationPlan(blocks: paragraphs.map {
                .text(runs: [.init(text: $0, isStrong: false)], heading: nil)
            })
            if !plan.sourceItems.isEmpty, plan.sourceIsRepresentable {
                try? observe?(Observation(stage: "proseColumns", lines: lines))
                return .ready(.init(plan: plan, notice: nil))
            }
        }
        if let region = ScreenshotReadingOrder.detect(lines, image: imageData) {
            let reading = await ScreenshotReadingOrder.verifyIdentifiers(region, image: imageData)
            let blocks = reading.paragraphs.map { paragraph in
                ScreenshotTranslationPlan.Block.text(runs: [.init(text: paragraph, isStrong: false)], heading: nil)
            }
            let plan = ScreenshotTranslationPlan(blocks: blocks, isCodeListing: reading.code)
            if !plan.sourceItems.isEmpty, plan.sourceIsRepresentable {
                try? observe?(Observation(stage: "regionReadingOrder", lines: lines))
                return .ready(.init(plan: plan, notice: reading.notice))
            }
        }
        let mayContainTable = await Task.detached(priority: .userInitiated) {
            ScreenshotTableRouting.mayContainTable(image: imageData, lines: lines)
        }.value
        try? observe?(Observation(stage: mayContainTable ? "tableRoute" : "plainRoute", lines: lines))
        guard mayContainTable else { return plainPlan(lines, rejected: false, observe: observe) }

        if #available(macOS 26.0, *), recognizeTableText == nil {
            return await documentPlan(image: image, imageData: imageData, lines: lines, observe: observe, onTable: onTable) {
                try await OCRService.recognizeDocuments(cgImage: imageData)
            }
        }
        let tableLines: [OCRService.Line]
        do {
            if let recognizeTableText { tableLines = try await recognizeTableText(image) }
            else { tableLines = try await OCRService.recognizeTableText(image: image) }
        } catch {
            return plainPlan(lines, rejected: true, observe: observe)
        }
        return await legacyPlan(image: image, imageData: imageData,
                                lines: ScreenshotTextLayout.deduplicatedLines(tableLines), plainLines: lines, observe: observe, onTable: onTable)
    }

    @available(macOS 26.0, *)
    static func documentPlan(image: NSImage, imageData: CGImage, lines: [OCRService.Line],
                             observe: ((Observation) throws -> Void)? = nil,
                             onTable: (ScreenshotTable) -> Void = { _ in },
                             recognize: () async throws -> [DocumentObservation]) async -> ScreenshotAutoPlan.Outcome {
        do {
            // Only table candidates reach this point. Both analyses use the same
            // immutable frame and independent Vision requests. Keep plain fallback
            // independent of the outcome of the supplementary OCR.
            async let tableText = OCRService.recognizeTableText(cgImage: imageData)
            let documents = try await recognize()
            guard documents.contains(where: { !$0.document.tables.isEmpty }) else {
                let rules = await Task.detached(priority: .userInitiated) {
                    ScreenshotTableRecognizer.recoveryRules(image: imageData, lines: lines)
                }.value
                if var candidate = ScreenshotTableRecognizer.ruledTable(lines: lines, rules: rules) {
                    // Prefer the same OCR mode as other tables only when the inferred
                    // structure agrees and no numeric content has changed cells.
                    if let tableLines = try? await tableText,
                       let refined = ScreenshotTableRecognizer.ruledTable(
                           lines: ScreenshotTextLayout.deduplicatedLines(tableLines), rules: rules),
                       candidate.rows.map(\.count) == refined.rows.map(\.count),
                       candidate.spans == refined.spans,
                       zip(candidate.nonEmptyCells, refined.nonEmptyCells).allSatisfy({ a, b in
                           a.filter(\.isNumber) == b.filter(\.isNumber) && abs(a.count - b.count) <= 1
                       }) {
                        candidate = refined
                    }
                    let plan = ScreenshotTranslationPlan(blocks: [.table(rows: candidate.rows, spans: candidate.spans)])
                    if plan.sourceIsRepresentable {
                        try? observe?(Observation(stage: "ruledTableRecovery", lines: lines))
                        return .ready(.init(plan: plan, notice: "部分表格需要手动核对，请以截图为准。"))
                    }
                }
                let recovered = await Task.detached(priority: .userInitiated) {
                    ScreenshotTableRecognizer.closedGridTable(image: imageData, lines: lines)
                }.value
                if let recovered {
                    let grid = await ScreenshotStructuredCell.verify(recovered, image: imageData)
                    let plan = ScreenshotTranslationPlan(blocks: [.table(rows: grid.rows, spans: grid.spans)])
                    if plan.sourceIsRepresentable {
                        onTable(grid)
                        try? observe?(Observation(stage: "closedGridRecovery", lines: lines))
                        return .ready(.init(plan: plan, notice: "部分表格需要手动核对，请以截图为准。"))
                    }
                }
                return plainPlan(lines, rejected: false, observe: observe)
            }
            let tableLines = ScreenshotTextLayout.deduplicatedLines(try await tableText)
            try? observe?(Observation(stage: "documentTableOCR", lines: tableLines))
            let recognized = documents.map { ScreenshotVisionTable.tables(from: $0.document) }
            let rawRegions = documents.flatMap { $0.document.tables.map { $0.boundingRegion.boundingBox.cgRect } }
            var tables = ScreenshotVisionTable.uniqueTables(recognized.flatMap(\.tables))
            let recovered = await ScreenshotRegionRecovery.findCandidates(image: imageData, lines: tableLines,
                rawRegions: rawRegions, existing: tables)
            tables = ScreenshotVisionTable.uniqueTables(tables + recovered)
            return await visionPlan(image: image, imageData: imageData, lines: tableLines, plainLines: lines, tables: tables,
                                    rejected: recognized.contains { $0.rejected }, observe: observe, onTable: onTable)
        } catch {
            AppLog.info("表格识别不可用，使用普通文字识别结果")
            return plainPlan(lines, rejected: false, observe: observe)
        }
    }

    static func legacyPlan(image: NSImage, imageData: CGImage,
                           lines: [OCRService.Line], plainLines: [OCRService.Line],
                           observe: ((Observation) throws -> Void)? = nil,
                           onTable: (ScreenshotTable) -> Void = { _ in }) async -> ScreenshotAutoPlan.Outcome {
        try? observe?(Observation(stage: "legacyTableOCR", lines: lines))
        let fallback = await Task.detached(priority: .userInitiated) {
            ScreenshotTableRecognizer.assessFallback(from: imageData, lines: lines)
        }.value
        let candidates = fallback.tables
        var rejected = !fallback.rejected.isEmpty

        var splitIndices: Set<Int> = []
        for table in candidates {
            if case .needsWords(let indices) = ScreenshotTableReconciler.reconcile(table, lines: lines) {
                splitIndices.formUnion(indices)
            }
        }
        let words = await readWords(for: splitIndices, in: lines, image: image)

        var mapped: [ScreenshotTableReconciler.MappedTable] = []
        for candidate in candidates {
            var ready: (table: ScreenshotTable, consumed: Set<Int>, needsTextReview: Bool)?
            switch ScreenshotTableReconciler.reconcile(candidate, lines: lines, words: words) {
            case .ready(let table, let indices):
                ready = (table, indices, false)
            case .needsCellChecks(let table, let indices, let conflicts):
                let cells = conflicts.prefix(8).map(\.cell)
                let focused = await OCRService.tableCellReadings(image: image, table: table, cells: cells)
                let checked = ScreenshotTableReconciler.resolveConflicts(table, conflicts: conflicts, focused: focused)
                ready = (checked.table, indices, checked.needsTextReview)
            case .needsWords:
                rejected = true
            case .uncertain:
                rejected = true
            }
            if let (table, indices, needsTextReview) = ready {
                let recovered = await OCRService.recoverEmptyCells(image: image, table: table)
                mapped.append(.init(table: recovered.table, consumed: indices,
                                    needsTextReview: needsTextReview || recovered.needsTextReview))
            }
        }
        let unique = ScreenshotTableReconciler.dropOverlaps(mapped)
        rejected = rejected || unique.dropped
        let safeTables = unique.tables.map(\.table)
        let consumed = safeTables.reduce(into: Set<Int>()) {
            $0.formUnion(ScreenshotVisionTable.consumedLines(plainLines, by: $1))
        }
        guard !safeTables.isEmpty else { return plainPlan(plainLines, rejected: rejected, observe: observe) }
        safeTables.forEach(onTable)
        let needsTextReview = unique.tables.contains { $0.needsTextReview }
        try? observe?(Observation(stage: "reconciledAssemblyInput_nestedNormalizationNotObserved", lines: plainLines))
        return ScreenshotAutoPlan.makeReconciled(lines: plainLines, tables: safeTables, consumed: consumed,
                                                 hasRejectedTable: rejected, needsTextReview: needsTextReview)
    }

    private static func visionPlan(image: NSImage, imageData: CGImage, lines: [OCRService.Line], plainLines: [OCRService.Line], tables: [ScreenshotTable],
                                   rejected: Bool, observe: ((Observation) throws -> Void)? = nil,
                                   onTable: (ScreenshotTable) -> Void) async -> ScreenshotAutoPlan.Outcome {
        let usable = tables.filter { !$0.nonEmptyCells.isEmpty }
        let matches = usable.map { ScreenshotTableReconciler.reconcile($0, lines: lines) }
        let splitIndices = matches.reduce(into: Set<Int>()) { indices, match in
            if case .needsWords(let values) = match { indices.formUnion(values) }
        }
        let words = await readWords(for: splitIndices, in: lines, image: image)

        var mapped: [ScreenshotTable] = []
        var consumed: Set<Int> = []
        var needsTextReview = false
        let rejected = rejected || usable.count != tables.count
        for (table, match) in zip(usable, matches) {
            var result = match
            if case .needsWords(let indices) = match {
                let tableWords = words.filter { indices.contains($0.key) }
                result = ScreenshotTableReconciler.reconcile(table, lines: lines, words: tableWords)
            }
            let chosen: ScreenshotTable
            switch result {
            case .ready(let improved, _):
                chosen = improved
            case .needsCellChecks(let improved, _, let conflicts):
                let cells = conflicts.prefix(8).map(\.cell)
                let focused = await OCRService.tableCellReadings(image: image, table: improved, cells: cells)
                let resolved = ScreenshotTableReconciler.resolveConflicts(improved, conflicts: conflicts, focused: focused)
                chosen = resolved.table
                needsTextReview = needsTextReview || resolved.needsTextReview
            case .needsWords, .uncertain:
                chosen = table
                needsTextReview = true
            }
            // Confirm physical ownership before probing empty cells. Covered
            // positions of an already verified span are not missing text.
            let partition = ScreenshotTableRecognizer.recoverVerticalSpans(chosen, image: imageData, lines: plainLines)
            let recovered = await OCRService.recoverEmptyCells(image: image, table: partition)
            let merged = ScreenshotVisionTable.mergeRecovered(recovered.table, into: partition)
            let footer = ScreenshotTableRecognizer.recoverRuledFooter(merged.table, image: imageData, lines: plainLines)
            mapped.append(footer)
            needsTextReview = needsTextReview || recovered.needsTextReview || merged.needsTextReview
            consumed.formUnion(ScreenshotVisionTable.consumedLines(plainLines, by: table))
        }
        guard !mapped.isEmpty else { return plainPlan(plainLines, rejected: rejected, observe: observe) }
        mapped = ScreenshotHanCellReview.verify(mapped, lines: plainLines, image: imageData)
        mapped.forEach(onTable)
        try? observe?(Observation(stage: "reconciledAssemblyInput_nestedNormalizationNotObserved", lines: plainLines))
        return ScreenshotAutoPlan.makeReconciled(lines: plainLines, tables: mapped, consumed: consumed,
                                                 hasRejectedTable: rejected, needsTextReview: needsTextReview)
    }

    private static func readWords(for indices: Set<Int>, in lines: [OCRService.Line],
                                  image: NSImage) async -> [Int: [OCRService.Line]] {
        let ordered = indices.sorted()
        let boxes = await OCRService.tableWordBoxes(image: image, matching: ordered.map { lines[$0] })
        var words: [Int: [OCRService.Line]] = [:]
        for (index, value) in zip(ordered, boxes) { words[index] = value }
        return words
    }

    private static func plainPlan(_ lines: [OCRService.Line], rejected: Bool, observe: ((Observation) throws -> Void)? = nil) -> ScreenshotAutoPlan.Outcome {
        let sink: ((ScreenshotPlainText.Observation) throws -> Void)? = observe == nil ? nil : { value in
            try? observe?(Observation(stage: "actualPlainNormalization", lines: lines, plain: value))
        }
        let plan = ScreenshotPlainText.plan(from: lines, observe: sink)
        if plan.sourceItems.isEmpty { return .empty }
        if plan.sourceIsRepresentable {
            return .ready(.init(plan: plan, notice: rejected ? "部分表格需要手动核对，请以截图为准。" : nil))
        }
        return .unrenderable
    }
}
