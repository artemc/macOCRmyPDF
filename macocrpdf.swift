import AppKit
import CoreText
import Dispatch
import Foundation
import PDFKit
import Vision

let fontScaleX = 0.7 // Magic number. Text wont render in PDF unless we scale it down a little bit against bounding box.
let a4PortraitSize = CGSize(width: 595, height: 842) // A4 portrait dimensions in points
let minimumOCRTextLength = 10
let invisibleTextFontSize: CGFloat = 12
let pageRenderTimeoutSeconds: Int = 30
private let isoFormatter = ISO8601DateFormatter()

/// Temporarily redirects stderr to /dev/null while executing the closure.
/// CoreGraphics prints non-fatal warnings (e.g. JBIG2 stream errors) to stderr
/// that cannot be caught or suppressed any other way.
/// stderr is process-wide, so call this from the main thread only: overlapping calls would
/// restore it in the wrong order. For background work see `finishesInTime`.
func suppressingStderr<T>(_ body: () -> T) -> T {
    let originalStderr = dup(STDERR_FILENO)
    let devNull = open("/dev/null", O_WRONLY)
    if devNull >= 0 {
        dup2(devNull, STDERR_FILENO)
        close(devNull)
    }
    let result = body()
    if originalStderr >= 0 {
        dup2(originalStderr, STDERR_FILENO)
        close(originalStderr)
    }
    return result
}

/// Runs `body` on a background thread and waits up to `pageRenderTimeoutSeconds`.
/// CoreGraphics cannot be interrupted, so after a timeout (false) `body` may still be running:
/// the caller must not touch anything `body` uses.
/// stderr is redirected by the waiting thread, so a stuck `body` cannot leave it in /dev/null.
func finishesInTime(_ body: @escaping () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    // Start the work only after stderr is redirected
    let result = suppressingStderr { () -> DispatchTimeoutResult in
        DispatchQueue(label: "com.macocrpdf.render").async {
            body()
            done.signal()
        }
        return done.wait(timeout: .now() + .seconds(pageRenderTimeoutSeconds))
    }
    return result == .success
}

func defaultPDFMetadata() -> [CFString: Any] {
    [
        kCGPDFContextCreator: "Mac Vision OCR PDF",
        kCGPDFContextTitle: "OCR Generated PDF",
        kCGPDFContextSubject: "Text extracted from images",
    ]
}

// MARK: - Arguments

struct Options: Equatable {
    var input: String?
    var output: String?
    var inplace = false
    var recursive = false
    var debug = false
    var redoOCR = false
    var help = false
}

struct UsageError: Error, Equatable {
    let message: String
}

/// Parses arguments without the program name. Options may appear anywhere; "--" ends them.
func parseArguments(_ arguments: [String]) throws -> Options {
    var options = Options()
    var positional: [String] = []
    var optionsEnded = false

    for argument in arguments {
        if optionsEnded || !argument.hasPrefix("-") {
            positional.append(argument)
            continue
        }
        switch argument {
        case "--": optionsEnded = true
        case "--inplace": options.inplace = true
        case "--recursive", "-r": options.recursive = true
        case "--debug": options.debug = true
        case "--redo-ocr": options.redoOCR = true
        case "--help", "-h": options.help = true
        default: throw UsageError(message: "Unknown option '\(argument)'")
        }
    }

    if options.help { return options }
    guard let input = positional.first else {
        throw UsageError(message: "No input file or directory specified")
    }
    guard positional.count <= 2 else {
        throw UsageError(message: "Unexpected argument '\(positional[2])'")
    }
    options.input = input
    options.output = positional.count == 2 ? positional[1] : nil
    return options
}

func printUsage() {
    print("Usage:")
    print("  Single file:  macocrpdf <input_file> [<output_pdf>] [--debug] [--redo-ocr]")
    print("  Replace PDF:  macocrpdf <input_pdf> --inplace [--debug] [--redo-ocr]")
    print("  Directory:    macocrpdf <input_dir> [<output_dir>] [--inplace] [--recursive | -r] [--debug] [--redo-ocr]")
    print("")
    print("Single file mode:")
    print("  Supports image files (PNG, JPG, etc.) and PDF files")
    print("  If output_pdf is omitted, saves as <input_stem>_ocr.pdf in the same directory")
    print("  (<input_file>_ocr.pdf for an image next to another supported file with the same stem)")
    print("  PDF files with existing text layers will be skipped")
    print("  --inplace:     Replaces the PDF with its OCR version, keeps the original as <input_pdf>.bak")
    print("")
    print("Directory mode:")
    print("  Default:       Creates <input_dir>-ocr/ with processed files")
    print("  Custom output: Uses specified output directory")
    print("  --inplace:     Moves originals to <input_dir>-source/, replaces with OCR versions")
    print("  --recursive:   Process files in subdirectories")
    print("  -r:            Alias for --recursive")
    print("  --redo-ocr:    Redo OCR for PDFs that already have a text layer (preserves original quality)")
    print("")
    print("Other options:")
    print("  --debug:       Print details of the processing")
    print("  --help, -h:    Show this help")
    print("  --:            Treat all following arguments as paths")
}

// MARK: - Batch Processing Support

enum OCRError: Error {
    case fileLoadFailed(String)
    case textLayerExists
    case ocrProcessingFailed(String)
    case outputWriteFailed(String)
}

/// Page numbers start at 1.
struct UnrecognizedPage {
    let number: Int
    let reason: String
}

struct OCROutput {
    let text: String
    /// Pages copied to the output without recognized text because rendering or OCR failed.
    var unrecognizedPages: [UnrecognizedPage] = []

    var unrecognizedPageNumbers: String {
        unrecognizedPages.map { String($0.number) }.joined(separator: ", ")
    }
}

struct PageRenderError: Error {
    let reason: String
}

struct BatchResult {
    var processed: Int = 0
    var skipped: Int = 0
    var failed: Int = 0
    var lowQuality: Int = 0
    var errors: [(String, String)] = []
    var incomplete: [(fileName: String, pages: String)] = []
}

func pdfHasTextLayer(pdfURL: URL) -> Bool {
    guard let pdfDoc = suppressingStderr({ PDFDocument(url: pdfURL) }) else {
        return false
    }
    // Nothing can be read from a locked PDF; processPDF reports it
    guard !pdfDoc.isLocked else { return false }

    for pageIndex in 0..<pdfDoc.pageCount {
        guard let page = pdfDoc.page(at: pageIndex) else { continue }
        let pageContent = suppressingStderr { page.string }
        if let content = pageContent, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
    }

    return false
}

/// Follows symlinks. False only if there is something else at `path`, such as a directory:
/// a broken link must be reported as a failure, not silently ignored.
func canBeFile(_ path: String) -> Bool {
    var info = stat()
    guard stat(path, &info) == 0 else { return true }
    return info.st_mode & S_IFMT == S_IFREG
}

