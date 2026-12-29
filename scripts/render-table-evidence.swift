import AppKit
import CryptoKit

// Run in a new directory. The renderer and the reference share the literal
// table specification. Neither depends on a recognizer or a translation result.
struct Span: Encodable {
    let row, column, rowCount: Int
    let columnCount = 1
    init(_ r: Int, _ c: Int, _ count: Int) { row = r; column = c; rowCount = count }
}

struct Sample: Encodable {
    let index: Int
    let file, sha256, group, design: String
    let rows: [[String]]
    let spans: [Span]
    let widths: [Int]
    let fontSize, rowHeight, rule, fill, thickness: Int
    let holdout = true
}

struct Manifest: Encodable {
    let datasetId = "TranslateHUD-table-evidence-v1"
    let provenance = "程序生成的独立排版参考，未使用 OCR 输出，未经独立人工复核。相同版式浅深配对按图统计。"
    let inputCount: Int
    let cases: [Sample]
}

let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
guard try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty else {
    FileHandle.standardError.write(Data("输出目录必须为空，已有文件不覆盖。\n".utf8))
    exit(1)
}
var samples: [Sample] = []

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

func draw(_ group: String, _ design: String, rows: [[String]], widths: [Int],
          spans: [Span] = [], font: Int, height: Int, rule: Int, fill: Int, thickness: Int) throws {
    let index = samples.count + 1
    let filename = String(format: "grid-%02d.png", index)
    let margin = 26
    let w = 2 * margin + widths.reduce(0, +) + thickness
    let h = 2 * margin + rows.count * height + thickness
    precondition(rows.allSatisfy { $0.count == widths.count })
    var occupied = Set<Int>()
    for span in spans {
        precondition(span.rowCount > 1 && !rows[span.row][span.column].isEmpty)
        for r in span.row..<(span.row + span.rowCount) {
            precondition(occupied.insert(r * widths.count + span.column).inserted)
            precondition(r == span.row || rows[r][span.column].isEmpty)
        }
    }
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    color(rule).setFill()
    NSRect(x: margin, y: margin, width: w - margin * 2, height: h - margin * 2).fill()
    for (r, row) in rows.enumerated() {
        var x = margin + thickness
        for (c, value) in row.enumerated() {
            defer { x += widths[c] }
            let span = spans.first { $0.row == r && $0.column == c }
            if occupied.contains(r * row.count + c) && span == nil { continue }
            let depth = span?.rowCount ?? 1
            let frame = NSRect(x: x, y: h - margin - (r + depth) * height,
                               width: widths[c] - thickness, height: depth * height - thickness)
            color(r == 0 ? 0x315877 : fill).setFill()
            frame.fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: CGFloat(font), weight: r == 0 ? .semibold : .regular),
                .foregroundColor: r == 0 ? NSColor.white : color(0x19242e)
            ]
            let lines = value.components(separatedBy: "\n").map { $0 as NSString }
            let sizes = lines.map { $0.size(withAttributes: attrs) }
            let total = sizes.reduce(CGFloat.zero) { $0 + $1.height }
            precondition(total + 4 < frame.height && sizes.allSatisfy { $0.width + 8 < frame.width }, value)
            var y = frame.midY + total / 2
            for (line, size) in zip(lines, sizes) {
                y -= size.height
                line.draw(at: NSPoint(x: (frame.midX - size.width / 2).rounded(), y: y.rounded()),
                          withAttributes: attrs)
            }
        }
    }
    let bytes = bitmap.representation(using: .png, properties: [:])!
    try bytes.write(to: output.appendingPathComponent(filename), options: .withoutOverwriting)
    let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    samples.append(Sample(index: index, file: filename, sha256: hash, group: group, design: design,
                          rows: rows, spans: spans, widths: widths, fontSize: font, rowHeight: height,
                          rule: rule, fill: fill, thickness: thickness))
}

