import XCTest
@testable import TranslateHUD

final class PasteboardContentClassifierTests: XCTestCase {
    func testReadableTextWinsOverImageTypes() {
        let reading = PasteboardContentClassifier.classify(
            string: " 你好 ",
            typeIdentifiers: ["public.png", "public.utf8-plain-text"]
        )
        XCTAssertEqual(reading, .readableText("你好"))
    }

    func testImageTypesWithoutReadableText() {
        let identifiers = [
            "public.png",
            "public.tiff",
            "public.jpeg",
            "public.image",
            "public.heic",
            "NeXT TIFF v4.0 pasteboard type",
            "Apple PNG pasteboard type"
        ]
        for identifier in identifiers {
            XCTAssertEqual(
                PasteboardContentClassifier.classify(string: nil, typeIdentifiers: [identifier]),
                .image,
                identifier
            )
            XCTAssertEqual(
                PasteboardContentClassifier.classify(string: " \n\t ", typeIdentifiers: [identifier]),
                .image,
                identifier
            )
        }
    }

    func testImageTypeWithoutAStringStaysImageEvenIfOtherTypesArePresent() {
        XCTAssertEqual(
            PasteboardContentClassifier.classify(
                string: nil,
                typeIdentifiers: ["public.png", "public.html", "public.utf8-plain-text"]
            ),
            .image
        )
    }

    func testChangedPasteboardWithoutTextOrImageIsUnavailable() {
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: nil, typeIdentifiers: ["public.url"]),
            .noReadableText
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "   ", typeIdentifiers: []),
            .noReadableText
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "\u{FFFC}\u{200B} ", typeIdentifiers: []),
            .noReadableText
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "[](https://example.com/empty)", typeIdentifiers: []),
            .noReadableText
        )
    }

    func testEmptyAltAndHTMLOnlyImagesAreNotMisclassifiedAsReadableText() {
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "![](https://example.com/shot.png)", typeIdentifiers: []),
            .image
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "[![](https://example.com/shot.png)](https://example.com)", typeIdentifiers: []),
            .image
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(
                plainString: nil,
                htmlMarkdown: "![Screenshot](https://example.com/shot.png)",
                typeIdentifiers: ["public.html"]
            ),
            .image
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(
                plainString: "https://example.com/shot.png",
                htmlMarkdown: "![](https://example.com/shot.png)",
                typeIdentifiers: ["public.html", "public.utf8-plain-text"]
            ),
            .image
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(
                plainString: nil,
                htmlMarkdown: "![alt](https://example.com/shot.png)",
                typeIdentifiers: ["public.png", "public.html"]
            ),
            .image
        )
        XCTAssertEqual(
            PasteboardContentClassifier.classify(
                plainString: "你好",
                htmlMarkdown: "![](https://example.com/shot.png)",
                typeIdentifiers: ["public.html", "public.utf8-plain-text"]
            ),
            .readableText("你好")
        )
    }

    func testVisibleLinkMarkdownRemainsReadableText() {
        let link = "[官方仓库](https://example.com/docs)"
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: link, typeIdentifiers: []),
            .readableText(link)
        )
    }

    func testBracketedMediaPlaceholderWithImageTypeOrImageHTMLClassifiesAsImage() {
        for placeholder in ["[图片]", "【图片】", "(图片)", "（图片）", "[Image]", #"\[图片\]"#] {
            XCTAssertEqual(
                PasteboardContentClassifier.classify(
                    string: placeholder,
                    typeIdentifiers: ["public.png", "public.utf8-plain-text"]
                ),
                .image,
                placeholder
            )
            XCTAssertEqual(
                PasteboardContentClassifier.classify(
                    plainString: placeholder,
                    htmlMarkdown: "![](https://example.com/shot.png)",
                    typeIdentifiers: ["public.html", "public.utf8-plain-text"]
                ),
                .image,
                placeholder
            )
        }
        // Without image UTI or image HTML, plain text `[图片]` stays readable if explicitly selected.
        XCTAssertEqual(
            PasteboardContentClassifier.classify(string: "[图片]", typeIdentifiers: ["public.utf8-plain-text"]),
            .readableText("[图片]")
        )
    }
}