func discoverFiles(in directory: String, recursive: Bool = false) -> [URL] {
    let fileManager = FileManager.default
    let dirURL = URL(fileURLWithPath: directory)

    var contents: [URL] = []
    
    if recursive {
        if let enumerator = fileManager.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                contents.append(url)
            }
        }
    } else {
        if let shallowContents = try? fileManager.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            contents = shallowContents
        }
    }

    let supportedExtensions = ["pdf", "png", "jpg", "jpeg"]
    let filtered = contents.filter { url in
        supportedExtensions.contains(url.pathExtension.lowercased()) && canBeFile(url.path)
    }

    return filtered.sorted { url1, url2 in
        (try? url1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast <
        (try? url2.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
    }
}

func verifyOCRQuality(text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

    // Check minimum length
    guard trimmed.count >= minimumOCRTextLength else {
        return false
    }

    // Check for alphanumeric characters
    let alphanumericCount = trimmed.filter { $0.isLetter || $0.isNumber }.count
    guard alphanumericCount > 0 else {
        return false
    }

    return true
}

// Note: Not thread-safe. If concurrency is added, protect with a lock.
func logToFile(_ message: String, logPath: String) {
    let timestamp = isoFormatter.string(from: Date())
    let logMessage = "[\(timestamp)] \(message)\n"

    let fileManager = FileManager.default
    let logURL = URL(fileURLWithPath: logPath)

    if !fileManager.fileExists(atPath: logPath) {
        fileManager.createFile(atPath: logPath, contents: nil)
    }

    if let fileHandle = try? FileHandle(forWritingTo: logURL) {
        defer { fileHandle.closeFile() }
        fileHandle.seekToEndOfFile()
        if let data = logMessage.data(using: .utf8) {
            fileHandle.write(data)
        }
    }
}

/// Returns the backup directory path for inplace mode, or nil if it is already in use.
/// The directory is created when the first file is moved there.
func inplaceBackupDir(inputDir: String) -> String? {
    // Resolve relative paths (like ".") to absolute paths to get the actual directory name
    let absolutePath = (inputDir as NSString).standardizingPath
    let inputURL = URL(fileURLWithPath: absolutePath)
    let parentDir = inputURL.deletingLastPathComponent()
    let dirName = inputURL.lastPathComponent

    let sourceDir = parentDir.appendingPathComponent("\(dirName)-source").path

    if FileManager.default.fileExists(atPath: sourceDir) {
        print("Error: Backup directory already exists at \(sourceDir)")
        return nil
    }
    return sourceDir
}

/// Removes `directory` and its parents up to and including `root`, stopping at the first non-empty one.
func removeEmptyDirectories(from directory: String, upTo root: String) {
    var path = directory
    while rmdir(path) == 0 && path != root {  // rmdir never removes a directory with contents
        path = (path as NSString).deletingLastPathComponent
    }
}

// MARK: - Output Path Planning

/// Identifies a file regardless of how its path is spelled (case, symlinks, "..").
struct FileIdentity: Hashable {
    let device: UInt64
    let inode: UInt64

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(truncatingIfNeeded: info.st_ino)
    }
}

func isSameFile(_ path1: String, _ path2: String) -> Bool {
    guard let id1 = FileIdentity(path: path1), let id2 = FileIdentity(path: path2) else { return false }
    return id1 == id2
}

/// Assigns a unique output path to every source; results are in the order of `sources`.
/// The name is <stem>.pdf unless several sources claim it or `isTaken(candidate, source)` is true.
/// On conflict a PDF source keeps <stem>.pdf, the others get <full name>.pdf (a.png -> a.png.pdf),
/// with a numeric suffix if that is also in use. Paths are compared case-insensitively, as on APFS.
/// Depends only on Foundation; does not depend on the order of `sources`.
func planOutputPaths(
    sources: [(path: String, outputDir: String)],
    isTaken: (_ candidate: String, _ source: String) -> Bool
) -> [(path: String, renamed: Bool)] {
    func outputPath(_ index: Int, _ name: String) -> String {
        "\(sources[index].outputDir)/\(name).pdf"
    }
    let fileNames = sources.map { ($0.path as NSString).lastPathComponent }
    let preferred = sources.indices.map { outputPath($0, (fileNames[$0] as NSString).deletingPathExtension) }
    let sortedIndices = sources.indices.sorted { sources[$0].path < sources[$1].path }

    var planned = [String?](repeating: nil, count: sources.count)
    var used = Set<String>()

    // Settle all <stem>.pdf names first, so that fallback names cannot claim them
    for (key, claimants) in Dictionary(grouping: sortedIndices, by: { preferred[$0].lowercased() }) {
        let available = claimants.filter { !isTaken(preferred[$0], sources[$0].path) }
        let pdfs = available.filter { (fileNames[$0] as NSString).pathExtension.lowercased() == "pdf" }
        let exactPDF = pdfs.first { fileNames[$0] == (preferred[$0] as NSString).lastPathComponent }
        guard let winner = exactPDF ?? pdfs.first ?? (claimants.count == 1 ? available.first : nil) else { continue }
        planned[winner] = preferred[winner]
        used.insert(key)
    }

    for index in sortedIndices where planned[index] == nil {
        var candidate = outputPath(index, fileNames[index])
        var suffix = 2
        while used.contains(candidate.lowercased()) || isTaken(candidate, sources[index].path) {
            candidate = outputPath(index, "\(fileNames[index])-\(suffix)")
            suffix += 1
        }
        planned[index] = candidate
        used.insert(candidate.lowercased())
    }

    return sources.indices.map { (path: planned[$0] ?? preferred[$0], renamed: planned[$0] != preferred[$0]) }
}

/// Output path for a single file: <stem>_ocr.pdf next to the input.
/// An image next to another supported file with the same stem gets <full name>_ocr.pdf (a.png_ocr.pdf),
/// so that a.png and a.pdf do not overwrite each other's results.
func defaultOutputPath(forFile inputPath: String) -> String {
    let inputURL = URL(fileURLWithPath: (inputPath as NSString).standardizingPath)
    let directory = inputURL.deletingLastPathComponent()
    let stem = inputURL.deletingPathExtension().lastPathComponent

    let hasConflict = inputURL.pathExtension.lowercased() != "pdf"
        && discoverFiles(in: directory.path).contains {
            $0.deletingPathExtension().lastPathComponent.lowercased() == stem.lowercased()
                && !isSameFile($0.path, inputURL.path)
        }
    let name = hasConflict ? inputURL.lastPathComponent : stem
    return directory.appendingPathComponent("\(name)_ocr.pdf").path
}

// MARK: - Invisible Text Removal
// Depends only on Foundation. Reads PDF files as Quartz writes them (a plain xref table, one content
// stream per page), not PDF in general: anything unexpected is an error.

struct PDFSyntaxError: Error {
    let reason: String
}

/// Tokens of PDF objects and content streams.
struct PDFLexer {
    enum Kind { case number, word, name, string, arrayStart, arrayEnd, dictionaryStart, dictionaryEnd }
    typealias Token = (kind: Kind, range: Range<Int>)

    let bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], at position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte) && byte != 0x0B || byte == 0
    }

    static func isRegular(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "["), UInt8(ascii: "]"),
            UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "/"), UInt8(ascii: "%"):
            return false
        default:
            return !isWhitespace(byte)
        }
    }

    /// One character per byte, so different names never become equal.
    func text(_ range: Range<Int>) -> String {
        var text = String.UnicodeScalarView()
        for byte in bytes[range] { text.append(Unicode.Scalar(byte)) }
        return String(text)
    }

    /// Returns nil at the end of the data.
    mutating func next() throws -> Token? {
        while position < bytes.count {
            if bytes[position] == UInt8(ascii: "%") {
                while position < bytes.count, bytes[position] != 0x0A, bytes[position] != 0x0D { position += 1 }
            } else if PDFLexer.isWhitespace(bytes[position]) {
                position += 1
            } else {
                break
            }
        }
        guard position < bytes.count else { return nil }

        let start = position
        let first = bytes[start]
        let isDoubled = start + 1 < bytes.count && bytes[start + 1] == first
        let kind: Kind
        position += 1
        switch first {
        case UInt8(ascii: "("):
            kind = .string
            var depth = 1
            while depth > 0 {
                guard position < bytes.count else { throw PDFSyntaxError(reason: "unterminated string") }
                switch bytes[position] {
                case UInt8(ascii: "\\"): position += 1  // Skips the escaped byte
                case UInt8(ascii: "("): depth += 1
                case UInt8(ascii: ")"): depth -= 1
                default: break
                }
                position += 1
            }
        case UInt8(ascii: "<") where !isDoubled:
            kind = .string
            guard let end = bytes[position...].firstIndex(of: UInt8(ascii: ">")) else {
                throw PDFSyntaxError(reason: "unterminated hexadecimal string")
            }
            position = end + 1
        case UInt8(ascii: "<"):
            kind = .dictionaryStart
            position += 1
        case UInt8(ascii: ">") where isDoubled:
            kind = .dictionaryEnd
            position += 1
        case UInt8(ascii: "["): kind = .arrayStart
        case UInt8(ascii: "]"): kind = .arrayEnd
        case UInt8(ascii: ")"), UInt8(ascii: ">"), UInt8(ascii: "{"), UInt8(ascii: "}"):
            throw PDFSyntaxError(reason: "unexpected character at byte \(start)")
        default:
            kind = first == UInt8(ascii: "/") ? .name : "+-.0123456789".utf8.contains(first) ? .number : .word
            while position < bytes.count, PDFLexer.isRegular(bytes[position]) { position += 1 }
        }
        return (kind, start..<position)
    }

    /// Call after the ID operator: moves behind the EI that ends an inline image.
    mutating func skipInlineImageData() throws {
        // EI may also occur inside the data; only the real one is followed by readable text
        func isEnd(_ index: Int) -> Bool {
            PDFLexer.isWhitespace(bytes[index]) && bytes[index + 1] == UInt8(ascii: "E") && bytes[index + 2] == UInt8(ascii: "I")
                && (index + 3 == bytes.count || PDFLexer.isWhitespace(bytes[index + 3]))
                && bytes[(index + 3)...].prefix(20).allSatisfy { (0x20...0x7E).contains($0) || PDFLexer.isWhitespace($0) }
        }
        var index = position + 1
        while index + 2 < bytes.count {
            if isEnd(index) {
                position = index + 3
                return
            }
            index += 1
        }
        throw PDFSyntaxError(reason: "unterminated inline image")
    }
}

