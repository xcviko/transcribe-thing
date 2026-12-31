import AppKit
import SwiftUI

// A call's summary as pictures for a chat (Copy as Images, on the call's page): what the person would screenshot off the
// page, drawn as the page draws it (`CallSummaryParts`) in the app's appearance, and put on the clipboard all at once,
// so one ⌘V in Telegram pastes them together as an album. As few images as the summary fits on at a size a chat keeps
// readable: most are one.

// MARK: - Split

/// Where a summary's images break: by size, not by part. Its parts go down one image after another, as many on each as fit;
/// a part goes on over two images, between its lines (bullets, tasks) and under its title again, only when keeping it
/// whole would take one more image. A line is never cut.
enum CallSummarySplit {
    /// A part as measured: its title (0 for the summary's text, which has none) and its lines, `spacing` apart.
    struct Part: Equatable, Sendable {
        var heading: CGFloat
        var spacing: CGFloat
        var lines: [CGFloat]
    }

    /// The lines of part `part` that go on one image, under the part's title.
    struct Slice: Equatable, Hashable, Sendable {
        var part: Int
        var lines: Range<Int>
    }

    /// Between two parts, and under a part's title.
    struct Spacing: Equatable, Sendable {
        var parts: CGFloat
        var heading: CGFloat
    }

    static func height(_ image: [Slice], _ parts: [Part], _ spacing: Spacing) -> CGFloat {
        image.reduce(CGFloat(0)) { height, slice in
            let part = parts[slice.part]
            return height + (part.heading > 0 ? part.heading + spacing.heading : 0) + part.lines[slice.lines].reduce(0, +)
                + part.spacing * CGFloat(slice.lines.count - 1)
        } + spacing.parts * CGFloat(max(0, image.count - 1))
    }

    /// The images, each filled up to `height`. `whole`: a part that doesn't fit under the ones before it starts the next
    /// image, and only one taller than an image goes on over several. A line taller than an image has one of its own, and
    /// a part without lines is left out.
    static func fill(_ parts: [Part], height: CGFloat, whole: Bool, _ spacing: Spacing) -> [[Slice]] {
        var images: [[Slice]] = []
        var image: [Slice] = []
        // A hair of slack: heights measured apart add up to a fraction more or less than drawn together.
        func fits(_ image: [Slice]) -> Bool { Self.height(image, parts, spacing) <= height + 0.01 }
        for (index, part) in parts.enumerated() where !part.lines.isEmpty {
            if whole, !image.isEmpty, !fits(image + [Slice(part: index, lines: part.lines.indices)]) {
                images.append(image)
                image = []
            }
            for line in part.lines.indices {
                var next = image
                if let last = next.last, last.part == index {
                    next[next.count - 1].lines = last.lines.lowerBound..<line + 1
                } else {
                    next.append(Slice(part: index, lines: line..<line + 1))
                }
                if image.isEmpty || fits(next) {
                    image = next
                } else {
                    images.append(image)
                    image = [Slice(part: index, lines: line..<line + 1)]
                }
            }
        }
        if !image.isEmpty { images.append(image) }
        return images
    }

    /// As few images of at most `limit` as the parts fit on, with as few parts cut as that takes, and then no taller than
    /// they need be: an image over `sharp` is shrunk in a chat, and the last one had better not hold a line or two.
    static func images(_ parts: [Part], sharp: CGFloat, limit: CGFloat, _ spacing: Spacing) -> [[Slice]] {
        let fewest = fill(parts, height: limit, whole: false, spacing).count
        let whole = fill(parts, height: limit, whole: true, spacing).count == fewest
        func cuts(_ images: [[Slice]]) -> Int { images.joined().count - Set(images.joined().map(\.part)).count }
        var best = fill(parts, height: limit, whole: whole, spacing)
        let fewestCuts = cuts(best)
        // The least height that still does.
        var low = sharp, high = limit
        for step in 0..<16 {
            let height = step == 0 ? sharp : (low + high) / 2
            let tighter = fill(parts, height: height, whole: whole, spacing)
            if tighter.count == fewest, !whole || cuts(tighter) <= fewestCuts {
                (best, high) = (tighter, height)
                if step == 0 { break }
            } else {
                low = height
            }
        }
        return best
    }

    /// `text` in pieces of at most `limit` characters, each ending where a sentence does (or failing that a word), for
    /// text too long to fit on one image whole: the summary's text, a bullet, a task.
    static func chunks(_ text: String, limit: Int) -> [String] {
        var chunks: [String] = []
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while rest.count > limit {
            let window = rest.prefix(limit)
            let floor = window.index(window.startIndex, offsetBy: limit / 3)
            var cut: Substring.Index?
            for marks in [".!?…", ";:,", " "] where cut == nil {
                var index = window.endIndex
                while index > floor {
                    let previous = window.index(before: index)
                    if marks.contains(window[previous]) {
                        cut = index
                        break
                    }
                    index = previous
                }
            }
            let end = cut ?? window.endIndex
            chunks.append(String(rest[..<end]).trimmingCharacters(in: .whitespaces))
            rest = rest[end...].drop { $0.isWhitespace }
        }
        if !rest.isEmpty { chunks.append(String(rest)) }
        return chunks
    }

}

