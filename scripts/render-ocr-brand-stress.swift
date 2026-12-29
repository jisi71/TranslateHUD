import AppKit
import CoreText
import CryptoKit
import ImageIO

// Run in an empty directory. All samples are held out and use original copy.
// A near-spelling in a folder, alias or model number deliberately differs from the brand.
struct Target: Codable { let text, kind: String }
struct Sample: Encodable {
    let index: Int, file: String, sha256: String, layout: String
    let group = "text", tier = "P1", columns = 1, holdout = true
    let width: Int, height: Int, font: String, size: Int
    let paragraphs: [String], visibleLines: [[String]], targets: [Target]
    let rows = [[String]]()
}
struct Corpus: Encodable {
    let datasetId = "TranslateHUD-brand-stress-v1"
    let reference = "Controlled brand stress set. Keep literal identifiers, paths and quoted tokens as printed. Target spellings occur once per screenshot, including case and digits."
    let cases: [Sample]
}
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let names = (1...12).map { String(format: "BS-%02d.png", $0) }
guard (names + ["manifest.json"]).allSatisfy({ !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
    throw CocoaError(.fileWriteFileExists)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ rgb: Int) -> CGColor {
    let values = [16, 8, 0].map { CGFloat(rgb >> $0 & 255) / 255 }
    return CGColor(colorSpace: space, components: values + [1])!
}
var cases = [Sample]()
func page(_ theme: String, _ font: String, _ size: Int, _ margin: Int,
          _ targets: [String], _ title: String, _ body: String, _ detail: String) throws {
    let index = cases.count + 1, file = names[index - 1]
    let text = [title, body, detail]
    let truth = text.joined().filter { !$0.isWhitespace }
    precondition(targets.count == 4)
    let annotations = zip(targets, ["brand", "identifier", "abbreviation", "word"]).map { token, kind in
        let value = token.filter { !$0.isWhitespace }
        precondition(!value.isEmpty && truth.components(separatedBy: value).count == 2, token)
        return Target(text: token, kind: kind)
    }
    let dark = theme == "dark", quiet = theme == "muted"
    let ink = dark ? 0xe4e8ef : (quiet ? 0x858b92 : 0x283749)
    let accent = dark ? 0xbed6ff : (quiet ? 0x666f77 : 0x182536)
    let paper = dark ? 0x202833 : 0xffffff
    let width = size * 34
    func line(_ string: String, _ part: Int) -> CTLine {
        let face = part == 0 && font == "Georgia" ? "Georgia-Bold" : font
        let f = CTFontCreateWithName(face as CFString, CGFloat(size + (part == 0 ? 7 : 0)), nil)
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): f,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(part == 0 ? accent : ink),
        ])
        return CTLineCreateWithAttributedString(attributed)
    }
    func fits(_ string: String, _ p: Int) -> Bool {
        CTLineGetTypographicBounds(line(string, p), nil, nil, nil) <= Double(width)
    }
    let visible = text.enumerated().map { n, raw -> [String] in
        var result = [String](), current = ""
        for token in raw.components(separatedBy: " ") {
            let candidate = current.isEmpty ? token : current + " " + token
            if !current.isEmpty && !fits(candidate, n) {
                result.append(current)
                current = token
            } else { current = candidate }
        }
        result.append(current)
        return result
    }
    let step = size + size / 2, gap = size + 3
    let w = width + 2 * margin, h = visible.flatMap { $0 }.count * step + gap * 2 + 2 * margin + 12
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(color(paper))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    var y = margin + size + 7
    for (p, paragraph) in visible.enumerated() {
        for row in paragraph {
            precondition(fits(row, p) && y + size / 3 <= h)
            ctx.textPosition = CGPoint(x: margin, y: h - y)
            CTLineDraw(line(row, p), ctx)
            y += step
        }
        if p == 0 {
            ctx.setFillColor(color(dark ? 0x476080 : 0xdde4e9))
            ctx.fill(CGRect(x: margin, y: h - y + size - 2, width: width, height: 1))
        }
        y += gap
    }
    let path = root.appendingPathComponent(file)
    let dst = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dst))
    let hash = SHA256.hash(data: try Data(contentsOf: path)).map { String(format: "%02x", $0) }.joined()
    let layout = theme + (margin <= 6 ? " / narrow margin" : "") + (title.contains(targets[0]) ? " / heading" : " / inline")
    cases.append(Sample(index: index, file: file, sha256: hash, layout: layout,
                        width: w, height: h, font: font, size: size,
                        paragraphs: text, visibleLines: visible, targets: annotations))
}

