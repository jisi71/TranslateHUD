import AppKit
import CoreText
import CryptoKit
import ImageIO

// Run from an empty output directory. These fixed, synthetic local documents
// have independent paragraph and cell truth. They never enter the real 94.
// Fixed-scale, deterministic, local text fixture generator. Uses point positions
// in a y-down space internally; only Core Text's baseline is y-up.
// --confirm produces the independent confirmation lot in a different folder.
guard CommandLine.arguments.count == 1 || Array(CommandLine.arguments.dropFirst()) == ["--confirm"] else {
    throw CocoaError(.fileReadInvalidFileName)
}
let confirmation = CommandLine.arguments.count == 2
let pattern = confirmation ? "CF-%02d.png" : "EX-%02d.png"
struct Rect: Codable { let x, y, w, h: Int }
struct Sample: Codable {
    let index: Int, file: String, sha256: String, group: String, tier: String, layout: String
    let paragraphs: [String], columns: Int, holdout: Bool, width: Int, height: Int
    let boxes: [Rect], columnBreak: Int?, rows: [[String]], visibleLines: [[String]], spanTitle: Bool
}
struct Corpus: Encodable {
    let datasetId = confirmation ? "TranslateHUD-layout-confirm-v1" : "TranslateHUD-layout-extra-v1"
    let reference =
        "Original controlled fixtures. Paragraphs include headings, in reading order. columnBreak counts items before column two including a shared heading. Glyph runs and boxes use natural typesetting. The chart has no separate labels. Table cell truth is in rows. Dehyphenation targets join discretionary breaks but keep lexical hyphens."
    let cases: [Sample]
}
var samples = [Sample]()
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outputs = (1...(confirmation ? 10 : 20)).map { String(format: pattern, $0) } + ["manifest.json"]
guard outputs.allSatisfy({ !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
    throw CocoaError(.fileWriteFileExists)
}
let canvasH = 2600
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ value: Int) -> CGColor {
    CGColor(
        colorSpace: cs,
        components: [
            CGFloat((value >> 16) & 255) / 255, CGFloat((value >> 8) & 255) / 255, CGFloat(value & 255) / 255, 1,
        ])!
}
func textLine(_ s: String, _ face: String, _ size: Int, _ ink: Int) -> CTLine {
    let font = CTFontCreateWithName(face as CFString, CGFloat(size), nil)
    let string = NSAttributedString(
        string: s,
        attributes: [
            .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color(ink),
        ])
    return CTLineCreateWithAttributedString(string)
}
func lineLength(_ t: CTLine) -> Int { Int(ceil(CTLineGetTypographicBounds(t, nil, nil, nil))) }
struct Page {
    let index: Int, w: Int, paper: Int, ink: Int, accent: Int
    let ctx: CGContext
    var texts = [String](), boxes = [Rect](), runs = [[String]]()
    init(_ idx: Int, _ width: Int, _ shade: Int) {
        index = idx
        w = width
        paper = [0xffffff, 0xfbf9f4, 0x20242b, 0xf6f8fb][shade]
        ink = shade == 2 ? 0xecf0f7 : 0x171a20
        accent = shade == 2 ? 0xa1d5cd : 0x234c64
        ctx = CGContext(
            data: nil, width: w, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(color(paper))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: canvasH))
    }
    func fill(_ x: Int, _ y: Int, _ width: Int, _ h: Int, _ c: Int) {
        ctx.setFillColor(color(c))
        ctx.fill(CGRect(x: x, y: canvasH - y - h, width: width, height: h))
    }
    func draw(_ s: String, _ face: String, _ size: Int, _ x: Int, _ y: Int, _ c: Int, maxW: Int) {
        let t = textLine(s, face, size, c)
        precondition(x >= 0 && y + size <= canvasH && lineLength(t) <= maxW && x + maxW <= w, "overflow: \(index) \(s)")
        ctx.textPosition = CGPoint(x: x, y: canvasH - y - size)
        CTLineDraw(t, ctx)
    }
    func chart(_ x: Int, _ y: Int, _ width: Int) -> Int {
        let h = 168
        let bar = width / 16
        for (i, r) in [35, 54, 42, 80, 95, 112, 145, 133].enumerated() {
            fill(x + (2 * i + 1) * bar, y + h - r, bar, r, i < 4 ? 0x9cbbc5 : 0x376777)
        }
        fill(x + 4, y + h, width - 8, 2, accent)
        return y + h + 19
    }
    mutating func paragraph(
        _ raw: String, x: Int, y: Int, width: Int, face: String, size: Int, gap: Int, indent: Int, leading: Int
    ) -> Int {
        let title = raw.first == "#"
        let caption = raw.first == "@"
        let item = raw.first == "*"
        let txt = title || caption || item ? String(raw.dropFirst()) : raw
        let n = title ? size + 5 : (caption ? size - 1 : size)
        let f = title ? (face == "Georgia" ? "Georgia-Bold" : "HelveticaNeue-Bold") : face
        let inkColor = title || caption ? accent : ink
        let start = title || caption || item ? 0 : indent
        var ys = y
        var lines = [String]()
        var widest = 0
        let explicit = txt.contains("|")
        let chunks = explicit ? txt.components(separatedBy: "|") : [txt]
        for chunk in chunks {
            let hasHan = chunk.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) }
            let words = hasHan ? chunk.map(String.init) : chunk.components(separatedBy: " ")
            var current = ""
            func offset() -> Int { lines.isEmpty ? start : (item ? 25 : 0) }
            func emit() {
                let l = lineLength(textLine(current, f, n, inkColor))
                draw(current, f, n, x + offset(), ys, inkColor, maxW: width - offset())
                widest = max(widest, l + offset())
                lines.append(current)
                current = ""
                ys += n + leading
            }
            for word in words {
                let value = current + (current.isEmpty || hasHan ? "" : " ") + word
                if !current.isEmpty && lineLength(textLine(value, f, n, inkColor)) > width - offset() {
                    emit()
                    current = word
                } else {
                    current = value
                }
            }
            if !current.isEmpty { emit() }
        }
        boxes.append(.init(x: x, y: y, w: widest, h: ys - y))
        runs.append(lines)
        texts.append(txt.replacingOccurrences(of: "-|", with: "").replacingOccurrences(of: "|", with: " "))
        return ys + (title ? 10 : gap)
    }
    func save(
        _ desc: String, _ tier: String, _ h: Int, _ cols: Int, _ held: Bool, _ br: Int? = nil, _ shared: Bool = false,
        _ rows: [[String]] = []
    ) throws {
        precondition(h < canvasH && index == samples.count + 1)
        let file = String(format: pattern, index)
        let im = ctx.makeImage()!.cropping(to: CGRect(x: 0, y: 0, width: w, height: h))!
        let url = root.appendingPathComponent(file)
        let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, im, nil)
        precondition(CGImageDestinationFinalize(dst))
        let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        samples.append(
            Sample(
                index: index, file: file, sha256: hash, group: rows.isEmpty ? "text" : "table", tier: tier,
                layout: desc, paragraphs: texts, columns: cols, holdout: held, width: w, height: h, boxes: boxes,
                columnBreak: br, rows: rows, visibleLines: runs, spanTitle: shared))
        print(index, desc, w, h, "lines", runs.map { $0.count }, "holdout", held)
    }
}
func page(
    _ i: Int, _ desc: String, _ left: [String], _ right: [String] = [], tier: String = "P1", width: Int = 550,
    gutter: Int = 52, second: Int? = nil, font: String = "Georgia", size: Int = 23, gap: Int = 19, leading: Int = 8,
    indent: Int = 0, shift: Int = 0, shade: Int = 0, headline: String? = nil, chart: Bool = false, holdout: Bool = true
) throws {
    let margin = 32
    let total = width + (right.isEmpty ? 0 : gutter + (second ?? width))
    var p = Page(i, total + 2 * margin, shade)
    var top = 22
    if let head = headline {
        top =
            p.paragraph(
                "#" + head, x: margin, y: top, width: total, face: font, size: size + 5, gap: gap, indent: 0,
                leading: leading) + 12
    }
    var y = top
    if chart { y = p.chart(margin, y, width) }
    for t in left {
        y = p.paragraph(
            t, x: margin, y: y, width: width, face: font, size: size, gap: gap, indent: indent, leading: leading)
    }
    let br = p.texts.count
    var yr = top + shift
    for t in right {
        yr = p.paragraph(
            t, x: margin + width + gutter, y: yr, width: second ?? width, face: font, size: size, gap: gap,
            indent: indent, leading: leading)
    }
    try p.save(desc, tier, max(y, yr) + 18, right.isEmpty ? 1 : 2, holdout, right.isEmpty ? nil : br, headline != nil)
}
if !confirmation {
    try page(
        1, "英文手册短标题与多段",
        [
            "#Retaining local drafts",
            "The editor stores an unsent draft in a separate file. Closing the window does not remove that file.",
            "When the same project opens again, the editor compares the saved revision with the current one. If both changed, it offers a side by side view before applying edits.",
            "A successful save clears the temporary copy.",
        ], tier: "P0", width: 816, font: "HelveticaNeue", size: 23, gap: 24, holdout: false)
    try page(
        2, "中文缩进与紧邻段落",
        [
            "#备份的恢复顺序",
            "首先核对文件的生成日期，再查看上次同步时保存的版本。两份记录的编号应该一致。",
            "如果归档中缺少某一页，先保留现有文件，等其他设备完成同步后再检查。系统会将新增的修改显示在最前面。",
            "恢复结束后，列表按照原来的顺序排列。",
        ], tier: "P0", width: 741, font: "PingFangSC-Regular", size: 25, gap: 9, leading: 12, indent: 48, holdout: false
    )
    try page(
        3, "英文双栏分节标题",
        [
            "#Reliable checkpoints",
            "The recorder commits a checkpoint after each complete block. A marker stores the last position that can be read without any further work.",
            "Readers ignore an incomplete block at the end of the file. This keeps a partial write from changing earlier measurements.",
        ],
        [
            "#Recovering a session",
            "A recovery pass starts at the newest valid marker. Only the blocks after that point require another scan.",
            "Each recovered block keeps its original timestamp. The report lists skipped intervals so that missing data remains visible.",
        ], holdout: false)
    try page(
        4, "图注与右栏正文",
        [
            "@Figure 6. Jobs completed in eight intervals. The darker bars show the second run.",
            "Across both runs, the client used the same page size and the same order of operations.",
        ],
        [
            "The second run reused prepared records from the first pass. That change reduced the time spent rebuilding the local index.",
            "All measurements include the cost of loading pages, copying results and closing handles. Initial setup was measured separately.",
        ], width: 485, gutter: 44, second: 640, font: "HelveticaNeue", size: 22, shift: 13, shade: 1, chart: true,
        holdout: false)
    try page(
        5, "左右不等宽与首行缩进",
        [
            "A request enters the queue after an initial check. The worker reads the oldest accepted request first.",
            "Whenever a task stops early, its record remains available for inspection.",
        ],
        [
            "The local coordinator compares the latest result with the expected count before it releases a batch. If a row arrived late, the coordinator keeps the previous snapshot in place.",
            "Each output record contains a source position and a stable identifier. Rows with identical text still have different positions.",
        ], width: 420, gutter: 39, second: 682, size: 22, gap: 9, indent: 33, shift: 12, holdout: false)
    try page(
        6, "宽标题跨双栏",
        [
            "A small buffer receives the next group of frames while the decoder processes the current group. Both operations may overlap without sharing a write position.",
            "A slow device can fill the buffer before the next batch is ready.",
        ],
        [
            "The scheduler limits the number of pending frames during playback. The limit prevents a long pause from consuming all available memory.",
            "Only complete frames appear in the preview.",
        ], width: 530, gutter: 54, font: "HelveticaNeue", size: 22,
        headline: "How a bounded frame buffer keeps playback responsive", holdout: false)
    try page(
        7, "深色技术文档与段间距",
        [
            "#Inspecting event order",
            "Sort the records by capture time before comparing them. The network may deliver an older record after the next one has already arrived.",
            "Time values use a common clock. A separate sequence number breaks ties when two records share the same timestamp.",
            "#Missing records",
            "A gap in the sequence appears as a shaded interval in the chart.",
        ], tier: "P0", width: 795, font: "HelveticaNeue", size: 22, gap: 23, shade: 2)
    try page(
        8, "中文单栏带标题与数字",
        [
            "#地图切片的预览方式",
            "预览窗口每次加载四个相邻区域。放大地图时，客户端先显示已有图片，再补上细节更清楚的版本。",
            "离线下载的区域保留最近三次更新。每次切换版本都会记录日期和覆盖范围。",
            "如果两幅图的边缘不能对齐，系统会在对应的位置显示一条细线，便于逐段检查。",
        ], tier: "P0", width: 734, font: "PingFangSC-Regular", size: 26, gap: 25, leading: 11, shade: 3)
    try page(
        9, "中英混排的单栏技术说明",
        [
            "#字符编码与导出",
            "默认导出格式采用 UTF-8 编码，便于在不同设备之间交换文本。字段名称保留原有的大小写。",
            "Exporting only the visible rows keeps the current sort order. Each selected row appears once in the result.",
            "再次读取 CSV 文件时，预览区域会显示前十行，以便确认列名和单位。",
        ], tier: "P0", width: 812, font: "PingFangSC-Regular", size: 23, gap: 24, leading: 11)
    try page(
        10, "单栏编号操作清单",
        [
            "#Review a pending change",
            "*1. Compare the proposed title with the existing title and check the revision date.",
            "*2. Open the preview and confirm that the last paragraph remains visible.",
            "*3. Select the intended destination before saving the new revision.",
            "*4. Verify that the index now shows the current revision.",
        ], tier: "P0", width: 702, font: "HelveticaNeue", size: 23, gap: 16)
    try page(
        11, "断词与词内连字符双栏",
        [
            "#Portable records",
            "The archive keeps the original docu-|ment together with a list of related files. A read-only view displays the contents in the expected order.",
            "The manifest includes a short descrip-|tion of each attached item.",
        ],
        [
            "#Record boundaries",
            "Every completed block has an indepen-|dent marker so that a viewer can skip past an item without reading it.",
            "A built-in index groups the records by category. The same record can appear under several headings.",
        ], width: 514, gutter: 47, size: 23, shade: 1)
    try page(
        12, "双栏长文与不同首行高度",
        [
            "#Observing slow transactions",
            "A trace begins when the dispatcher accepts a transaction. Its first event records the time spent waiting for a worker.",
            "Events from several workers can appear within a single trace. Each event keeps the identifier of its parent operation.",
            "Completed traces move to a compact history.",
        ],
        [
            "The viewer displays related events on adjacent tracks. Moving the pointer over a track reveals the original time range and the duration of the operation.",
            "A separate summary counts the number of active workers during each interval. Short bursts remain visible even on a wide chart.",
        ], width: 610, gutter: 58, font: "HelveticaNeue", size: 24, gap: 25, shift: 48)
    try page(
        13, "中文技术文章双栏",
        [
            "#图层缓存",
            "缩放时先读取最近使用的图层，随后再更新需要重新绘制的区域。每个图层独立记录当前比例和位置。",
            "缓存被清空后，画布仍保留上一次显示的图像，直到新的内容准备完成。",
        ],
        [
            "#局部重绘",
            "移动一条曲线只会影响周围的像素。渲染器据此标出发生变化的区域，减少重复绘制。",
            "调整文字大小时，还要计算行间距和段落高度，避免覆盖紧邻的图形。",
        ], width: 475, gutter: 46, font: "PingFangSC-Regular", size: 24, gap: 14, leading: 12, indent: 48)
    try page(
        14, "窄栏距与多个标题",
        [
            "#Source selection",
            "A reader can attach one label to several passages from the same document. Each passage retains its page number.",
            "#Link updates",
            "When a section moves, the reader searches nearby pages for the original heading.",
        ],
        [
            "#Result ordering",
            "The search panel groups matches by document before sorting each group by page number.",
            "#Saved searches",
            "Each saved query keeps its previous filters and the last selected result.",
        ], width: 482, gutter: 29, font: "Georgia", size: 22, gap: 16, leading: 8)
    try page(
        15, "幅宽不等的双栏长标题",
        [
            "#Scheduling background work on a shared device",
            "A mobile client pauses large transfers when the connection changes. Small messages can continue using the remaining capacity.",
            "The pending list stays on the device until the connection recovers.",
        ],
        [
            "#Battery limits",
            "The scheduler groups nearby requests to avoid waking the device repeatedly.",
            "An explicit refresh still runs immediately, even when background work is paused.",
        ], width: 595, gutter: 58, second: 421, font: "HelveticaNeue", size: 22, shade: 3)
    try page(
        16, "图表说明与实验结论双栏",
        [
            "@Figure 8. Cache entries reused during successive visits. Four visits used a fresh profile and four used an existing profile."
        ],
        [
            "#Repeat visits",
            "A returning reader usually requests the same small set of pages. The cache can prepare those pages before the first request completes.",
            "The experiment held the page order fixed to separate cache reuse from changes in navigation.",
        ], width: 503, gutter: 60, second: 555, size: 22, chart: true)

    func table(
        _ i: Int, _ desc: String, _ headers: [String], _ data: [[String]], _ widths: [Int], _ kind: Int, _ held: Bool
    ) throws {
        let rows = [headers] + data
        let w = widths.reduce(0, +) + 50
        let high = 59
        let height = rows.count * high + 48
        let p = Page(i, w, 0)
        p.fill(25, 24, w - 50, high, 0xe6eef4)
        for (j, row) in rows.enumerated() {
            var x = 25
            let y = j * high + 24
            if kind == 2 && j > 0 && j % 2 == 0 { p.fill(25, y, w - 50, high, 0xf3f5f7) }
            for (n, cell) in row.enumerated() {
                if kind == 0 { p.fill(x, y, 2, high, 0x7b8a94) }
                p.draw(
                    cell, j == 0 ? "HelveticaNeue-Bold" : "HelveticaNeue", 22, x + 18, y + 15,
                    j == 0 ? p.accent : p.ink, maxW: widths[n] - 32)
                x += widths[n]
            }
            if kind == 0 { p.fill(x, y, 2, high, 0x7b8a94) }
            if kind == 0 || j == 1 { p.fill(25, y, w - 50, 2, 0x7b8a94) }
        }
        p.fill(25, height - 24, w - 50, 2, 0x7b8a94)
        try p.save(desc, kind == 0 ? "P0" : "P1", height, 0, held, nil, false, rows)
    }
    try table(
        17, "序号与量值规整表格", ["Row", "Device", "Sample rate", "Queue depth"],
        [
            ["1", "Sensor A", "200 Hz", "16"], ["2", "Sensor B", "250 Hz", "32"], ["3", "Sensor C", "100 Hz", "12"],
            ["4", "Sensor D", "800 Hz", "48"], ["5", "Sensor E", "500 Hz", "24"],
        ], [110, 255, 213, 217], 0, false)
    try table(
        18, "两列带长文本边框表格", ["Component", "Expected condition"],
        [
            ["Screen recorder", "The latest frame remains available."],
            ["Local reader", "All documents open in order."], ["Archive builder", "Every entry has a revision tag."],
            ["Search index", "New pages appear in the results."],
            ["Metric viewer", "The summary matches the raw count."],
        ], [287, 554], 0, true)
    try table(
        19, "双列无竖线说明表", ["Observed behavior", "Possible explanation"],
        [
            ["The preview is empty.", "The last page has no content."],
            ["A row is missing.", "A saved filter hides archived data."],
            ["Two labels overlap.", "Both layers use the same offset."],
            ["The graph ends early.", "The final event has no timestamp."],
            ["The result appears twice.", "Two sources refer to one item."],
        ], [458, 498], 1, true)
    try table(
        20, "三列底纹与无竖线数值表", ["Service region", "Completed requests", "Median time"],
        [
            ["North office", "184", "41 ms"], ["East campus", "237", "33 ms"], ["West warehouse", "118", "49 ms"],
            ["South campus", "295", "28 ms"], ["Central library", "146", "38 ms"],
        ], [308, 279, 226], 2, true)
} else {
    func spread(
        _ desc: String, _ left: [String], _ right: [String], _ widths: [Int], _ gap: Int, _ plotHeight: Int, _ top: Int,
        _ shade: Int = 0, _ face: String = "Georgia", _ sub: Int = 21, _ body: Int = 24
    ) throws {
        let width = widths[0] + widths[1] + gap + 68
        var page = Page(samples.count + 1, width, shade)
        let ctx = page.ctx
        let x = 34
        let dark = shade == 2
        func coord(_ u: Double, _ v: Double) -> CGPoint {
            CGPoint(x: Double(x) + u * Double(widths[0]), y: Double(canvasH - 26) - v * Double(plotHeight))
        }
        let colorA = dark ? 0x6de7e7 : 0x1b6985
        let colorB = dark ? 0xfabd68 : 0xce8341
        func line(_ a: Double, _ b: Double, _ u: Double, _ v: Double, _ rgb: Int, _ thick: Double) {
            ctx.setStrokeColor(color(rgb))
            ctx.setLineWidth(thick)
            ctx.move(to: coord(a, b))
            ctx.addLine(to: coord(u, v))
            ctx.strokePath()
        }
        func dot(_ u: Double, _ v: Double, _ rgb: Int, _ size: CGFloat) {
            let p = coord(u, v)
            ctx.setFillColor(color(rgb))
            ctx.fillEllipse(in: CGRect(x: p.x - size, y: p.y - size, width: 2 * size, height: 2 * size))
        }
        if samples.count == 1 {
            for t in [0.27, 0.71] {
                line(0.16, 0.48, 0.48, t, page.ink, 2)
                line(0.48, t, 0.83, t - 0.16, page.ink, 2)
                line(0.48, t, 0.83, t + 0.16, page.ink, 2)
                dot(0.48, t, colorB, 13)
                dot(0.83, t - 0.16, colorA, 11)
                dot(0.83, t + 0.16, colorA, 11)
            }
            dot(0.16, 0.48, page.accent, 18)
        } else if samples.count == 3 {
            for j in 0..<5 {
                let k = Double(j)
                for n in 0..<4 {
                    let v = Double(n)
                    let a = coord(0.09 + 0.17 * k, 0.15 + 0.21 * v)
                    let b = coord(0.09 + 0.17 * k + 0.156, 0.15 + 0.21 * v + 0.178)
                    ctx.setFillColor(
                        color([0x1b6575, 0x598d97, 0xb7d8cf, 0xdec69e, 0xdb8456][(j * j + n + n * j) % 5]))
                    ctx.fill(CGRect(x: a.x, y: b.y, width: b.x - a.x, height: a.y - b.y))
                }
            }
        } else {
            for v in [0.12, 0.38, 0.64, 0.90] { line(0.04, v, 0.97, v, dark ? 0x4a5861 : 0xbac9cf, 1) }
            line(0.04, 0.06, 0.04, 0.9, page.accent, 2)
            line(0.04, 0.9, 0.97, 0.9, page.accent, 2)
            let seq: [[Double]] =
                samples.isEmpty
                ? [[0.78, 0.69, 0.57, 0.49, 0.30, 0.28, 0.24], [0.72, 0.62, 0.52, 0.56, 0.43, 0.31, 0.29]]
                : [[0.66, 0.42, 0.53, 0.33, 0.14, 0.23, 0.17], [0.82, 0.73, 0.66, 0.49, 0.31, 0.38, 0.22]]
            for (index, ys) in seq.enumerated() {
                let ink = index == 0 ? colorA : colorB
                for (k, y) in ys.enumerated() {
                    let x = 0.09 + 0.14 * Double(k)
                    if samples.count != 4 && k > 0 { line(x - 0.14, ys[k - 1], x, y, ink, 3) }
                    dot(x, y, ink, samples.count == 4 ? 6 : 4)
                }
            }
        }
        var y = 26 + plotHeight + 16
        for t in left {
            y = page.paragraph(t, x: x, y: y, width: widths[0], face: face, size: sub, gap: 13, indent: 0, leading: 7)
        }
        let split = page.texts.count
        var yr = top
        for t in right {
            yr = page.paragraph(
                t, x: x + widths[0] + gap, y: yr, width: widths[1], face: face, size: body, gap: 19, indent: 0,
                leading: 8)
        }
        try page.save(desc, "P1", max(y, yr) + 14, 2, true, split)
    }
    try spread(
        "折线图与短图注",
        [
            "@Fig. 2. Lamp output during the first seven minutes."
        ],
        [
            "#Lighting conditions",
            "The lamp takes several minutes to reach its normal output. Both trials used the same lens and the same distance between the source and the test card.",
            "We recorded the brightest part of each frame and checked its position against the center of the card.",
            "A brief dip in the second trial appeared after the shutter closed. No additional calibration was necessary.",
        ], [326, 670], 57, 187, 21, 0, "Georgia", 22, 22)
    try spread(
        "树形图与分支解释",
        [
            "@Diagram 4. Each branch separates the incoming stream into two paths. Only the outer nodes retain a complete copy of the original signal."
        ],
        [
            "The upper branch carries the most recent signal. The lower branch adds a delay of one frame.",
            "Observers may compare the two paths without interrupting the stream.",
        ], [378, 634], 43, 163, 69, 1, "HelveticaNeue", 21, 25)
    try spread(
        "深色双序列图注",
        [
            "@Figure 9. Energy received at the two sensors after sunset."
        ],
        [
            "#Field notes",
            "The southern sensor sits below the roof line. It records a smaller value whenever the roof casts a shadow over its surface.",
            "Both sensors report a brief rise near the end of the observation period. High clouds passed over the site at that time.",
        ], [432, 572], 60, 146, 32, 2, "HelveticaNeue", 22, 23)
    try spread(
        "热力图与双段图注",
        [
            "@Fig. 7. Tile density across the inspection area.",
            "Warm cells contain more samples than cool cells.",
        ],
        [
            "#Sampling coverage",
            "Each tile receives one value for every point inside its boundary. The color scale depends on the number of points in the complete survey.",
            "We repeated the survey after the first rainfall. The new positions follow the same grid, allowing direct comparison between the two visits.",
        ], [347, 589], 37, 195, 19, 0, "TimesNewRomanPSMT", 22, 25)
    try spread(
        "散点图与长短段落",
        [
            "@Panel B. Individual measurements from two test sites. Each dot represents an isolated reading."
        ],
        [
            "The flat site shows a gradual increase in air temperature throughout the morning. A second instrument on the slope records a wider range of values.",
            "The readings converge by midday.",
            "To estimate the spread at each location, we removed the daily average and grouped the remaining observations by hour. We retained all samples taken indoors in a separate file.",
        ], [336, 690], 46, 216, 45, 3, "Georgia", 21, 23)
    try page(
        6, "英文双栏论文摘要片段",
        [
            "We examined the effect of wheel size on a small ground vehicle. The route crossed a smooth surface before reaching a section of loose gravel.",
            "The motor ran at a constant speed during each lap. A fixed camera recorded the orientation of the front axle.",
        ],
        [
            "The wider wheels reduced the variation in speed on gravel. We observed little difference between the two wheel sets on the smooth portion of the route.",
            "Future trials will include a gradual incline and a longer turning section.",
        ], width: 516, gutter: 34, font: "TimesNewRomanPSMT", size: 26, gap: 10, leading: 9, indent: 29, shift: 7,
        shade: 1)
    try page(
        7, "跨栏标题与研究分节",
        [
            "#1. Observation sites",
            "We selected three sites with similar wall materials. One faced a small courtyard and the others faced a public square.",
            "#2. Recording",
            "The team measured surface temperature every ten minutes during daylight.",
        ],
        [
            "#3. Surface cooling",
            "The walls surrounding the courtyard cooled earlier than the exposed walls. The difference was visible on all three days.",
            "The contrast was strongest shortly before sunset.",
        ], width: 538, gutter: 45, second: 499, font: "Georgia", size: 22, gap: 23, leading: 8, indent: 13,
        headline: "Daytime heat retention in compact urban blocks")
    try page(
        8, "中文说明书单栏多段",
        [
            "#放大镜的焦距调节",
            "将镜头移到刻度尺上方，慢慢转动调节环。清晰的刻度线出现在视野中央后，先记下调节环的位置。",
            "更换样本时保持灯光方向不变，必要时可以移动底板。",
            "视野边缘出现阴影通常与镜头倾斜有关。重新调整镜架高度，再比较两次读数的差别。",
        ], tier: "P0", width: 647, font: "PingFangSC-Regular", size: 24, gap: 18, leading: 10, indent: 24, shade: 1)
    func control(_ idx: Int, _ desc: String, _ data: [[String]], _ widths: [Int], _ ruled: Bool) throws {
        let w = widths.reduce(0, +) + 60
        let p = Page(idx, w, 0)
        let lineHeight = ruled ? 48 : 57
        let h = data.count * lineHeight + 60
        for (j, row) in data.enumerated() {
            let y = 25 + j * lineHeight
            if j == 0 { p.fill(30, y, w - 60, lineHeight, 0xe6ebe9) }
            if ruled || j == 0 || j == 1 { p.fill(30, y, w - 60, 2, 0x819494) }
            var x = 30
            for (k, t) in row.enumerated() {
                p.draw(
                    t, j == 0 ? "HelveticaNeue-Bold" : "HelveticaNeue", 21, x + 12, y + (lineHeight - 26) / 2,
                    j == 0 ? p.accent : p.ink, maxW: widths[k] - 24)
                x += widths[k]
            }
        }
        p.fill(30, h - 35, w - 60, 2, 0x819494)
        try p.save(desc, "P1", h, 0, true, nil, false, data)
    }
    try control(
        9, "窄间隔双列长句表",
        [
            ["Sample condition", "Observed response"],
            ["A narrow band of light hits the lens.", "The image contains a sharp edge."],
            ["The diaphragm is partly closed.", "The edges of the frame become darker."],
            ["A thin film covers the glass.", "The bright spot becomes a faint ring."],
            ["The lens moves toward the target.", "The central markings appear larger."],
        ], [396, 430], false)
    try control(
        10, "三列横线分组说明表",
        [
            ["Stage", "Station", "Action"],
            ["1", "Ground floor", "Collect the sample container."],
            ["2", "East entrance", "Check the container label."],
            ["3", "Main hall", "Measure the empty mass."],
            ["4", "Upper deck", "Add the reference material."],
            ["5", "North exit", "Return the sealed container."],
            ["6", "Lab bench", "Record the final mass."],
        ], [108, 230, 396], true)
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
try encoder.encode(Corpus(cases: samples)).write(to: root.appendingPathComponent("manifest.json"), options: .atomic)