// MARK: - Images

/// The summary's images: a column as wide and as dense as the call's page on a Mac, at 2×. Telegram shrinks a photo to
/// 1280 px a side, so the text of one no taller than wide comes through at nine tenths of its size.
@MainActor
enum CallSummaryImages {
    static let scale: CGFloat = 2
    static let width: CGFloat = 700
    /// The tallest an image is: shrunk to 1280 px, its text is still three quarters of its size.
    static let maxHeight: CGFloat = 860
    static let padding: CGFloat = 14
    static let spacing = CallSummarySplit.Spacing(parts: CallSummaryParts.partSpacing,
                                                  heading: CallSummaryParts.headingSpacing)

    /// The most characters one line of a part carries: a longer summary text, bullet or task is cut into lines at
    /// sentence ends, so no line is taller than an image can hold.
    static let lineLimit = 500

    /// One of the summary's parts as the image draws it: its title (none for the summary's text) and its lines.
    struct Part {
        var title: String?
        var spacing: CGFloat
        var lines: [AnyView]
    }

    /// The summary's parts, in the page's order; none without a summary.
    static func parts(_ call: CallRecord) -> [Part] {
        guard let summary = call.summary else { return [] }
        let slots = CallSpeakerPalette.slots(call.transcript)
        var parts: [Part] = []
        if !summary.summary.isEmpty {
            // Whole when it's short, as the page shows it; a long one in paragraphs and sentences, a line each.
            let pieces = summary.summary.count <= lineLimit ? [summary.summary]
                : summary.summary.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .flatMap { CallSummarySplit.chunks($0, limit: lineLimit) }
            parts.append(Part(spacing: 8, lines: pieces.map {
                AnyView(CallSummaryParts.paragraph(call, $0, slots: slots))
            }))
        }
        func list(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            parts.append(Part(title: title, spacing: CallSummaryParts.listSpacing, lines: items.flatMap { item in
                // A bullet too long for one image goes on in lines of its own, under its first, without a dot.
                CallSummarySplit.chunks(item, limit: lineLimit).enumerated().map { index, piece in
                    AnyView(CallSummaryParts.bullet(call, piece, slots: slots, marker: index == 0))
                }
            }))
        }
        list("Key points", summary.keyPoints)
        list("Decided", summary.decided)
        if !summary.tasks.isEmpty {
            parts.append(Part(title: "Tasks", spacing: CallSummaryParts.taskSpacing, lines: summary.tasks.flatMap { task in
                // A task too long for one image: its box and owner with the first part, the rest under it.
                let pieces = CallSummarySplit.chunks(task.text, limit: lineLimit)
                var first = task
                first.text = pieces.first ?? task.text
                if pieces.count > 1 { first.due = nil }
                return [AnyView(CallSummaryParts.task(call, first, slots: slots))]
                    + pieces.dropFirst().map { piece in
                        AnyView(CallSummaryText.text(call, piece, slots: slots)
                            .foregroundStyle(Color.ink)
                            .strikethrough(task.done, color: Color.inkSecondary)
                            .font(.system(size: 13))
                            .lineSpacing(2)
                            .opacity(task.done ? 0.5 : 1)
                            .fixedSize(horizontal: false, vertical: true)
                            // Under the first part's text, past its box.
                            .padding(.leading, 20))
                    }
            }))
        }
        list("Open", summary.open)
        return parts
    }

    /// The images, in order. None for a call without a summary, or with an empty one.
    static func pages(_ call: CallRecord, colorScheme: ColorScheme) -> [CallSummaryImagePage] {
        let parts = parts(call)
        guard !parts.isEmpty else { return [] }
        let lineWidth = width - 2 * padding
        let measured = parts.map { part in
            CallSummarySplit.Part(
                heading: part.title.map { height(of: CallSummaryParts.heading($0), width: lineWidth, colorScheme) } ?? 0,
                spacing: part.spacing,
                lines: part.lines.map { height(of: $0, width: lineWidth, colorScheme) })
        }
        return CallSummarySplit.images(measured, sharp: width - 2 * padding, limit: maxHeight - 2 * padding, spacing)
            .map { CallSummaryImagePage(parts: parts, slices: $0) }
    }

    /// The images drawn at `scale`, in `colorScheme`.
    static func images(_ call: CallRecord, colorScheme: ColorScheme) -> [CGImage] {
        pages(call, colorScheme: colorScheme).compactMap { render($0, colorScheme) }
    }

    /// The images as PNG.
    static func pngs(_ call: CallRecord, colorScheme: ColorScheme) -> [Data] {
        images(call, colorScheme: colorScheme).compactMap(png)
    }