// In each pair only the rule ink changes. The first panel has repeated labels,
// the second combines different span lengths, the third has a merged value
// adjacent to genuinely blank but divided cells.
for (group, rule) in [("light", 0xffffff), ("dark", 0x53708a)] {
    try draw(group, "入库批次", rows: [
        ["批次", "质检员", "合格率", "物料名称", "件数"],
        ["春季", "沈桐", "96%", "玻璃瓶", "420"],
        ["", "", "", "收纳盒", "171"],
        ["", "", "", "密封袋", "206"],
        ["夏季", "姜青", "93%", "保温杯", "315"],
        ["", "", "", "水杯盖", "169"],
        ["", "", "", "吸水垫", "288"],
        ["秋季", "周贺", "97%", "置物架", "142"]
    ], widths: [150,174,180,236,150], spans: [Span(1,0,3), Span(1,1,3), Span(1,2,3),
        Span(4,0,3), Span(4,1,3), Span(4,2,3)], font: 22, height: 53, rule: rule, fill: 0xdbeaf4, thickness: 2)
    try draw(group, "设备巡视", rows: [
        ["楼区", "设备名称", "值班安排", "测点", "读数", "单位"],
        ["东楼", "循环泵", "白班", "回路一", "52.3", "升"],
        ["", "水位计", "", "回路二", "18.2", "米"],
        ["西楼", "电压表", "夜班", "支路一", "218", "伏"],
        ["", "电压表", "", "支路二", "223", "伏"],
        ["", "流量计", "", "回路三", "62.1", "升"],
        ["", "流量计", "", "回路四", "59.5", "升"],
        ["南楼", "功率计", "早班", "机房", "660", "瓦"]
    ], widths: [166,205,173,195,169,146], spans: [Span(1,0,2), Span(1,2,2),
        Span(3,0,4), Span(3,2,4)], font: 23, height: 56, rule: rule, fill: 0xf6e5d4, thickness: 1)
    try draw(group, "场地预订", rows: [
        ["区域", "时段", "座位数", "房间", "备注"],
        ["北馆", "上午", "", "画室", "已确认"],
        ["", "中午", "45", "排练室", ""],
        ["", "下午", "", "工作室", "待确认"],
        ["南馆", "上午", "86", "阅览室", "需布置"],
        ["", "中午", "", "茶室", ""],
        ["", "下午", "", "会议室", "已确认"]
    ], widths: [165,205,190,230,215], spans: [Span(1,0,3), Span(4,0,3), Span(4,2,3)],
        font: 24, height: 58, rule: rule, fill: 0xd8e9dc, thickness: 2)
}

// Disjoint blanks above and below centered text, including the most misleading
// pattern for any algorithm relying only on the presence of empty strings.
for (ink, paper, thickness) in [(0xffffff,0xf3e2ec,1), (0xffffff,0xdceaf9,3),
                                (0xe9f2fb,0xd1e3f6,2), (0x748391,0xf7f9fa,2)] {
    try draw("blank", "独立空格", rows: [
        ["编号", "取件日", "签收人", "件数", "票号"],
        ["301", "周一", "", "5", "8604"],
        ["302", "周二", "邓秋", "2", ""],
        ["303", "周三", "", "4", "8606"],
        ["304", "周四", "", "3", ""],
        ["305", "周五", "江岚", "8", "8608"],
        ["306", "周六", "", "6", ""]
    ], widths: [158,178,194,155,195], font: 21, height: 56, rule: ink, fill: paper, thickness: thickness)
}

// Each panel contains exact repeats as well as a one-character distinction
// that must be preserved. Reordering the fragments tests multi-line cells.
let pairs = [
    ("工单处理", "登记设备报修", "登记设备报销", "核对单据"),
    ("运输记录", "货物送达仓库", "货物送达仓房", "现场签收"),
    ("阅读安排", "查阅期末报告", "查阅期中报告", "整理笔记"),
    ("园区维护", "更新绿化方案", "更新绿化方针", "确认工期"),
    ("航线安排", "检查客船舱门", "检查客船舱面", "记录时间"),
    ("交接清单", "物资清点完毕", "物资盘点完毕", "留存副本")
]
for (i, spec) in pairs.enumerated() {
    let (name, a, b, c) = spec
    try draw("han", name, rows: [
        ["顺序", "班组", "工作内容", "编号", "验收结果"],
        ["第一项", "甲组", a + "\n" + c, "204", "已复核"],
        ["第二项", "乙组", c + "\n" + a, "305", "未复核"],
        ["第三项", "丙组", b + "\n" + c, "406", "未复核"],
        ["第四项", "丁组", c + "\n" + b, "507", "已复核"],
        ["第五项", "戊组", a + "\n" + c, "608", "未复核"]
    ], widths: [160,160,286,155,227], font: [16,18,20,23,25,21][i], height: 86,
        rule: i.isMultiple(of: 2) ? 0x436f82 : 0xffffff, fill: 0xe5edf2, thickness: 2)
}
precondition(samples.count == 16 && Set(samples.map(\.sha256)).count == samples.count)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(Manifest(inputCount: samples.count, cases: samples))
    .write(to: output.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
