import AppKit
import CoreText
import CryptoKit
import ImageIO

// Compile with swiftc and run from an empty output directory. All text,
// typography and split assignments are specified before any OCR is run.
struct Target: Encodable { let text, kind: String }
struct Sample: Encodable {
    let index: Int, file: String, sha256: String, group: String, tier: String, layout: String
    let holdout: Bool, columns: Int, width: Int, height: Int, font: String, size: Int
    let paragraphs: [String], visibleLines: [[String]], rows: [[String]], targets: [Target]
}
struct Corpus: Encodable {
    let datasetId = "TranslateHUD-focused-ocr-v1"
    let reference = "Synthetic documents and grids. Each literal target occurs exactly once per image. Text is in paragraph order, tables in row order. Control identifiers and ordinary words retain their original spelling."
    let cases: [Sample]
}
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outputs = (1...24).map { String(format: "FO-%02d.png", $0) } + ["manifest.json"]
guard outputs.allSatisfy({ !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
    throw CocoaError(.fileWriteFileExists)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ rgb: Int) -> CGColor {
    let components = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: components + [1])!
}
let development = Set([1, 2, 3, 4, 13, 14, 15, 16])
var cases = [Sample]()

func render(_ description: String, _ style: String, _ font: String, _ size: Int, _ targets: [String],
            text: [String] = [], grid: [[String]] = []) throws {
    let index = cases.count + 1, file = outputs[index - 1], table = !grid.isEmpty
    precondition(text.isEmpty != grid.isEmpty && targets.count == 4)
    let source = (text + grid.flatMap { $0 }).joined().filter { !$0.isWhitespace }
    let annotations = zip(targets, ["brand", "identifier", "abbreviation", "word"]).map { target, kind in
        let value = target.filter { !$0.isWhitespace }
        precondition(!value.isEmpty && source.components(separatedBy: value).count == 2, target)
        return Target(text: target, kind: kind)
    }
    let dark = style == "dark", quiet = style == "muted", edge = style == "edge"
    let paper = dark ? 0x182532 : 0xffffff
    let ink = dark ? 0xe3edf5 : (quiet ? 0x999fa7 : 0x263441)
    let accent = dark ? 0xc6ebe6 : 0x204c59
    let rule = dark ? 0x8397ae : 0x798c9d
    let margin = edge ? 4 : 20, pad = edge ? 5 : 15
    let bold = "HelveticaNeue-Bold"
    func line(_ string: String, _ face: String, _ points: Int, _ rgb: Int) -> CTLine {
        let f = CTFontCreateWithName(face as CFString, CGFloat(points), nil)
        return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): f,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(rgb),
        ]))
    }
    func width(_ text: String, heading: Bool = false) -> Int {
        let run = line(text, heading ? bold : font, size, ink)
        return Int(ceil(CTLineGetTypographicBounds(run, nil, nil, nil)))
    }
    let widths = (grid.first ?? []).indices.map { column -> Int in
        let maxLength = grid.enumerated().map { width($0.element[column], heading: $0.offset == 0) }.max()!
        return max(size * 8, maxLength + 2 * pad + 2)
    }
    let contentWidth = table ? widths.reduce(0, +) : 35 * size
    let w = margin * 2 + contentWidth + 2
    let rowHeight = size * 2 + 15, step = size + size / 3 + 2
    let lines: [[String]] = text.enumerated().map { n, paragraph in
        if n == 0 { return [paragraph] }
        var wrapped = [String](), current = ""
        for word in paragraph.components(separatedBy: " ") {
            let trial = current.isEmpty ? word : current + " " + word
            if !current.isEmpty && width(trial) > contentWidth {
                wrapped.append(current)
                current = word
            } else { current = trial }
        }
        return wrapped + [current]
    }
    let h = table ? grid.count * rowHeight + 2 + 2 * margin
        : 2 * margin + lines.flatMap { $0 }.count * step + text.count * size + 6
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    func fill(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ rgb: Int) {
        ctx.setFillColor(color(rgb))
        ctx.fill(CGRect(x: x, y: h - y - height, width: width, height: height))
    }
    func draw(_ text: String, _ x: Int, _ baseline: Int, _ maxWidth: Int, heading: Bool = false) {
        let run = line(text, heading ? bold : font, size + (heading && !table ? 6 : 0), heading ? accent : ink)
        precondition(CTLineGetTypographicBounds(run, nil, nil, nil) <= Double(maxWidth), text)
        ctx.textPosition = CGPoint(x: x, y: h - baseline)
        CTLineDraw(run, ctx)
    }
    fill(0, 0, w, h, paper)
    if table {
        fill(margin, margin, contentWidth, rowHeight, dark ? 0x233a4e : 0xe9f1f5)
        for (r, cells) in grid.enumerated() {
            let y = margin + r * rowHeight
            fill(margin, y, contentWidth, 2, rule)
            precondition(cells.count == widths.count)
            var x = margin
            for (c, value) in cells.enumerated() {
                fill(x, y, 2, rowHeight, rule)
                let shift = edge && c == widths.count - 1 ? widths[c] - width(value, heading: r == 0) - pad : pad + 2
                draw(value, x + shift, y + (rowHeight + size) / 2 - 1, widths[c] - shift, heading: r == 0)
                x += widths[c]
            }
            fill(x, y, 2, rowHeight, rule)
        }
        fill(margin, h - margin - 2, contentWidth + 2, 2, rule)
    } else {
        var top = margin
        for (p, group) in lines.enumerated() {
            for s in group {
                draw(s, margin, top + size + (p == 0 ? 6 : 0), contentWidth, heading: p == 0)
                top += step
            }
            top += size
        }
    }
    let path = root.appendingPathComponent(file)
    let dst = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dst))
    let digest = SHA256.hash(data: try Data(contentsOf: path)).map { String(format: "%02x", $0) }.joined()
    cases.append(Sample(index: index, file: file, sha256: digest, group: table ? "table" : "text",
                        tier: style == "clear" ? "P0" : "P1", layout: description + " / " + style,
                        holdout: !development.contains(index), columns: table ? 0 : 1, width: w, height: h,
                        font: font, size: size, paragraphs: text, visibleLines: lines, rows: grid, targets: annotations))
}