typealias PDFEdit = (range: Range<Int>, replacement: String)

/// Returns the part of `bytes` within `range` with `edits` applied. They must be ordered and not overlap.
func applyEdits(_ edits: [PDFEdit], to bytes: [UInt8], in range: Range<Int>) -> [UInt8] {
    var result: [UInt8] = []
    var position = range.lowerBound
    for edit in edits {
        result += bytes[position..<edit.range.lowerBound]
        result += edit.replacement.utf8
        position = edit.range.upperBound
    }
    return result + bytes[position..<range.upperBound]
}

/// Finds text in rendering mode 3 (invisible) in a content stream. `isInvisible` is the mode it starts with.
/// `forms` lists the XObjects it draws and whether the mode is 3 at that point: a form inherits the mode.
func findInvisibleText(in content: [UInt8], isInvisible: Bool) throws -> (edits: [PDFEdit], forms: [(name: String, isInvisible: Bool)]) {
    var lexer = PDFLexer(content)
    var isInvisible = isInvisible
    var savedStates: [Bool] = []
    var operands: [PDFLexer.Token] = []
    var forms: [(name: String, isInvisible: Bool)] = []
    var edits: [PDFEdit] = []
    /// Removals since the last operator that sets the text position. Visible text that follows them
    /// directly is positioned by the width of the removed text, so in that case the text is kept.
    var pending: [PDFEdit] = []

    while let token = try lexer.next() {
        guard token.kind == .word else {
            operands.append(token)
            continue
        }

        let word = lexer.text(token.range)
        switch word {
        case "true", "false", "null":
            operands.append(token)
            continue
        case "q": savedStates.append(isInvisible)
        case "Q": isInvisible = savedStates.popLast() ?? isInvisible
        case "Tr": isInvisible = operands.last.flatMap { Double(lexer.text($0.range)) } == 3
        case "Do":
            if let name = operands.last { forms.append((name: lexer.text(name.range), isInvisible: isInvisible)) }
        case "ID": try lexer.skipInlineImageData()
        case "BT", "Tm", "Td", "TD", "T*":
            edits += pending
            pending = []
        case "Tj", "TJ", "'", "\"":
            var replacement = ""
            if word == "'" || word == "\"" {
                // Both also move to the next line, and " sets the word and character spacing
                edits += pending
                pending = []
                replacement = " T* "
                if word == "\"" {
                    guard operands.count == 3 else { throw PDFSyntaxError(reason: "wrong operands of a text operator") }
                    replacement = " \(lexer.text(operands[0].range)) Tw \(lexer.text(operands[1].range)) Tc T* "
                }
            }
            if isInvisible {
                let start = operands.first?.range.lowerBound ?? token.range.lowerBound
                pending.append((range: start..<token.range.upperBound, replacement: replacement))
            } else {
                pending = []
            }
        default: break
        }
        operands.removeAll(keepingCapacity: true)
    }
    return (edits + pending, forms)
}

/// The objects of a PDF file, found through its xref table.
struct PDFObjects {
    typealias Dictionary = [String: (value: Value, range: Range<Int>)]  // The range includes the key

    indirect enum Value {
        case integer(Int)
        case name(String)
        case reference(Int)
        case array([Value])
        case dictionary(Dictionary)
        case other

        var dictionary: Dictionary? {
            if case .dictionary(let dictionary) = self { return dictionary }
            return nil
        }

        func isName(_ expected: String) -> Bool {
            if case .name(let name) = self { return name == expected }
            return false
        }
    }

    struct Object {
        let value: Value
        let range: Range<Int>
        let stream: Range<Int>?
    }

    let bytes: [UInt8]
    let trailer: Range<Int>
    /// Offsets of the objects in use. Quartz may list an unused object at offset 0.
    let offsets: [Int: Int]

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        let marker = Array("startxref".utf8)
        guard let start = bytes.indices.dropLast(marker.count).last(where: { bytes[$0] == marker[0] && bytes[$0...].starts(with: marker) })
        else { throw PDFSyntaxError(reason: "no startxref") }

        var lexer = PDFLexer(bytes, at: start + marker.count)
        lexer.position = try PDFObjects.integer(&lexer)
        try PDFObjects.expect("xref", &lexer)

        var offsets: [Int: Int] = [:]
        while let token = try lexer.next(), token.kind == .number {
            lexer.position = token.range.lowerBound
            let first = try PDFObjects.integer(&lexer)
            let count = try PDFObjects.integer(&lexer)
            guard first + count <= bytes.count else { throw PDFSyntaxError(reason: "wrong xref table") }
            for index in 0..<count {
                let offset = try PDFObjects.integer(&lexer)
                _ = try PDFObjects.integer(&lexer)
                guard let type = try lexer.next() else { throw PDFSyntaxError(reason: "incomplete xref table") }
                if lexer.text(type.range) == "n", offset > 0 { offsets[first + index] = offset }
            }
        }
        // The loop has read the word "trailer"
        let (value, range) = try PDFObjects.value(&lexer)
        guard let dictionary = value.dictionary, dictionary["/Prev"] == nil, dictionary["/XRefStm"] == nil, dictionary["/Encrypt"] == nil
        else { throw PDFSyntaxError(reason: "unsupported trailer") }
        self.offsets = offsets
        trailer = range
    }

    /// Xref offsets have 10 digits; nothing read here is negative or larger.
    private static func integer(_ lexer: inout PDFLexer) throws -> Int {
        guard let token = try lexer.next(), let number = Int(lexer.text(token.range)), (0...9_999_999_999).contains(number)
        else { throw PDFSyntaxError(reason: "expected a number before byte \(lexer.position)") }
        return number
    }

    private static func expect(_ word: String, _ lexer: inout PDFLexer) throws {
        guard let token = try lexer.next(), lexer.text(token.range) == word
        else { throw PDFSyntaxError(reason: "expected '\(word)' before byte \(lexer.position)") }
    }

    private static func value(_ lexer: inout PDFLexer) throws -> (value: Value, range: Range<Int>) {
        guard let token = try lexer.next() else { throw PDFSyntaxError(reason: "unexpected end of file") }

        func nextIs(_ kind: PDFLexer.Kind) throws -> Bool {
            var ahead = lexer
            guard let next = try ahead.next() else { throw PDFSyntaxError(reason: "unexpected end of file") }
            if next.kind == kind { lexer = ahead }
            return next.kind == kind
        }

        var value = Value.other
        switch token.kind {
        case .name: value = .name(lexer.text(token.range))
        case .number:
            guard let number = Int(lexer.text(token.range)) else { break }
            value = .integer(number)
            var ahead = lexer
            if let generation = try? ahead.next(), generation.kind == .number,
                let word = try? ahead.next(), ahead.text(word.range) == "R" {
                value = .reference(number)
                lexer = ahead
            }
        case .arrayStart:
            var items: [Value] = []
            while try !nextIs(.arrayEnd) { items.append(try PDFObjects.value(&lexer).value) }
            value = .array(items)
        case .dictionaryStart:
            var entries: Dictionary = [:]
            while try !nextIs(.dictionaryEnd) {
                guard let key = try lexer.next(), key.kind == .name else { throw PDFSyntaxError(reason: "invalid dictionary") }
                let entry = try PDFObjects.value(&lexer)
                entries[lexer.text(key.range)] = (value: entry.value, range: key.range.lowerBound..<entry.range.upperBound)
            }
            value = .dictionary(entries)
        case .string, .word: break
        case .arrayEnd, .dictionaryEnd: throw PDFSyntaxError(reason: "unexpected bracket before byte \(lexer.position)")
        }
        return (value, token.range.lowerBound..<lexer.position)
    }

    /// Returns nil if there is no such object.
    func object(_ number: Int) throws -> Object? {
        guard let offset = offsets[number] else { return nil }
        var lexer = PDFLexer(bytes, at: offset)
        guard try PDFObjects.integer(&lexer) == number else { throw PDFSyntaxError(reason: "object \(number) is not at its offset") }
        _ = try PDFObjects.integer(&lexer)
        try PDFObjects.expect("obj", &lexer)
        let (value, range) = try PDFObjects.value(&lexer)
        guard let dictionary = value.dictionary, let next = try lexer.next(), lexer.text(next.range) == "stream" else {
            return Object(value: value, range: range, stream: nil)
        }

        var start = lexer.position
        if start < bytes.count, bytes[start] == 0x0D { start += 1 }
        if start < bytes.count, bytes[start] == 0x0A { start += 1 }
        guard case .integer(let length)? = try resolve(dictionary["/Length"]?.value), (0...(bytes.count - start)).contains(length)
        else { throw PDFSyntaxError(reason: "wrong length of stream \(number)") }
        lexer.position = start + length
        try PDFObjects.expect("endstream", &lexer)
        return Object(value: value, range: range, stream: start..<start + length)
    }

    func resolve(_ value: Value?) throws -> Value? {
        guard case .reference(let number)? = value else { return value }
        return try object(number)?.value
    }

    /// Resources of a page may be inherited from its parents.
    func resources(ofPage page: Dictionary) throws -> Dictionary? {
        var node: Dictionary? = page
        for _ in 0..<100 {  // Protects from a loop
            if let resources = node?["/Resources"] { return try resolve(resources.value)?.dictionary }
            node = try resolve(node?["/Parent"]?.value)?.dictionary
        }
        return nil
    }
}

