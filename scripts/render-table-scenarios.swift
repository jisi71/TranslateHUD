import AppKit

// Reproducible layout tests, not recovered photos. Inputs are defined before OCR.
// Each row has one value per physical cell. A single value spans the page.
struct Grid {
    let widths: [Int]
    let rows: [[String]]
    var width: Int { widths.reduce(0, +) }
}

func draw(_ filename: String, _ tables: [Grid], title: String = "", fontSize: Int = 26,
          rowHeight: Int = 72, rule: Int = 0x55748d, header: Int = 0xe6eff6,
          thickness: Int = 2, stripes: Bool = false) throws {
    let target = URL(fileURLWithPath: filename)
    let pageWidth = tables.map(\.width).max()! + 84
    let top = title.isEmpty ? 38 : 120
    let height = top + tables.map { $0.rows.count * rowHeight }.reduce(0, +) + (tables.count - 1) * 156 + 38
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pageWidth, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
    func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> NSRect {
        NSRect(x: x, y: height - y - h, width: w, height: h)
    }
    func fill(_ frame: NSRect, _ rgb: Int) {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1).setFill()
        frame.fill()
    }
    func label(_ value: String, _ frame: NSRect, _ size: Int, _ bold: Bool) {
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(size), weight: bold ? .semibold : .regular),
            .foregroundColor: NSColor.black,
        ]
        let text = value as NSString
        let extent = text.size(withAttributes: attr)
        precondition(extent.width + 6 < frame.width && extent.height < frame.height, value)
        text.draw(at: NSPoint(x: (frame.midX - extent.width / 2).rounded(),
                              y: (frame.midY - extent.height / 2).rounded()), withAttributes: attr)
    }
    fill(rect(0, 0, pageWidth, height), 0xffffff)
    if !title.isEmpty { label(title, rect(0, 12, pageWidth, 89), 40, true) }
    var y = top
    for table in tables {
        let left = (pageWidth - table.width) / 2
        fill(rect(left, y, table.width + thickness, table.rows.count * rowHeight + thickness), rule)
        for (r, row) in table.rows.enumerated() {
            let widths = row.count == 1 ? [table.width] : table.widths
            precondition(row.count == widths.count)
            var x = left
            for (w, text) in zip(widths, row) {
                let cell = rect(x + thickness, y + thickness, w - thickness, rowHeight - thickness)
                fill(cell, r == 0 ? header : (stripes && r.isMultiple(of: 2) ? 0xf3f6fa : 0xffffff))
                label(text, cell, row.count == 1 ? fontSize + 4 : fontSize, r == 0)
                x += w
            }
            y += rowHeight
        }
        y += 156
    }
    try bitmap.representation(using: .png, properties: [:])!.write(to: target, options: .withoutOverwriting)
}

let cloud = [
    ["云盘", "百度网盘", "腾讯微云", "115网盘", "icloud", "onedrive"],
    ["月费（元）", "27", "20", "58", "68", "40"],
    ["年费（元）", "269", "240", "500", "816", "400"],
    ["容量", "2T", "5T", "3T", "2T", "1T"],
    ["上传速度", "满速", "150k/s", "满速", "满速", "满速"],
    ["下载速度", "50kb/s", "400k/s", "50kb/s", "满速", "满速"],
    ["上传单个文件大小", "4G", "不限制", "5G", "不限制", "不限制"],
    ["单价", "0.05", "0.05", "0.16", "0.39", "0.46"]
]
let widths = [290, 215, 215, 215, 215, 215]
try draw("multi/01.png", [Grid(widths: widths, rows: cloud),
                          Grid(widths: widths, rows: [["五大主流云盘横评对比"]] + cloud)], title: "PPT数据图表")
try draw("multi/02.png", [Grid(widths: [240, 300, 350, 250], rows: [
    ["班型", "上课日期", "上课时间", "上课地点"],
    ["一年级", "7月8日", "上午 8:00", "教室101"],
    ["三年级", "7月9日", "上午 9:00", "教室102"],
    ["五年级", "7月12日", "下午 2:00", "教室103"],
    ["初一", "7月15日", "下午 3:00", "教室104"],
    ["初三", "7月16日", "下午 4:00", "教室105"]])], title: "暑期课程安排", stripes: true)
try draw("multi/03.png", [Grid(widths: [215, 165, 240, 170, 170, 185, 245], rows: [
    ["项目名称", "进度", "招生方式", "计划", "实际", "状态", "改进方式"],
    ["影视编剧", "65%", "线上直播", "210人", "260人", "完成", "继续采用"],
    ["影视摄影", "75%", "视频推广", "320人", "365人", "完成", "增加场次"],
    ["影视剪辑", "40%", "线上推广", "190人", "180人", "未完成", "优化渠道"],
    ["动画制作", "60%", "电话预约", "326人", "398人", "未完成", "加强跟进"]]),
    Grid(widths: [275, 310, 370, 385], rows: [
    ["项目", "方式", "招生人数", "审核意见"],
    ["影视编剧", "线上直播", "210人 / 260人", "继续采用"],
    ["影视摄影", "视频推广", "320人 / 365人", "增加场次"],
    ["影视剪辑", "线上推广", "190人 / 180人", "优化渠道"],
    ["动画制作", "电话预约", "326人 / 398人", "加强跟进"]])], rowHeight: 84, rule: 0x3a7db8)
try draw("multi/04.png", [Grid(widths: [270, 310, 270, 245, 315], rows: [
    ["项目", "成果", "预算", "满意度", "展望"],
    ["智能物流", "效率提升", "按期完成", "92%", "拓展城市"],
    ["市场推广", "覆盖新渠道", "预算内", "85%", ""],
    ["客户服务", "响应提速", "节约成本", "95%", "优化流程"]]),
    Grid(widths: [560, 270, 270, 270], rows: [
    ["调查问题", "综合评分", "好评量", "投诉量"],
    ["产品包装设计", "9.78", "367", "9"],
    ["发货及时", "7.82", "256", "11"],
    ["产品功能", "8.62", "409", "8"],
    ["产品质量", "9.45", "344", "5"],
    ["售后服务", "8.74", "289", "7"]])], stripes: true)

let quote = Grid(widths: [115, 350, 120, 190, 210, 400], rows: [
    ["橱柜吊柜改造报价单"],
    ["序号", "收费项目名称", "单位", "建议价", "调整价", "备注"],
    ["22", "吊柜层板开孔", "个", "50", "60.0", "检查吊柜安装位置"],
    ["23", "吊柜单元重构", "套", "200", "240.0", "确认设备尺寸"],
    ["24", "吊柜结构修整", "套", "150", "180.0", "调整层板和竖板"],
    ["25", "吊柜装饰封板", "套", "100", "120.0", "不含材料费"],
    ["26", "吊柜单元拆装", "套", "50", "60.0", "拆装后复位"],
    ["27", "木质吊柜门改造", "块", "100", "120.0", "切割及安装"],
    ["28", "金属吊柜门改造", "块", "150", "180.0", "需要另购门板"],
    ["29", "吊柜门铰链移位", "个", "10", "12.0", "移位后复核"]])
for (style, font, height, ink, line, stripes) in [
    ("compact", 20, 47, 0xc86a2d, 2, false), ("large", 31, 96, 0xd46620, 3, false),
    ("thin", 25, 70, 0xab5629, 1, false), ("light", 25, 70, 0xefab77, 2, false),
    ("striped", 25, 70, 0xd47842, 2, true)
] {
    try draw("variants/\(style).png", [quote], fontSize: font, rowHeight: height,
             rule: ink, header: 0xffdfbf, thickness: line, stripes: stripes)
}
