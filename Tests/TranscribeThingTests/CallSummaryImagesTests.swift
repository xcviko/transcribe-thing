import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

// Copy as Images on a call's page: where the summary's images break, the images themselves (no larger than a chat keeps
// readable, in plain sRGB), and how they go on the clipboard so one paste in a chat takes them all.

private let spacing = CallSummarySplit.Spacing(parts: 18, heading: 7)

private func part(heading: CGFloat = 16, spacing: CGFloat = 5, _ lines: CGFloat...) -> CallSummarySplit.Part {
    CallSummarySplit.Part(heading: heading, spacing: spacing, lines: lines)
}

private func slice(_ part: Int, _ lines: Range<Int>) -> CallSummarySplit.Slice {
    CallSummarySplit.Slice(part: part, lines: lines)
}

@Suite struct CallSummarySplitTests {
    private func images(_ parts: [CallSummarySplit.Part], sharp: CGFloat = 200, limit: CGFloat = 300)
        -> [[CallSummarySplit.Slice]] {
        CallSummarySplit.images(parts, sharp: sharp, limit: limit, spacing)
    }

    /// 80, then 18 between parts, a title of 16 with 7 under it, and two lines of 20 with 5 between.
    @Test func anImagesHeightCountsTitlesAndSpacing() {
        let parts = [part(heading: 0, 80), part(20, 20)]
        #expect(CallSummarySplit.height([slice(0, 0..<1), slice(1, 0..<2)], parts, spacing) == 166)
        #expect(CallSummarySplit.height([slice(1, 1..<2)], parts, spacing) == 43)
    }

    @Test func partsThatFitAreOneImage() {
        let parts = [part(heading: 0, 80), part(20, 20, 40), part(20)]
        #expect(images(parts) == [[slice(0, 0..<1), slice(1, 0..<3), slice(2, 0..<1)]])
        // Over what a chat keeps sharp, still one.
        #expect(images([part(heading: 0, 100), part(80, 60)]).count == 1)
    }

    /// Two images whatever's done: the parts stay whole, as many on the first as a chat keeps sharp.
    @Test func partsStayWholeWhenItTakesNoMoreImages() {
        let parts = [part(heading: 0, 60), part(20, 20, 20), part(30, 30, 30, 30), part(20)]
        #expect(images(parts, sharp: 172, limit: 230) == [[slice(0, 0..<1), slice(1, 0..<3)], [slice(2, 0..<4), slice(3, 0..<1)]])
    }

    /// Kept whole, the parts would take three images; cut, two: the second part goes on over both, shared out so neither
    /// is taller than it need be.
    @Test func aPartIsCutToSpareAnImage() {
        let parts = [part(heading: 0, 150), part(40, 40, 40, 40), part(heading: 0, 150)]
        #expect(CallSummarySplit.fill(parts, height: 300, whole: true, spacing).count == 3)
        #expect(images(parts, sharp: 100) == [[slice(0, 0..<1), slice(1, 0..<2)], [slice(1, 2..<4), slice(2, 0..<1)]])
    }

    /// A part taller than an image goes on over several, evenly: no last one with a line or two.
    @Test func aLongPartIsSharedOutEvenly() {
        let long = CallSummarySplit.Part(heading: 16, spacing: 5, lines: Array(repeating: 20, count: 24))
        // Filled up they'd be 11, 11 and 2.
        #expect(CallSummarySplit.fill([long], height: 300, whole: true, spacing).map { $0.map(\.lines.count) } == [[11], [11], [2]])
        #expect(images([long]).map { $0.map(\.lines.count) } == [[8], [8], [8]])
    }

    /// A title is never left at an image's end without a line under it.
    @Test func aTitleGoesWithItsFirstLine() {
        let parts = [part(heading: 0, 60), part(20)]
        #expect(CallSummarySplit.fill(parts, height: 110, whole: false, spacing) == [[slice(0, 0..<1)], [slice(1, 0..<1)]])
    }