/// Removes invisible text from the pages and form XObjects of a PDF written by Quartz.
/// The changed streams are added at the end with a new xref table; the rest of the file stays as it is.
/// `inflate` decompresses zlib data.
func removingInvisibleText(from data: Data, inflate: (Data) throws -> Data) throws -> Data {
    let file = try PDFObjects([UInt8](data))
    /// New contents by object number and by the mode it was drawn in, empty if nothing has changed.
    var results: [Int: [Bool: [UInt8]]] = [:]

    func process(_ number: Int, isInvisible: Bool, resources: PDFObjects.Dictionary?) throws {
        guard results[number]?[isInvisible] == nil else { return }
        results[number, default: [:]][isInvisible] = []

        guard let object = try file.object(number), let dictionary = object.value.dictionary, let stream = object.stream
        else { throw PDFSyntaxError(reason: "object \(number) is not a content stream") }
        var content = Array(file.bytes[stream])
        if let filter = try file.resolve(dictionary["/Filter"]?.value) {
            var filters = [filter]
            if case .array(let items) = filter { filters = items }
            guard filters.allSatisfy({ $0.isName("/FlateDecode") }), filters.count <= 1, dictionary["/DecodeParms"] == nil
            else { throw PDFSyntaxError(reason: "unsupported compression of stream \(number)") }
            if !filters.isEmpty { content = [UInt8](try inflate(Data(content))) }
        }

        let found = try findInvisibleText(in: content, isInvisible: isInvisible)
        if !found.edits.isEmpty {
            results[number]?[isInvisible] = applyEdits(found.edits, to: content, in: content.indices)
        }

        let xObjects = try file.resolve(resources?["/XObject"]?.value)?.dictionary
        for form in found.forms {
            guard case .reference(let formNumber)? = xObjects?[form.name]?.value,
                let formDictionary = try file.object(formNumber)?.value.dictionary,
                formDictionary["/Subtype"]?.value.isName("/Form") == true
            else { continue }
            let formResources = try file.resolve(formDictionary["/Resources"]?.value)?.dictionary
            try process(formNumber, isInvisible: form.isInvisible, resources: formResources ?? resources)
        }
    }

    for number in file.offsets.keys.sorted() {
        guard let page = try file.object(number)?.value.dictionary, page["/Type"]?.value.isName("/Page") == true,
            let contents = page["/Contents"]?.value
        else { continue }
        guard case .reference(let contentNumber) = contents else { throw PDFSyntaxError(reason: "unsupported page contents") }
        try process(contentNumber, isInvisible: false, resources: file.resources(ofPage: page))
    }

    var output = file.bytes
    var offsets = file.offsets
    for (number, variants) in results.sorted(by: { $0.key < $1.key }) {
        // A form drawn in both modes keeps the text that is visible in one of them
        guard let content = variants[false] ?? variants[true], !content.isEmpty,
            let object = try file.object(number), let dictionary = object.value.dictionary, let length = dictionary["/Length"]
        else { continue }
        // Not compressed: Quartz writes these streams again anyway
        var edits: [PDFEdit] = [(range: length.range, replacement: "/Length \(content.count)")]
        if let filter = dictionary["/Filter"] { edits.append((range: filter.range, replacement: "")) }
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }

        output += "\n".utf8
        offsets[number] = output.count
        output += "\(number) 0 obj\n".utf8
        output += applyEdits(edits, to: file.bytes, in: object.range)
        output += "\nstream\n".utf8
        output += content
        output += "\nendstream\nendobj\n".utf8
    }

    let start = output.count
    let count = (offsets.keys.max() ?? 0) + 1
    output += "xref\n0 \(count)\n0000000000 65535 f \n".utf8
    for number in 1..<max(count, 1) {
        let offset = String(offsets[number] ?? 0)
        output += String(repeating: "0", count: max(10 - offset.count, 0)).utf8
        output += "\(offset) \(offsets[number] == nil ? "65535 f" : "00000 n") \n".utf8
    }
    output += "trailer\n".utf8
    output += file.bytes[file.trailer]
    output += "\nstartxref\n\(start)\n%%EOF\n".utf8
    return Data(output)
}

// MARK: - Page Geometry

/// Placement of a source page on the output page, whose media box starts at zero and has no /Rotate.
struct PageGeometry {
    let mediaBox: CGRect
    /// nil if the whole page is visible.
    let cropBox: CGRect?
    /// From source page coordinates to output page coordinates.
    let transform: CGAffineTransform
}

/// `mediaBox` and `cropBox` are in source page coordinates, before rotation (clockwise, in degrees).
func pageGeometry(mediaBox: CGRect, cropBox: CGRect, rotation: Int) -> PageGeometry {
    let transform: CGAffineTransform
    var size = mediaBox.size
    switch ((rotation % 360) + 360) % 360 {
    case 90:
        transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: -mediaBox.minY, ty: mediaBox.maxX)
        size = CGSize(width: size.height, height: size.width)
    case 180:
        transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: mediaBox.maxX, ty: mediaBox.maxY)
    case 270:
        transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: mediaBox.maxY, ty: -mediaBox.minX)
        size = CGSize(width: size.height, height: size.width)
    default:
        transform = CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: -mediaBox.minX, ty: -mediaBox.minY)
    }

    let visible = cropBox.intersection(mediaBox)
    let isCropped = !visible.isEmpty && visible != mediaBox
    return PageGeometry(
        mediaBox: CGRect(origin: .zero, size: size),
        cropBox: isCropped ? visible.applying(transform) : nil,
        transform: transform
    )
}

func beginPage(_ geometry: PageGeometry, in pdfContext: CGContext) {
    // Boxes are passed as CFData with a CGRect inside
    func boxData(_ box: CGRect) -> NSData {
        var box = box
        return NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
    }

    var pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: boxData(geometry.mediaBox)]
    if let cropBox = geometry.cropBox {
        pageInfo[kCGPDFContextCropBox] = boxData(cropBox)
    }
    pdfContext.beginPDFPage(pageInfo as CFDictionary)
}

