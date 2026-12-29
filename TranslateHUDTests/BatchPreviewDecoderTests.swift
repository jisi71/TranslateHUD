import XCTest
@testable import TranslateHUD

final class BatchPreviewDecoderTests: XCTestCase {
    func testPreviewsCompleteObjectsBeforeTheEnvelopeCloses() {
        var decoder = BatchPreviewDecoder(count: 2, indexedPairs: false)
        XCTAssertTrue(decoder.append(#" { "res"#).isEmpty)
        XCTAssertTrue(decoder.append(#"ults" : [ {"t":"首行\n\"[},]\"\\尾","i":1"#).isEmpty)
        let first = decoder.append("},\n{")
        XCTAssertEqual(first.map(\.index), [1])
        XCTAssertEqual(first.first?.text, "首行\n\"[},]\"\\尾")
        let last = decoder.append(#""i":0,"t":"结束"} ] }"#)
        XCTAssertEqual(last.map(\.index), [0])
        XCTAssertEqual(last.first?.text, "结束")
        XCTAssertFalse(decoder.isInvalid)
    }

    func testEveryScalarBoundaryInIndexedPairsAndFallbackObjects() {
        for json in [#"{"results":[[1,"🛠\uD83D\uDE80"],[0,"e\u0301\\"]]}"#,
                     #"{"results":[{"i":1,"t":"🛠🚀"},{"i":0,"t":"é\\"}]}"#] {
            var decoder = BatchPreviewDecoder(count: 2, indexedPairs: true)
            let cells = json.unicodeScalars.flatMap { decoder.append(String($0)) }
            XCTAssertEqual(cells.map(\.index), [1, 0])
            XCTAssertEqual(cells.map(\.text), ["🛠🚀", "é\\"])
            XCTAssertFalse(decoder.isInvalid)
        }
    }

    func testAmbiguousCellsDisableFurtherPreviews() {
        for item in [#"[false,"错"]"#, #"[0.5,"错"]"#, #"["0","错"]"#, #"[-1,"错"]"#,
                     #"[1,"错"]"#, #"[0," "]"#, #"[0,"错",0]"#, #"[0,["错"]]"#,
                     #"{"i":true,"t":"错"}"#, #"{"i":0,"i":0,"t":"错"}"#,
                     #"{"i":0,"t":{"i":0,"t":"错"}}"#, #"{"i":0,"t":"\q"}"#] {
            var decoder = BatchPreviewDecoder(count: 1, indexedPairs: true)
            XCTAssertTrue(decoder.append(#"{"results":["# + item + "]}").isEmpty, item)
            XCTAssertTrue(decoder.isInvalid, item)
            XCTAssertTrue(decoder.append(#"{"results":[[0,"正常"]]}"#).isEmpty)
        }
    }

    func testDuplicateMixedAndMissingRowsInvalidateEarlierPreviews() {
        for tail in [#",[0,"重复"]]}"#, #",{"i":1,"t":"混排"}]}"#, "]}"] {
            var decoder = BatchPreviewDecoder(count: 2, indexedPairs: true)
            XCTAssertEqual(decoder.append(#"{"results":[[0,"首格"]"#).first?.text, "首格")
            XCTAssertTrue(decoder.append(tail).isEmpty)
            XCTAssertTrue(decoder.isInvalid)
        }
    }

    func testWrongEnvelopeOrOversizeFragmentsDoNotProduceCells() {
        for json in [#"{"other":{"results":[{"i":0,"t":"错"}]}}"#,
                     #"{"results":[[0,"错"]]}"#, #"{"results":[{"i":0,"t":"甲"}]}{}"#,
                     #"{"results":[{"i":0,"t":""# + String(repeating: "字", count: 24_000),
                     String(repeating: " ", count: 1_048_577)] {
            var decoder = BatchPreviewDecoder(count: 1, indexedPairs: false)
            XCTAssertTrue(decoder.append(json).isEmpty)
            XCTAssertTrue(decoder.isInvalid)
        }
    }
}