    /// A line taller than an image can't be cut: it has one of its own, and what follows goes on after it.
    @Test func aLineTallerThanAnImageGetsItsOwn() {
        let parts = [part(heading: 0, 40), part(30, 700, 30)]
        #expect(CallSummarySplit.fill(parts, height: 120, whole: false, spacing)
                == [[slice(0, 0..<1), slice(1, 0..<1)], [slice(1, 1..<2)], [slice(1, 2..<3)]])
    }

    @Test func partsWithoutLinesAreLeftOut() {
        #expect(images([part(heading: 0, 50), part(), part(20)]) == [[slice(0, 0..<1), slice(2, 0..<1)]])
        #expect(images([]).isEmpty)
    }

    /// Whatever the parts: every line on exactly one image, in order; no image over the limit unless it holds a single
    /// line; and never more images than filling each one to the limit takes.
    @Test func everyLineOnceAndNoImageTooTall() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let parts = (0..<Int.random(in: 1...6, using: &generator)).map { index in
                CallSummarySplit.Part(heading: index == 0 ? 0 : 16, spacing: [5, 7].randomElement(using: &generator)!,
                                      lines: (0..<Int.random(in: 0...14, using: &generator)).map { _ in
                                          CGFloat(Int.random(in: 17...(Bool.random(using: &generator) ? 90 : 560),
                                                             using: &generator))
                                      })
            }
            let images = images(parts, sharp: 400, limit: 500)
            let placed = images.flatMap { $0 }.flatMap { slice in slice.lines.map { [slice.part, $0] } }
            #expect(placed == parts.enumerated().flatMap { index, part in part.lines.indices.map { [index, $0] } })
            #expect(images.count == CallSummarySplit.fill(parts, height: 500, whole: false, spacing).count)
            for image in images {
                #expect(!image.isEmpty)
                #expect(CallSummarySplit.height(image, parts, spacing) <= 500.01 || image.count == 1 && image[0].lines.count == 1)
            }
        }
    }
}

// MARK: - Images

private func call(_ summary: CallSummary?) -> CallRecord {
    var call = PreviewFixtures.calls().first { $0.id == PreviewFixtures.callID(2) }!
    call.summary = summary
    return call
}

/// A summary far longer than one image: thirty key points of every length, twelve tasks, a long text.
private func longSummary() -> CallSummary {
    let words = "Длинные файлы грузятся медленно из-за лимита на запросы, поэтому их разобьют на части".split(separator: " ")
    func sentence(_ n: Int) -> String { (0..<n).map { String(words[$0 % words.count]) }.joined(separator: " ") + "." }
    return CallSummary(
        title: "Очень длинный звонок про релиз",
        summary: (1...4).map { sentence(10 + $0 * 3) }.joined(separator: " "),
        keyPoints: (0..<30).map { sentence(4 + ($0 * 7) % 40) + ($0 % 5 == 0 ? " {{Аня}} проверит." : "") },
        decided: (0..<6).map { sentence(6 + $0 * 2) },
        tasks: (0..<12).map { CallTask(owner: $0 % 2 == 0 ? "Sam" : "Аня", text: sentence(5 + $0), due: "в пятницу",
                                       done: $0 % 3 == 0) },
        open: (0..<4).map { sentence(8 + $0) })
}

/// Far longer than any model writes: a text of several paragraphs, a key point and a task each longer than an image
/// holds.
private func hugeSummary() -> CallSummary {
    let sentence = "Команда долго обсуждала, как резать длинные файлы, кто проверит их на выходных и что сказать "
        + "поддержке, если релиз опять сдвинется. "
    var summary = longSummary()
    summary.summary = String(repeating: sentence, count: 14) + "\n\n" + String(repeating: sentence, count: 10)
    summary.keyPoints.insert("Очень длинный пункт: " + String(repeating: sentence, count: 25), at: 3)
    summary.tasks.insert(CallTask(owner: "Sam", text: "Огромная задача: " + String(repeating: sentence, count: 15),
                                  due: "до пятницы"), at: 1)
    return summary
}