/// Renders a page to a bitmap for OCR. `pageBounds` has the rotated dimensions.
/// After an error a background thread may still be using `page` and `document`.
func renderPageForOCR(_ page: PDFPage, of document: PDFDocument, pageBounds: CGRect) -> Result<CGImage, PageRenderError> {
    // PDFPage.draw applies rotation automatically, so the rendered bitmap
    // will have the rotated dimensions.
    let renderScale: CGFloat = 2.0
    let renderSize = CGSize(
        width: pageBounds.width * renderScale,
        height: pageBounds.height * renderScale
    )

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

    guard let context = CGContext(
        data: nil,
        width: Int(renderSize.width),
        height: Int(renderSize.height),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
    ) else {
        return .failure(PageRenderError(reason: "unable to create a rendering context"))
    }

    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(origin: .zero, size: renderSize))
    context.scaleBy(x: renderScale, y: renderScale)

    // Render with a timeout to avoid hanging on corrupt streams (e.g. JBIG2)
    let rendered = finishesInTime {
        // PDFPage may not keep its document alive
        withExtendedLifetime(document) { page.draw(with: .mediaBox, to: context) }
    }
    guard rendered else {
        return .failure(PageRenderError(reason: "rendering timed out after \(pageRenderTimeoutSeconds)s (possibly corrupt)"))
    }

    guard let cgImage = context.makeImage() else {
        return .failure(PageRenderError(reason: "unable to create an image from the rendered page"))
    }
    return .success(cgImage)
}

/// Draws the original PDF page directly into the output PDF context.
/// This preserves the original compressed streams (JBIG2, JPEG, etc.)
/// and avoids rasterization, keeping the output file size small.
/// Returns false on timeout: `pdfContext` is then unusable and must be abandoned.
func drawOriginalPage(_ originalPage: CGPDFPage, of document: PDFDocument, pdfContext: CGContext, transform: CGAffineTransform) -> Bool {
    finishesInTime {
        pdfContext.saveGState()
        // CGContext.drawPDFPage ignores /Rotate and the media box origin, so we apply them manually.
        pdfContext.concatenate(transform)
        withExtendedLifetime(document) { pdfContext.drawPDFPage(originalPage) }
        pdfContext.restoreGState()
    }
}

/// Decompresses zlib data. On macOS "zlib" means a raw deflate stream, without the zlib header and checksum.
func inflateZlib(_ data: Data) throws -> Data {
    let bytes = [UInt8](data)
    guard bytes.count > 6, bytes[0] & 0x0F == 8, bytes[1] & 0x20 == 0 else { throw PDFSyntaxError(reason: "invalid zlib data") }
    let checksum = bytes.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    if checksum == 1 { return Data() }  // Adler-32 of no data

    let result = try NSData(data: Data(bytes[2..<bytes.count - 4])).decompressed(using: .zlib) as Data
    var a: UInt32 = 1
    var b: UInt32 = 0
    for byte in [UInt8](result) {
        a = (a + UInt32(byte)) % 65521
        b = (b + a) % 65521
    }
    guard b << 16 | a == checksum else { throw PDFSyntaxError(reason: "corrupt zlib data") }
    return result
}

/// Copies all pages of `document` and removes the invisible text, such as an old OCR layer.
/// In the result pages are not rotated and their media boxes start at zero.
func copyWithoutInvisibleText(_ document: PDFDocument) -> Result<Data, OCRError> {
    let copy = NSMutableData()
    guard let consumer = CGDataConsumer(data: copy), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
        return .failure(.ocrProcessingFailed("Failed to create PDF context"))
    }
    for pageIndex in 0..<document.pageCount {
        guard let page = document.page(at: pageIndex), let originalPage = page.pageRef else {
            return .failure(.ocrProcessingFailed("Unable to copy page \(pageIndex + 1)"))
        }
        let geometry = pageGeometry(
            mediaBox: page.bounds(for: .mediaBox), cropBox: page.bounds(for: .cropBox), rotation: page.rotation)
        beginPage(geometry, in: context)
        guard drawOriginalPage(originalPage, of: document, pdfContext: context, transform: geometry.transform) else {
            return .failure(.ocrProcessingFailed("Copying page \(pageIndex + 1) timed out after \(pageRenderTimeoutSeconds)s"))
        }
        context.endPDFPage()
    }
    context.closePDF()

    do {
        let result = try removingInvisibleText(from: copy as Data, inflate: inflateZlib)
        guard let check = suppressingStderr({ PDFDocument(data: result) }), check.pageCount == document.pageCount else {
            return .failure(.ocrProcessingFailed("Unable to remove the old text layer: the result is not a valid PDF"))
        }
        return .success(result)
    } catch {
        let reason = (error as? PDFSyntaxError)?.reason ?? error.localizedDescription
        return .failure(.ocrProcessingFailed("Unable to remove the old text layer: \(reason)"))
    }
}

/// Whether text on `page` covers at least half the width of the line at `rect`.
func hasText(on page: PDFPage, at rect: CGRect) -> Bool {
    // Select a slightly larger area, then ignore neighbouring lines
    guard let selection = page.selection(for: rect.insetBy(dx: 0, dy: -rect.height / 4)) else { return false }
    let coveredWidth = selection.selectionsByLine().reduce(CGFloat(0)) { width, line in
        let bounds = line.bounds(for: page)
        let isBlank = (line.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !isBlank, bounds.midY > rect.minY, bounds.midY < rect.maxY else { return width }
        return width + bounds.intersection(rect).width
    }
    return coveredWidth >= rect.width / 2
}

/// Throws if Vision fails. No text found is not an error.
func recognizeLines(in cgImage: CGImage) throws -> [VNRecognizedTextObservation] {
    let request = VNRecognizeTextRequest()

    if #available(macOS 13.0, *) {
        request.automaticallyDetectsLanguage = true
    }
    request.usesLanguageCorrection = true
    request.recognitionLevel = .accurate

    let requestHandler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try requestHandler.perform([request])
    return request.results ?? []
}

/// Draws recognized lines invisibly over the current page of `pdfContext`, except those that are
/// already on `existingPage` as text. Returns the text of all lines.
func addTextLayer(
    _ observations: [VNRecognizedTextObservation], pdfContext: CGContext, pageBounds: CGRect, existingPage: PDFPage? = nil, debug: Bool
) -> String {
    var extractedText = ""

    // Extract text from results
    for observation in observations {
        if let topCandidate = observation.topCandidates(1).first {
            extractedText.append(topCandidate.string + " ")
        }
    }

    // Draw invisible text layer for search/selection
    for observation in observations {
        guard let topCandidate = observation.topCandidates(1).first else { continue }
        let normalizedRect = observation.boundingBox
        let textRect = VNImageRectForNormalizedRect(normalizedRect, Int(pageBounds.size.width), Int(pageBounds.size.height))

        if debug {
            pdfContext.setStrokeColor(NSColor.orange.cgColor)
            pdfContext.stroke(textRect)
            print("Detected text: \(topCandidate.string) at \(textRect)")
        }
        if let page = existingPage, hasText(on: page, at: textRect) { continue }

        let text = topCandidate.string
        let attributedString = NSAttributedString(
            string: text,
            attributes: [
                .font: CTFontCreateWithName("Helvetica" as CFString, invisibleTextFontSize, nil),
                .foregroundColor: NSColor.black.cgColor,
            ]
        )

        let attrSize = attributedString.size()
        guard attrSize.width > 0, attrSize.height > 0 else { continue }

        pdfContext.saveGState()
        pdfContext.setTextDrawingMode(.invisible)
        let widthScale = textRect.width / attrSize.width
        let heightScale = textRect.height / attrSize.height * fontScaleX
        pdfContext.translateBy(x: textRect.origin.x, y: textRect.origin.y)
        pdfContext.scaleBy(x: widthScale, y: heightScale)
        pdfContext.setLineWidth(1.0 / max(widthScale, heightScale))

        let textPath = CGMutablePath()
        textPath.addRect(
            CGRect(
                x: 0, y: 0, width: attrSize.width,
                height: attrSize.height / fontScaleX))
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)
        let textFrame = CTFramesetterCreateFrame(
            framesetter, CFRangeMake(0, attributedString.length), textPath, nil)
        CTFrameDraw(textFrame, pdfContext)
        pdfContext.restoreGState()
    }

    return extractedText
}