// Targets are in a fixed order: a catalog brand, an identifier that must not
// be auto-corrected, a technical abbreviation, and a normal English word.
try render("Release guide", "clear", "HelveticaNeue", 24, ["CircleCI", "REL101", "CLI", "build"], text: [
    "Publishing a release candidate",
    "CircleCI assigns a build number to each upload. Enter REL101 in the label field to keep this copy separate from nightly releases.",
    "The CLI prints a link to the release notes after the archive is ready."
])
try render("Storage documentation", "small", "ArialMT", 15, ["MinIO", "OBJ0I1", "API", "folder"], text: [
    "Migrating a test bucket",
    "A MinIO client can list the objects in a folder before moving them. The record marked OBJ0I1 belongs to the original collection.",
    "Compare the API response with the list of names in the export."
])
try render("Audio setup", "edge", "HelveticaNeue", 19, ["OneDrive", "IO10", "USB", "level"], text: [
    "OneDrive recording archive",
    "IO10 is the room label on the second floor. Connect the USB microphone and check the input level before recording.",
    "Only the final mix is copied to the shared directory."
])
try render("Lab notes", "muted", "HelveticaNeue", 18, ["OpenCV", "L01O", "ISO", "illusion"], text: [
    "Measuring contrast",
    "The OpenCV histogram reveals a faint band in sample L01O. Keep the ISO setting fixed when comparing the two exposures.",
    "A narrow white frame creates the illusion of a darker background."
])
try render("Workspace help", "clear", "Georgia", 21, ["IntelliJ IDEA", "IDX01", "JVM", "limit"], text: [
    "Indexing a large project",
    "When IntelliJ IDEA starts indexing, the JVM reserves memory for each open module. The workstation marked IDX01 has a lower limit.",
    "Exclude generated files before collecting the next measurement."
])
try render("Network guide", "dark", "HelveticaNeue", 19, ["OpenVPN", "Olive01", "DNS", "offline"], text: [
    "Local name resolution",
    "Select the OpenVPN profile for the test network. The DNS server resolves Olive01 only while the connection is active.",
    "Keep an offline copy of the device list for field work."
])
try render("Web reporting", "muted", "ArialMT", 16, ["LinkedIn", "LI001", "CSV", "clicks"], text: [
    "Campaign reporting",
    "Select the LinkedIn export for campaign LI001. The CSV includes impressions and clicks for the current month.",
    "Rows with no activity remain visible in the sidebar."
])
try render("Developer tools", "small", "HelveticaNeue", 14, ["LlamaIndex", "llm01", "LLM", "index"], text: [
    "Updating a document collection",
    "Send the LlamaIndex job to worker llm01. Each new record updates the index before the LLM reads the next question.",
    "The retrieval report includes the name of every matching source."
])
try render("Photo library", "edge", "ArialMT", 20, ["ImageOptim", "IMG1001", "PNG", "original"], text: [
    "ImageOptim export settings",
    "IMG1001 is a PNG file from the last session. Save the compressed copy beside the original to compare the edges.",
    "The preview uses the color profile of the display."
])
try render("Internal reference", "clear", "Menlo-Regular", 17, ["PyPI", "PyPl", "CI", "literal"], text: [
    "Package mirror labels",
    "The public source is PyPI. Our local folder is named PyPl with a lowercase final letter. Keep that literal spelling in the CI configuration.",
    "The display name does not change when a mirror is renamed."
])
try render("Mobile design notes", "muted", "HelveticaNeue", 21, ["SwiftUI", "UI0A", "GPU", "line"], text: [
    "Checking the weekly chart",
    "A SwiftUI view draws a thin line for each day. The GPU captures for panel UI0A show a short delay on the first frame.",
    "Select a smaller interval to inspect the individual points."
])
try render("Build trace", "dark", "Menlo-Regular", 16, ["OpenJDK", "O1I0", "JIT", "output"], text: [
    "Runtime trace notes",
    "OpenJDK started the JIT compiler during cycle O1I0. The output file contains a time stamp for every completed task.",
    "Two tasks may finish before the progress bar advances."
])
try render("Service directory", "clear", "HelveticaNeue", 22, ["OpenAI", "N001", "API", "Offline"], grid: [
    ["Provider", "Region", "Channel", "Status"],
    ["OpenAI", "N001", "API", "Online"],
    ["Local model", "N002", "Desktop", "Offline"],
    ["Research lab", "N003", "Console", "Pending"]
])
try render("Storage inventory", "edge", "ArialMT", 18, ["InfluxDB", "I0O1", "SSD", "Volume"], grid: [
    ["Engine", "Volume", "Medium", "Label"],
    ["InfluxDB", "180 GB", "SSD", "I0O1"],
    ["SQLite", "42 GB", "Disk", "I0O2"],
    ["PostgreSQL", "740 GB", "Array", "I0O3"]
])
try render("Desktop audit", "small", "HelveticaNeue", 14, ["LibreOffice", "LIC110", "PDF", "Install"], grid: [
    ["Application", "Reference", "Format", "Action"],
    ["LibreOffice", "LIC110", "PDF", "Install"],
    ["Preview", "LIC120", "TIFF", "Update"],
    ["TextEdit", "LIC130", "RTF", "Retain"]
])
try render("Camera catalog", "muted", "ArialMT", 17, ["Insta360", "C0I1", "HDR", "Indoor"], grid: [
    ["Camera", "Scene", "Mode", "Clip"],
    ["Insta360", "Indoor", "HDR", "C0I1"],
    ["Studio lens", "Outdoor", "Night", "C0I2"],
    ["Phone", "Stage", "Manual", "C0I3"]
])
try render("Project archive", "dark", "HelveticaNeue", 20, ["OneNote", "BOOK01", "OCR", "Outline"], grid: [
    ["Source", "Notebook", "Operation", "Result"],
    ["OneNote", "BOOK01", "OCR", "Outline"],
    ["Pages", "BOOK02", "Review", "Notes"],
    ["Bear", "BOOK03", "Publish", "Article"]
])
try render("Team glossary", "clear", "Menlo-Regular", 18, ["Intel", "lntel", "CPU", "Internal"], grid: [
    ["Field", "Literal value", "Scope"],
    ["Manufacturer", "Intel", "Public"],
    ["Internal alias", "lntel", "Archive only"],
    ["Category", "CPU", "All exports"]
])
try render("Compiler schedule", "edge", "HelveticaNeue", 16, ["PlatformIO", "P1O0", "IDE", "Upload"], grid: [
    ["Tool", "Profile", "Interface", "Task"],
    ["PlatformIO", "P1O0", "IDE", "Upload"],
    ["Make", "P1O1", "Shell", "Build"],
    ["Runner", "P1O2", "Panel", "Verify"]
])
try render("Routing list", "small", "ArialMT", 13, ["NGINX", "NODE0", "HTTP", "Local"], grid: [
    ["Endpoint", "Host", "Protocol", "Route"],
    ["NGINX", "NODE0", "HTTP", "Local"],
    ["Worker", "NODE1", "TCP", "Remote"],
    ["Resolver", "NODE2", "UDP", "Backup"]
])
try render("Workshop devices", "muted", "HelveticaNeue", 17, ["NVIDIA", "GPU01", "HDMI", "Display"], grid: [
    ["Maker", "Device", "Output", "Location"],
    ["NVIDIA", "GPU01", "HDMI", "Display wall"],
    ["Dell", "PC02", "VGA", "Studio"],
    ["Acer", "PC03", "DVI", "Lobby"]
])
try render("Map references", "edge", "Georgia", 20, ["OpenStreetMap", "OSM10", "GPS", "Island"], grid: [
    ["Source", "Tile", "Area", "Method"],
    ["OpenStreetMap", "OSM10", "Island", "GPS"],
    ["Survey", "T11", "Valley", "Drone"],
    ["Archive", "T12", "Coast", "Scan"]
])
try render("Data transfer", "clear", "HelveticaNeue", 23, ["DigitalOcean", "D010", "JSON", "Objects"], grid: [
    ["Destination", "Batch", "Type", "Contents"],
    ["DigitalOcean", "D010", "JSON", "Objects"],
    ["Local disk", "D011", "TXT", "Labels"],
    ["Mirror", "D012", "XML", "Records"]
])
try render("Field deployment", "dark", "Menlo-Regular", 16, ["OpenBSD", "0penBSD", "OS", "Origin"], grid: [
    ["Image", "OS", "Origin", "State"],
    ["Rack B", "OpenBSD", "Main", "Live"],
    ["Rack C", "NetBSD", "Remote", "Idle"],
    ["0penBSD", "Linux", "Local", "Draft"]
])
precondition(cases.count == 24 && Set(cases.map(\.sha256)).count == cases.count)
let json = JSONEncoder()
json.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
try json.encode(Corpus(cases: cases)).write(to: root.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