@MainActor @Suite struct CallSummaryImagesTests {
    /// As wide as the page's text on a Mac, and never so tall that a chat's 1280 px keep less than three quarters of the
    /// text's size; in plain sRGB.
    @Test func imagesStayWithinTheLimit() throws {
        let limit = Int(CallSummaryImages.maxHeight * CallSummaryImages.scale)
        #expect(1280 / Double(limit) > 0.74)
        let meet = PreviewFixtures.calls().first { $0.id == PreviewFixtures.callID(2) }!.summary!
        for scheme in [ColorScheme.light, .dark] {
            for (summary, count) in [(meet, 1...1), (longSummary(), 2...3), (hugeSummary(), 3...8)] {
                let images = CallSummaryImages.images(call(summary), colorScheme: scheme)
                #expect(count.contains(images.count), "\(images.count)")
                for image in images {
                    #expect(image.width == 1400)
                    #expect(image.height <= limit + 2, "\(image.height)")
                    #expect(image.bitsPerComponent == 8)
                    #expect(image.colorSpace?.name == CGColorSpace.sRGB)
                }
            }
        }
    }

    @Test func longTextIsCutAtSentenceEnds() {
        let sentence = "Это предложение для проверки. "
        let text = String(repeating: sentence, count: 60).trimmingCharacters(in: .whitespaces)
        let chunks = CallSummarySplit.chunks(text, limit: CallSummaryImages.lineLimit)
        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { $0.count <= CallSummaryImages.lineLimit && $0.hasSuffix(".") })
        #expect(chunks.joined(separator: " ") == text)
        #expect(CallSummarySplit.chunks("Коротко.", limit: 500) == ["Коротко."])
        let words = Array(repeating: "слово", count: 300).joined(separator: " ")
        #expect(CallSummarySplit.chunks(words, limit: 500).allSatisfy { !$0.hasPrefix("ово") })
    }

    /// Whatever it's cut into, the whole summary is there, once and in order.
    @Test func nothingIsLostOverSeveralImages() throws {
        let pages = CallSummaryImages.pages(call(hugeSummary()), colorScheme: .light)
        let parts = try #require(pages.first).parts
        #expect(parts.map(\.title) == [nil, "Key points", "Decided", "Tasks", "Open"])
        let placed = pages.flatMap(\.slices).flatMap { slice in slice.lines.map { [slice.part, $0] } }
        #expect(placed == parts.enumerated().flatMap { index, part in part.lines.indices.map { [index, $0] } })
    }

    /// Each image is on the page's card, light and dark, from edge to edge.
    @Test func backgroundIsTheCards() throws {
        for (scheme, dark) in [(ColorScheme.light, false), (.dark, true)] {
            var corners: Set<[UInt8]> = []
            for image in CallSummaryImages.images(call(longSummary()), colorScheme: scheme) {
                for (x, y) in [(1, 1), (image.width - 2, 1), (1, image.height - 2), (image.width - 2, image.height - 2)] {
                    let corner = try #require(srgbPixel(image, x: x, y: y))
                    corners.insert([corner.red, corner.green, corner.blue])
                }
            }
            #expect(corners.count == 1, "\(corners)")
            #expect(corners.allSatisfy { $0.allSatisfy { dark ? $0 < 60 : $0 > 225 } }, "\(corners)")
        }
    }

    /// A pixel's 8-bit sRGB values, as a viewer that ignores color profiles reads them.
    private func srgbPixel(_ image: CGImage, x: Int, y: Int) -> (red: UInt8, green: UInt8, blue: UInt8)? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let data = context.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let offset = (y * image.width + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
    }

    @Test func noSummaryNoImages() {
        #expect(CallSummaryImages.images(call(nil), colorScheme: .light).isEmpty)
        #expect(CallSummaryImages.images(call(CallSummary(title: "Nothing")), colorScheme: .light).isEmpty)
    }
}