func processPDF(from pdfPath: String, outputPDFPath: String, debug: Bool = false, redoOCR: Bool = false) -> Result<OCROutput, OCRError> {
    let pdfURL = URL(fileURLWithPath: pdfPath)

    guard let inputPDF = suppressingStderr({ PDFDocument(url: pdfURL) }) else {
        if debug {
            print("Error: Unable to load PDF at \(pdfPath)")
        }
        return .failure(.fileLoadFailed("Unable to load PDF"))
    }

    guard !inputPDF.isLocked else {
        return .failure(.fileLoadFailed("PDF is password-protected"))
    }

    // For redoOCR: a copy of the PDF without the old text layer, used instead of the file
    var cleanedPDF: Data?
    if pdfHasTextLayer(pdfURL: pdfURL) {
        if redoOCR {
            if debug {
                print("PDF already has a text layer. Redoing OCR.")
            }
            switch copyWithoutInvisibleText(inputPDF) {
            case .success(let data): cleanedPDF = data
            case .failure(let error): return .failure(error)
            }
        } else {
            if debug {
                print("PDF already has a text layer. Skipping.")
            }
            return .failure(.textLayerExists)
        }
    }

    if debug {
        print("Processing PDF with \(inputPDF.pageCount) page(s)...")
    }

    var allExtractedText = ""
    let pdfData = NSMutableData()
    guard let pdfConsumer = CGDataConsumer(data: pdfData) else {
        return .failure(.ocrProcessingFailed("Failed to create PDF consumer"))
    }

    var firstPageBounds = CGRect(x: 0, y: 0, width: 595, height: 842)
    if let firstPage = inputPDF.page(at: 0) {
        firstPageBounds = firstPage.bounds(for: .mediaBox)
    }

    let pdfMetaData = defaultPDFMetadata()

    guard let pdfContext = CGContext(
        consumer: pdfConsumer, mediaBox: &firstPageBounds, pdfMetaData as CFDictionary)
    else {
        return .failure(.ocrProcessingFailed("Failed to create PDF context"))
    }

    let pageCount = inputPDF.pageCount
    let openDocument = { () -> PDFDocument? in
        suppressingStderr { cleanedPDF.map { PDFDocument(data: $0) } ?? PDFDocument(url: pdfURL) }
    }
    var document = inputPDF
    if cleanedPDF != nil {
        guard let cleaned = openDocument() else { return .failure(.ocrProcessingFailed("Unable to read the PDF without its old text layer")) }
        document = cleaned
    }
    var unrecognizedPages: [UnrecognizedPage] = []

    for pageIndex in 0..<pageCount {
        let pageNumber = pageIndex + 1
        guard var page = document.page(at: pageIndex) else {
            return .failure(.ocrProcessingFailed("Unable to read page \(pageNumber)"))
        }

        let rotation = page.rotation  // 0, 90, 180, or 270
        // PDFPage.bounds returns boxes before rotation; the output page has the rotated size
        var geometry = pageGeometry(
            mediaBox: page.bounds(for: .mediaBox), cropBox: page.bounds(for: .cropBox), rotation: rotation)
        let pageBounds = geometry.mediaBox

        if debug {
            print("Processing page \(pageNumber)/\(pageCount) (rotation: \(rotation)°)...")
        }

        var cgImage: CGImage?
        var observations: [VNRecognizedTextObservation] = []
        var failureReason: String?

        switch renderPageForOCR(page, of: document, pageBounds: pageBounds) {
        case .success(let image):
            cgImage = image
        case .failure(let error):
            failureReason = error.reason
            // A stuck thread may still be using this document: continue with a fresh copy
            guard let reopened = openDocument(),
                let reopenedPage = reopened.page(at: pageIndex)
            else {
                return .failure(.ocrProcessingFailed("Unable to read page \(pageNumber) again: \(error.reason)"))
            }
            document = reopened
            page = reopenedPage
        }

        if let cgImage = cgImage {
            do {
                observations = try recognizeLines(in: cgImage)
            } catch {
                failureReason = "text recognition failed: \(error.localizedDescription)"
            }
        }

        // Without new text keep the old one: copy the page from the input
        var sourceDocument = document
        if failureReason != nil, cleanedPDF != nil, let inputPage = inputPDF.page(at: pageIndex) {
            sourceDocument = inputPDF
            page = inputPage
            geometry = pageGeometry(
                mediaBox: page.bounds(for: .mediaBox), cropBox: page.bounds(for: .cropBox), rotation: page.rotation)
        }

        let originalPage = page.pageRef
        guard originalPage != nil || cgImage != nil else {
            return .failure(.ocrProcessingFailed("Unable to copy page \(pageNumber)"))
        }

        beginPage(geometry, in: pdfContext)

        if let originalPage = originalPage {
            guard drawOriginalPage(originalPage, of: sourceDocument, pdfContext: pdfContext, transform: geometry.transform) else {
                return .failure(.ocrProcessingFailed("Copying page \(pageNumber) timed out after \(pageRenderTimeoutSeconds)s"))
            }
        } else if let cgImage = cgImage {
            pdfContext.draw(cgImage, in: pageBounds)
        }

        let existingPage = cleanedPDF == nil ? nil : page
        allExtractedText.append(
            addTextLayer(observations, pdfContext: pdfContext, pageBounds: pageBounds, existingPage: existingPage, debug: debug))

        pdfContext.endPDFPage()

        if let reason = failureReason {
            print("Warning: Page \(pageNumber) was not recognized: \(reason)")
            unrecognizedPages.append(UnrecognizedPage(number: pageNumber, reason: reason))
        }
    }

    pdfContext.closePDF()

    // Also covers a PDF without pages
    if unrecognizedPages.count == pageCount {
        let detail = unrecognizedPages.first.map { "page \($0.number): \($0.reason)" } ?? "the PDF has no pages"
        return .failure(.ocrProcessingFailed("No page could be recognized (\(detail))"))
    }

    do {
        try pdfData.write(to: URL(fileURLWithPath: outputPDFPath), options: .atomic)
        if debug {
            print("PDF saved at \(outputPDFPath)")
        }
        return .success(OCROutput(text: allExtractedText, unrecognizedPages: unrecognizedPages))
    } catch {
        if debug {
            print("Error: Failed to write PDF to file \(outputPDFPath)")
        }
        return .failure(.outputWriteFailed(error.localizedDescription))
    }
}

func recognizeText(from imagePath: String, outputPDFPath: String, debug: Bool = false) -> Result<OCROutput, OCRError> {
    guard let image = NSImage(contentsOfFile: imagePath),
        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else {
        if debug {
            print("Error: Unable to load image at \(imagePath)")
        }
        return .failure(.fileLoadFailed("Unable to load image"))
    }

    var pageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
    let scaleFactor = max(
        CGFloat(cgImage.width) / a4PortraitSize.width, CGFloat(cgImage.height) / a4PortraitSize.height)
    if scaleFactor > 1 {
        pageBounds.size.width = CGFloat(cgImage.width) / scaleFactor
        pageBounds.size.height = CGFloat(cgImage.height) / scaleFactor
    } else {
        pageBounds.size = CGSize(width: cgImage.width, height: cgImage.height)
    }

    let pdfMetaData = defaultPDFMetadata()

    let pdfData = NSMutableData()
    guard let pdfConsumer = CGDataConsumer(data: pdfData) else {
        return .failure(.ocrProcessingFailed("Failed to create PDF consumer"))
    }
    guard
        let pdfContext = CGContext(
            consumer: pdfConsumer, mediaBox: &pageBounds, pdfMetaData as CFDictionary)
    else {
        return .failure(.ocrProcessingFailed("Failed to create PDF context"))
    }

    let observations: [VNRecognizedTextObservation]
    do {
        observations = try recognizeLines(in: cgImage)
    } catch {
        return .failure(.ocrProcessingFailed("Text recognition failed: \(error.localizedDescription)"))
    }

    pdfContext.beginPage(mediaBox: &pageBounds)
    pdfContext.draw(cgImage, in: pageBounds)
    let extractedText = addTextLayer(observations, pdfContext: pdfContext, pageBounds: pageBounds, debug: debug)
    pdfContext.endPage()
    pdfContext.closePDF()

    do {
        try pdfData.write(to: URL(fileURLWithPath: outputPDFPath), options: .atomic)
        if debug {
            print("PDF saved at \(outputPDFPath)")
        }
        return .success(OCROutput(text: extractedText))
    } catch {
        if debug {
            print("Error: Failed to write PDF to file \(outputPDFPath)")
        }
        return .failure(.outputWriteFailed(error.localizedDescription))
    }
}