try page("light", "HelveticaNeue", 20, 5, ["ComfyUI", "ComfyUl", "RAM", "workspace"],
         "ComfyUI workflow presets",
         "The workspace opens with the last saved arrangement. Reduce the preview size if the RAM indicator stays amber.",
         "The shared preset has the alias `ComfyUl` in the catalog.")
try page("muted", "ArialMT", 16, 22, ["KopiaUI", "KopiaU1", "NAS", "snapshot"],
         "Selecting a repository",
         "Select KopiaUI in the launch menu. A snapshot from the NAS may take a moment to appear.",
         "Use /Volumes/KopiaU1/history for the mounted copy.")
try page("dark", "HelveticaNeue", 17, 6, ["Vertex AI", "VertexAl", "SDK", "session"],
         "Vertex AI client setup",
         "The SDK reads the project label when you start a job. Choose the training region from the session menu.",
         "For this workshop the account alias is VertexAl.")
try page("light", "Georgia", 18, 26, ["RsyncUI", "RsyncU1", "SSH", "target"],
         "Copying a directory",
         "In RsyncUI, open the task editor and check the SSH destination. The target should be visible in the file browser.",
         "Keep the path ~/Archive/RsyncU1 unchanged during migration.")
try page("muted", "HelveticaNeue", 15, 4, ["DJI", "DJ1", "JPEG", "Altitude"],
         "DJI flight logs",
         "Altitude is recorded relative to the launch site. Each JPEG includes the time of the exposure.",
         "The equipment label on the loan unit reads DJ1.")
try page("light", "ArialMT", 21, 24, ["MSI", "MS1", "BIOS", "profile"],
         "Cooling settings",
         "The MSI board uses a quiet fan profile for everyday tasks. The BIOS menu also shows the current speed.",
         "Select the saved configuration named `MS1` for this chassis.")
try page("dark", "Menlo-Regular", 16, 19, ["ILSpy", "lLSpy", "JRE", "Assembly"],
         "ILSpy navigation",
         "Assembly names appear in the left pane. The project notes also list the JRE version on the host.",
         "The sample directory is /Demo/lLSpy/assets.")
try page("light", "HelveticaNeue", 18, 5, ["Inkscape", "lnkscape", "SVG", "layer"],
         "Exporting a diagram",
         "Inkscape saves a separate SVG for each selected layer when the export is split by selection.",
         "The legacy folder name `lnkscape` starts with a lowercase letter.")
try page("muted", "ArialMT", 17, 22, ["MediaInfo", "Medialnfo", "FPS", "duration"],
         "MediaInfo report options",
         "Show the duration in seconds and the frame rate in FPS. Select the compact view for narrow panels.",
         "The import template uses Medialnfo as the old field name.")
try page("dark", "HelveticaNeue", 20, 18, ["Ollama", "0llama", "NLP", "cache"],
         "Local model settings",
         "Choose Ollama for the demonstration. The cache keeps a copy of each NLP model used during the session.",
         "Select ~/Models/0llama from the previous installation.")
try page("light", "Georgia", 19, 6, ["Okta", "0kta", "SSO", "account"],
         "Okta directory sync",
         "A paused account remains visible in the directory. The SSO status appears in the access summary.",
         "The directory code is `0kta` with a leading zero.")
try page("muted", "HelveticaNeue", 14, 18, ["OpenTelemetry", "0penTelemetry", "RPC", "collector"],
         "Tracing requests",
         "The OpenTelemetry exporter sends RPC timing data to the collector. A gray bar marks a missing sample.",
         "The archived service label was 0penTelemetry during the trial.")
precondition(cases.count == names.count && Set(cases.map(\.sha256)).count == cases.count)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
try encoder.encode(Corpus(cases: cases)).write(to: root.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