// MARK: - Clipboard

@Suite struct CallSummaryClipboardTests {
    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tt-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private func privatePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("dev.transcribe-thing.tests.\(UUID().uuidString)"))
    }

    private func png(_ shade: CGFloat) -> Data {
        let image = NSImage(size: NSSize(width: 4, height: 6), flipped: false) { rect in
            NSColor(white: shade, alpha: 1).setFill()
            rect.fill()
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// Each image its own item, in order, with its file (as Finder copies files, which Telegram reads every one of) and
    /// its picture; what the clipboard had before is gone.
    @Test func everyImageIsItsOwnItemWithFileAndPicture() throws {
        let root = temporaryRoot(), pasteboard = privatePasteboard()
        defer { try? FileManager.default.removeItem(at: root); pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("old", forType: .string)
        let images = [png(0.1), png(0.5), png(0.9)]
        let files = try CallSummaryClipboard.copy(images, title: "Релиз в пятницу: план", to: pasteboard, root: root)

        let items = try #require(pasteboard.pasteboardItems)
        #expect(items.count == 3)
        #expect(pasteboard.string(forType: .string) == nil)
        for (index, item) in items.enumerated() {
            // As Telegram reads it: the item's "public.file-url" string, made a URL.
            let url = try #require(item.string(forType: NSPasteboard.PasteboardType("public.file-url")).flatMap(URL.init(string:)))
            #expect(url == files[index])
            #expect(try Data(contentsOf: url) == images[index])
            #expect(item.data(forType: .png) == images[index])
            #expect(url.lastPathComponent == "Релиз в пятницу- план, \(index + 1) of 3.png")
            #expect(url.path.hasPrefix(root.path))
        }
        // As Finder, Messages and the others read files.
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(urls == files)
    }

    /// A copy's files are in a folder of their own; the folders a day old go at the next copy, newer ones stay.
    @Test func oldCopiesAreRemoved() throws {
        let root = temporaryRoot(), pasteboard = privatePasteboard()
        defer { try? FileManager.default.removeItem(at: root); pasteboard.releaseGlobally() }
        let first = try CallSummaryClipboard.copy([png(0.2)], title: "One", to: pasteboard, root: root)
        let second = try CallSummaryClipboard.copy([png(0.3)], title: "Two", to: pasteboard, root: root)
        #expect(first[0].deletingLastPathComponent() != second[0].deletingLastPathComponent())
        #expect(FileManager.default.fileExists(atPath: first[0].path))
        let third = try CallSummaryClipboard.copy([png(0.4)], title: "Three", to: pasteboard, root: root,
                                                  removingBefore: Date().addingTimeInterval(60))
        #expect(!FileManager.default.fileExists(atPath: first[0].path))
        #expect(!FileManager.default.fileExists(atPath: second[0].path))
        #expect(FileManager.default.fileExists(atPath: third[0].path))
    }

    @Test func nothingToCopy() {
        let pasteboard = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        #expect(throws: CallSummaryClipboard.Failure.self) {
            try CallSummaryClipboard.copy([], title: "None", to: pasteboard, root: temporaryRoot())
        }
    }

    @Test func fileNames() {
        #expect(CallSummaryClipboard.fileNames(title: "Friday release", count: 1) == ["Friday release.png"])
        #expect(CallSummaryClipboard.fileNames(title: "A/B: c.", count: 2) == ["A-B- c, 1 of 2.png", "A-B- c, 2 of 2.png"])
        #expect(CallSummaryClipboard.fileNames(title: "  ", count: 1) == ["Summary.png"])
        #expect(CallSummaryClipboard.fileNames(title: String(repeating: "a", count: 200), count: 1)[0].count == 84)
    }
}