/// Returns nil if the output directory cannot be used; nothing is processed then.
func processBatch(inputDir: String, outputDir: String, inplace: Bool, recursive: Bool, backupDir: String?, debug: Bool, redoOCR: Bool = false) -> BatchResult? {
    var result = BatchResult()
    let fileManager = FileManager.default
    let startTime = Date()

    // Create output directory if needed (must exist before writing log file)
    var isOutputDirectory: ObjCBool = false
    if !fileManager.fileExists(atPath: outputDir, isDirectory: &isOutputDirectory) {
        do {
            try fileManager.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        } catch {
            print("Error: Failed to create output directory: \(error.localizedDescription)")
            return nil
        }
    } else if !isOutputDirectory.boolValue {
        print("Error: Output path is not a directory: \(outputDir)")
        return nil
    }

    let logPath = "\(fileManager.currentDirectoryPath)/ocr-process.log"

    logToFile("=== OCR Batch Processing Started ===", logPath: logPath)
    logToFile("Input directory: \(inputDir)", logPath: logPath)
    logToFile("Output directory: \(outputDir)", logPath: logPath)
    logToFile("Inplace mode: \(inplace)", logPath: logPath)
    logToFile("Recursive mode: \(recursive)", logPath: logPath)
    if let backup = backupDir {
        logToFile("Backup directory: \(backup)", logPath: logPath)
    }

    // Discover files
    let actualFiles = discoverFiles(in: inputDir, recursive: recursive)

    guard !actualFiles.isEmpty else {
        print("No supported files found in directory")
        logToFile("No supported files found", logPath: logPath)
        return result
    }

    logToFile("Found \(actualFiles.count) files to process", logPath: logPath)
    print("Found \(actualFiles.count) file(s) to process\n")

    // Determine output directories preserving directory structure
    let inputDirStandardized = URL(fileURLWithPath: inputDir).standardizedFileURL.path
    let relativePaths = actualFiles.map { fileURL -> String in
        let fileDirStandardized = fileURL.deletingLastPathComponent().standardizedFileURL.path
        guard fileDirStandardized.hasPrefix(inputDirStandardized) else { return "" }
        let relativePath = String(fileDirStandardized.dropFirst(inputDirStandardized.count))
        return relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
    }
    let outputRoot = URL(fileURLWithPath: outputDir).path
    let outputDirs = relativePaths.map { $0.isEmpty ? outputRoot : "\(outputRoot)/\($0)" }

    // Plan all output paths before anything is moved or written.
    // Inplace: any existing file is off limits, except the source itself (it is moved to backup first).
    // Otherwise: an output must never be one of the input files.
    let inputIdentities = Set(actualFiles.compactMap { FileIdentity(path: $0.path) })
    let isTaken = { (candidate: String, source: String) -> Bool in
        if inplace {
            return fileManager.fileExists(atPath: candidate) && !isSameFile(candidate, source)
        }
        return FileIdentity(path: candidate).map { inputIdentities.contains($0) } ?? false
    }
    let plannedOutputs = planOutputPaths(
        sources: zip(actualFiles, outputDirs).map { (path: $0.path, outputDir: $1) },
        isTaken: isTaken
    )

    // Process each file
    for (index, fileURL) in actualFiles.enumerated() {
        let fileName = fileURL.lastPathComponent
        let fileExtension = fileURL.pathExtension.lowercased()

        print("Processing \(index + 1)/\(actualFiles.count): \(fileName)")
        logToFile("Processing file \(index + 1)/\(actualFiles.count): \(fileName)", logPath: logPath)

        let relativePath = relativePaths[index]
        let fileOutputDir = outputDirs[index]
        let outputPath = plannedOutputs[index].path

        if !fileManager.fileExists(atPath: fileOutputDir) {
            do {
                try fileManager.createDirectory(atPath: fileOutputDir, withIntermediateDirectories: true)
            } catch {
                result.failed += 1
                result.errors.append((fileName, "Failed to create directory: \(error.localizedDescription)"))
                print("  Failed: Could not create output directory")
                continue
            }
        }

        // In inplace mode, check if file will be skipped before moving it
        if inplace && fileExtension == "pdf" && !redoOCR && pdfHasTextLayer(pdfURL: fileURL) {
            // File already has text layer - leave it in place, no backup needed
            result.skipped += 1
            print("  Skipped (already has text layer)")
            logToFile("Skipped \(fileName): already has text layer (left in place)", logPath: logPath)
            print("")
            continue
        }

        // Re-check in case the file appeared after planning
        if isTaken(outputPath, fileURL.path) {
            result.failed += 1
            result.errors.append((fileName, "Output would overwrite an existing file: \(outputPath)"))
            print("  Failed: Output would overwrite an existing file")
            logToFile("Failed \(fileName): output would overwrite \(outputPath)", logPath: logPath)
            print("")
            continue
        }

        if plannedOutputs[index].renamed {
            let outputName = (outputPath as NSString).lastPathComponent
            print("  Name conflict: output is named \(outputName)")
            logToFile("Name conflict: output for \(fileName) is named \(outputName)", logPath: logPath)
        }

        // In inplace mode, move file to backup before processing
        var sourceFilePath = fileURL.path
        if inplace, let backup = backupDir {
            let backupFileDir = relativePath.isEmpty ? backup : "\(backup)/\(relativePath)"
            let backupFilePath = "\(backupFileDir)/\(fileName)"
            do {
                let isFirst = !fileManager.fileExists(atPath: backup)
                try fileManager.createDirectory(atPath: backupFileDir, withIntermediateDirectories: true)
                if isFirst { print("  Created backup directory at \(backup)") }
                try fileManager.moveItem(atPath: fileURL.path, toPath: backupFilePath)
                sourceFilePath = backupFilePath
                logToFile("Backed up \(fileName) for processing", logPath: logPath)
            } catch {
                removeEmptyDirectories(from: backupFileDir, upTo: backup)
                result.failed += 1
                result.errors.append((fileName, "Failed to backup file: \(error.localizedDescription)"))
                print("  Failed: Could not backup file")
                logToFile("Failed to backup \(fileName): \(error.localizedDescription)", logPath: logPath)
                print("")
                continue
            }
        }

        // Process the file (from backup location in inplace mode, original location otherwise)
        let processResult: Result<OCROutput, OCRError>

        if fileExtension == "pdf" {
            processResult = processPDF(from: sourceFilePath, outputPDFPath: outputPath, debug: debug, redoOCR: redoOCR)
        } else {
            processResult = recognizeText(from: sourceFilePath, outputPDFPath: outputPath, debug: debug)
        }

        // Handle result
        switch processResult {
        case .success(let output):
            result.processed += 1
            print("  Successfully saved to \(outputPath)")
            logToFile("Successfully processed: \(fileName) -> \(outputPath)", logPath: logPath)

            if !output.unrecognizedPages.isEmpty {
                result.incomplete.append((fileName: fileName, pages: output.unrecognizedPageNumbers))
                print("  Warning: Page(s) \(output.unrecognizedPageNumbers) copied without recognized text")
                for page in output.unrecognizedPages {
                    logToFile("Warning: \(fileName): page \(page.number) was not recognized: \(page.reason)", logPath: logPath)
                }
            }

            // Verify quality
            if !verifyOCRQuality(text: output.text) {
                result.lowQuality += 1
                print("  Warning: Low quality OCR detected")
                logToFile("Warning: Low quality OCR for \(fileName)", logPath: logPath)
            }

        case .failure(let error):
            switch error {
            case .textLayerExists:
                // This should not happen now in inplace mode (we check before moving)
                // but keep it for non-inplace mode
                result.skipped += 1
                print("  Skipped (already has text layer)")
                logToFile("Skipped \(fileName): already has text layer", logPath: logPath)

            case .fileLoadFailed(let msg):
                result.failed += 1
                result.errors.append((fileName, "Unable to load file: \(msg)"))
                print("  Failed: Unable to load file")
                logToFile("Failed \(fileName): \(msg)", logPath: logPath)

            case .ocrProcessingFailed(let msg):
                result.failed += 1
                result.errors.append((fileName, "OCR processing failed: \(msg)"))
                print("  Failed: OCR processing failed")
                logToFile("Failed \(fileName): \(msg)", logPath: logPath)

            case .outputWriteFailed(let msg):
                result.failed += 1
                result.errors.append((fileName, "Failed to write output: \(msg)"))
                print("  Failed: Could not write output file")
                logToFile("Failed \(fileName): \(msg)", logPath: logPath)

            }

            // Return the original from the backup. moveItem fails if something is already there.
            if sourceFilePath != fileURL.path, let backup = backupDir {
                do {
                    try fileManager.moveItem(atPath: sourceFilePath, toPath: fileURL.path)
                    removeEmptyDirectories(from: (sourceFilePath as NSString).deletingLastPathComponent, upTo: backup)
                    print("  Original file was left in place")
                    logToFile("Restored \(fileName) from backup", logPath: logPath)
                } catch {
                    let message = "Original could not be moved back and is now at \(sourceFilePath): \(error.localizedDescription)"
                    result.errors.append((fileName, message))
                    print("  Warning: \(message)")
                    logToFile("Warning: \(fileName): \(message)", logPath: logPath)
                }
            }
        }

        print("")  // Blank line between files
    }

    let duration = Date().timeIntervalSince(startTime)
    logToFile("=== OCR Batch Processing Completed ===", logPath: logPath)
    logToFile("Total time: \(Int(duration)) seconds", logPath: logPath)

    // Print summary
    print("=== OCR Processing Complete ===")
    print("Processed: \(result.processed) file(s)")
    print("Skipped:   \(result.skipped) file(s) (already have text layer)")
    print("Failed:    \(result.failed) file(s)")
    if result.lowQuality > 0 {
        print("Low Quality: \(result.lowQuality) file(s) (warnings)")
    }
    if !result.incomplete.isEmpty {
        print("Incomplete:  \(result.incomplete.count) file(s) (some pages were not recognized)")
    }
    print("Total Time: \(Int(duration)) seconds")

    if !result.incomplete.isEmpty {
        print("\nFiles with unrecognized pages:")
        for (fileName, pages) in result.incomplete {
            print("  - \(fileName): page(s) \(pages)")
        }
    }

    if !result.errors.isEmpty {
        print("\nFailed files:")
        for (fileName, errorMsg) in result.errors {
            print("  - \(fileName): \(errorMsg)")
        }
    }

    print("\nLog saved to \(logPath)")

    return result
}

