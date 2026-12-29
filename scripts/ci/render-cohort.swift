// Render a frozen local source; no OCR or model output is used to create the reference.
import AppKit
import CryptoKit
import ImageIO

struct Draft: Decodable {
    var id, source, layout: String
    var left, right: [String]
    var rows: [[String]]
}
struct Input: Decodable { var version, purpose: String; var cases: [Draft] }
let fm = FileManager.default
let output = URL(fileURLWithPath: fm.currentDirectoryPath)
guard CommandLine.arguments.count == 2, try fm.contentsOfDirectory(atPath: output.path).isEmpty else {
    throw CocoaError(.fileWriteFileExists)
}
let raw = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let spec = try JSONDecoder().decode(Input.self, from: raw)
let held = spec.purpose == "blind"
let ink = NSColor(calibratedWhite: 0.1, alpha: 1)
var entries: [[String:Any]] = []
guard ["development","blind"].contains(spec.purpose), !spec.cases.isEmpty else {
    throw CocoaError(.fileReadCorruptFile)
}
for (offset, draft) in spec.cases.enumerated() {
    let i = offset + 1, table = !draft.rows.isEmpty, double = !draft.right.isEmpty
    let cols = table ? draft.rows[0].count : (double ? 2 : 1)
    let width = table ? 1050 : (double ? 1240 : 896)
    let padding = 34, gutter = 62, rowH = 62
    let columnW = (width - 2 * padding - (cols - 1) * gutter) / cols
    let face = NSFont(name: (table || i % 2 == 0) ? "Helvetica Neue" : "Georgia", size: 23)!
    let attrs: [NSAttributedString.Key:Any] = [.font:face, .foregroundColor:ink]
    let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    var items = [(String,NSRect)]()
    var height = 0
    if table {
        guard cols >= 2, cols <= 5, draft.rows.count >= 3, draft.rows.allSatisfy({$0.count==cols}),
              draft.left.isEmpty, !double else { throw CocoaError(.fileReadCorruptFile) }
        height = 2 * padding + rowH * draft.rows.count
        let cw = (width - 2 * padding) / cols
        for (r,row) in draft.rows.enumerated() {
            for (c,cell) in row.enumerated() {
                let rect = NSRect(x: padding + cw*c + 14, y: padding + rowH*r + 15, width: cw-28, height: rowH-20)
                guard (cell as NSString).size(withAttributes: attrs).width < rect.width else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                items.append((cell,rect))
            }
        }
    } else {
        guard !draft.left.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        for (col,paragraphs) in [draft.left, draft.right].enumerated() {
            var y = padding
            for p in paragraphs {
                let bounds = (p as NSString).boundingRect(with: NSSize(width: columnW, height: 3000),
                                                          options:options, attributes:attrs)
                let h = Int(ceil(bounds.height))+6
                items.append((p,NSRect(x:padding+col*(columnW+gutter),y:y,width:columnW,height:h)))
                y += h + 24
            }
            height = max(height, y + 12)
        }
    }
    guard height > 0, height <= 2400, let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:width,
        pixelsHigh:height, bitsPerSample:8, samplesPerPixel:4, hasAlpha:true, isPlanar:false,
        colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
        let context = NSGraphicsContext(bitmapImageRep:bitmap) else { throw CocoaError(.fileReadCorruptFile) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.white.setFill()
    NSRect(x:0,y:0,width:width,height:height).fill()
    if table {
        let cw = (width - 2 * padding) / cols
        NSColor(calibratedWhite: i % 2 == 0 ? 0.73 : 0.45, alpha:1).setFill()
        for col in 0...cols {
            NSRect(x:padding+cw*col,y:padding,width:2,height:rowH*draft.rows.count+2).fill()
        }
        for r in 0...draft.rows.count {
            NSRect(x:padding,y:padding+r*rowH,width:cw*cols+2,height:2).fill()
        }
    }
    for (s,box) in items {
        var rect = box
        rect.origin.y = CGFloat(height)-box.maxY
        (s as NSString).draw(with:rect, options:options, attributes:attrs)
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let image = bitmap.representation(using:.png,properties:[:]) else { throw CocoaError(.fileWriteUnknown) }
    let file = String(format:"sample-%03d.png", i)
    try image.write(to:output.appendingPathComponent(file),options:.withoutOverwriting)
    entries.append(["index":i,"key":draft.id,"source":draft.source,"layout":draft.layout,
        "file":file,"sha256":SHA256.hash(data:image).map{String(format:"%02x",$0)}.joined(),
        "columns":cols,"columnBreak":draft.left.count,"group":table ? "table":"text",
        "tier":double ? "P1":"P0","holdout":held,"rows":draft.rows,"paragraphs":draft.left+draft.right])
}
let manifest: [String:Any] = ["datasetId":spec.version,"purpose":spec.purpose,
    "sourceSHA256":SHA256.hash(data:raw).map{String(format:"%02x",$0)}.joined(),"cases":entries]
try JSONSerialization.data(withJSONObject:manifest,options:[.sortedKeys]).write(to:output.appendingPathComponent("manifest.json"))