    static func png(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private static func themed(_ view: some View, _ colorScheme: ColorScheme) -> some View {
        view
            .environment(\.colorScheme, colorScheme)
            // Controls drawn as in the app's window in front: a ticked box in its color.
            .environment(\.controlActiveState, .key)
    }

    /// Drawn as the snapshots are: AppKit's colors (the window's, a checkbox's) by the appearance drawn in, SwiftUI's
    /// by `colorScheme`.
    private static func drawing<T>(_ colorScheme: ColorScheme, _ body: () -> T) -> T {
        var result: T?
        let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        if let appearance {
            appearance.performAsCurrentDrawingAppearance { result = body() }
        }
        return result ?? body()
    }

    /// How tall `view` is laid out `width` wide, without drawing it.
    private static func height(of view: some View, width: CGFloat, _ colorScheme: ColorScheme) -> CGFloat {
        let renderer = ImageRenderer(content: themed(view.frame(width: width, alignment: .leading), colorScheme))
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        var size = CGSize.zero
        drawing(colorScheme) { renderer.render { measured, _ in size = measured } }
        return size.height
    }

    private static func render(_ page: CallSummaryImagePage, _ colorScheme: ColorScheme) -> CGImage? {
        let renderer = ImageRenderer(content: themed(page, colorScheme))
        renderer.scale = scale
        renderer.isOpaque = true
        return drawing(colorScheme) { renderer.cgImage }.flatMap(standard)
    }

    /// `image` as an 8-bit sRGB file has it, whatever ImageRenderer drew it in.
    static func standard(_ image: CGImage) -> CGImage? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        if image.bitsPerComponent == 8, image.colorSpace?.name == CGColorSpace.sRGB { return image }
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: srgb,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

/// One of the summary's images: its text on the page's card, and nothing else.
struct CallSummaryImagePage: View {
    var parts: [CallSummaryImages.Part]
    var slices: [CallSummarySplit.Slice]

    var body: some View {
        VStack(alignment: .leading, spacing: CallSummaryImages.spacing.parts) {
            ForEach(slices, id: \.self) { slice in
                let part = parts[slice.part]
                VStack(alignment: .leading, spacing: CallSummaryImages.spacing.heading) {
                    if let title = part.title { CallSummaryParts.heading(title) }
                    VStack(alignment: .leading, spacing: part.spacing) {
                        ForEach(Array(slice.lines), id: \.self) { part.lines[$0] }
                    }
                }
            }
        }
        .padding(CallSummaryImages.padding)
        .frame(width: CallSummaryImages.width, alignment: .topLeading)
        .background(Color.sectionFill)
        .background(Color.bgCanvas)
    }
}

// MARK: - Clipboard

/// Images on the clipboard the way a chat takes several at once: each its own item with its file and its picture, as
/// Finder copies files. Telegram for Mac reads every item's file (`public.file-url`) and opens them all in one Send
/// window, as an album; from pictures alone it takes only one. The files are kept in a folder of the app's own in the
/// temporary folder, a new one per copy, and those a day old are removed.
enum CallSummaryClipboard {
    enum Failure: LocalizedError {
        case nothingToCopy, notWritten

        var errorDescription: String? {
            switch self {
            case .nothingToCopy: "The summary couldn’t be drawn."
            case .notWritten: "The clipboard didn’t take the images."
            }
        }
    }

    /// Where the copies' folders are.
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("transcribe-thing Summary Images",
                                                                       isDirectory: true)
    }

    /// Saves `images` (PNG) in a new folder in `root`, named after `title`, and puts them on `pasteboard` in order, in
    /// place of what it had. The folders in `root` from before `removingBefore` go. The files, in order.
    @discardableResult
    static func copy(_ images: [Data], title: String, to pasteboard: NSPasteboard, root: URL = root,
                     removingBefore: Date = Date().addingTimeInterval(-24 * 3600)) throws -> [URL] {
        guard !images.isEmpty else { throw Failure.nothingToCopy }
        removeFolders(in: root, before: removingBefore)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = []
        for (png, name) in zip(images, fileNames(title: title, count: images.count)) {
            let file = folder.appendingPathComponent(name)
            try png.write(to: file, options: .atomic)
            files.append(file)
        }
        let items = zip(files, images).map { file, png in
            let item = NSPasteboardItem()
            item.setString(file.absoluteString, forType: .fileURL)
            item.setData(png, forType: .png)
            return item
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(items) else { throw Failure.notWritten }
        return files
    }

    /// "Friday release and slow long files, 1 of 3.png"; the title alone for one image. Without what a file's name
    /// can't have ("/", ":"), and not too long.
    static func fileNames(title: String, count: Int) -> [String] {
        let name = RecordingFileToSave.fileName(title, or: "Summary")
        guard count > 1 else { return ["\(name).png"] }
        return (1...count).map { "\(name), \($0) of \(count).png" }
    }

    /// Removes the folders in `root` made before `date`.
    static func removeFolders(in root: URL, before date: Date) {
        let manager = FileManager.default
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        else { return }
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < date { try? manager.removeItem(at: folder) }
        }
    }
}