// MARK: - Single File Inplace Mode

/// Replaces a PDF with its OCR version and keeps the original at `backupPath`.
/// `pdfPath` must not be a symlink. On failure the original stays in its place.
func processPDFInplace(at pdfPath: String, backupPath: String, debug: Bool, redoOCR: Bool) -> Result<OCROutput, OCRError> {
    let fileManager = FileManager.default

    var info = stat()
    if lstat(backupPath, &info) == 0 {  // Unlike fileExists, also finds a broken symlink
        // A repeated run on a finished file is a skip, not an error
        if !redoOCR && pdfHasTextLayer(pdfURL: URL(fileURLWithPath: pdfPath)) { return .failure(.textLayerExists) }
        return .failure(.outputWriteFailed("Backup already exists at \(backupPath)"))
    }

    let directory = (pdfPath as NSString).deletingLastPathComponent
    let temporaryPath = "\(directory)/.macocrpdf-\(UUID().uuidString).pdf"
    defer { try? fileManager.removeItem(atPath: temporaryPath) }

    let result = processPDF(from: pdfPath, outputPDFPath: temporaryPath, debug: debug, redoOCR: redoOCR)
    guard case .success = result else { return result }

    do {
        if let permissions = try fileManager.attributesOfItem(atPath: pdfPath)[.posixPermissions] {
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporaryPath)
        }
        // moveItem fails if something is already at the destination
        try fileManager.moveItem(atPath: pdfPath, toPath: backupPath)
    } catch {
        return .failure(.outputWriteFailed(error.localizedDescription))
    }

    do {
        try fileManager.moveItem(atPath: temporaryPath, toPath: pdfPath)
    } catch {
        let reason = error.localizedDescription
        do {
            try fileManager.moveItem(atPath: backupPath, toPath: pdfPath)
        } catch {
            return .failure(.outputWriteFailed(
                "\(reason) Original could not be moved back and is now at \(backupPath): \(error.localizedDescription)"))
        }
        return .failure(.outputWriteFailed(reason))
    }
    return result
}

// MARK: - Main Entry Point

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    printUsage()
    exit(1)
}

let options: Options
do {
    options = try parseArguments(arguments)
} catch {
    print("Error: \((error as? UsageError)?.message ?? error.localizedDescription)")
    print("Run 'macocrpdf --help' for usage")
    exit(1)
}

guard let inputPath = options.input else {  // Only --help comes without input
    printUsage()
    exit(0)
}

let fileManager = FileManager.default
var isDirectory: ObjCBool = false
guard fileManager.fileExists(atPath: inputPath, isDirectory: &isDirectory) else {
    print("Error: '\(inputPath)' does not exist")
    exit(1)
}

if isDirectory.boolValue {
    // Directory mode
    let outputDir: String
    var backupDir: String?

    if options.inplace {
        guard options.output == nil else {
            print("Error: Cannot use custom output directory with --inplace flag")
            print("--inplace processes files in the original directory")
            print("Remove either the output directory or the --inplace flag")
            exit(1)
        }

        // Process in place: files stay in original directory
        // Only files that are processed get moved to backup first
        // Skipped files and subdirectories remain untouched
        backupDir = inplaceBackupDir(inputDir: inputPath)
        guard backupDir != nil else { exit(1) }
        outputDir = inputPath

    } else {
        if let customOutput = options.output {
            outputDir = customOutput
        } else {
            // Default: add -ocr suffix to input directory name
            // Resolve relative paths (like ".") to get actual directory name
            let absolutePath = (inputPath as NSString).standardizingPath
            let inputURL = URL(fileURLWithPath: absolutePath)
            let parentDir = inputURL.deletingLastPathComponent()
            let dirName = inputURL.lastPathComponent
            outputDir = parentDir.appendingPathComponent("\(dirName)-ocr").path
        }

        if isSameFile(inputPath, outputDir) {
            print("Error: Output directory is the same as the input directory")
            print("Use --inplace to replace files in the original directory (originals are backed up)")
            exit(1)
        }
    }

    guard let batchResult = processBatch(inputDir: inputPath, outputDir: outputDir, inplace: options.inplace, recursive: options.recursive, backupDir: backupDir, debug: options.debug, redoOCR: options.redoOCR) else {
        exit(1)
    }
    if batchResult.failed > 0 { exit(2) }

} else {
    // Single file mode
    if options.recursive {
        print("Error: --recursive works only with a directory")
        exit(1)
    }

    let result: Result<OCROutput, OCRError>
    let savedMessage: String
    if options.inplace {
        guard options.output == nil else {
            print("Error: Cannot use custom output file with --inplace flag")
            print("--inplace replaces the original file")
            print("Remove either the output file or the --inplace flag")
            exit(1)
        }
        // For a symlink, replace the file it points to
        let pdfPath = URL(fileURLWithPath: inputPath).resolvingSymlinksInPath().path
        guard (pdfPath as NSString).pathExtension.lowercased() == "pdf" else {
            print("Error: --inplace for a single file works only with PDF files")
            exit(1)
        }

        let backupPath = pdfPath + ".bak"
        result = processPDFInplace(at: pdfPath, backupPath: backupPath, debug: options.debug, redoOCR: options.redoOCR)
        savedMessage = "Saved to \(pdfPath), original kept as \(backupPath)"
    } else {
        let outputPDFPath = options.output ?? defaultOutputPath(forFile: inputPath)
        if isSameFile(inputPath, outputPDFPath) {
            print("Error: Output file is the same as the input file")
            print("Specify a different output path to keep the original")
            exit(1)
        }

        if (inputPath as NSString).pathExtension.lowercased() == "pdf" {
            result = processPDF(from: inputPath, outputPDFPath: outputPDFPath, debug: options.debug, redoOCR: options.redoOCR)
        } else {
            result = recognizeText(from: inputPath, outputPDFPath: outputPDFPath, debug: options.debug)
        }
        savedMessage = "Saved to \(outputPDFPath)"
    }

    // Handle result for single file mode
    switch result {
    case .success(let output):
        print("Processing complete! \(savedMessage)")
        if !output.unrecognizedPages.isEmpty {
            print("Warning: Page(s) \(output.unrecognizedPageNumbers) copied without recognized text")
        }
    case .failure(let error):
        switch error {
        case .textLayerExists:
            print("PDF already has a text layer. Skipping.")
        case .fileLoadFailed(let msg):
            print("Error: Unable to load file: \(msg)")
            exit(1)
        case .ocrProcessingFailed(let msg):
            print("Error: OCR processing failed: \(msg)")
            exit(1)
        case .outputWriteFailed(let msg):
            print("Error: Failed to write output: \(msg)")
            exit(1)
        }
    }
}
