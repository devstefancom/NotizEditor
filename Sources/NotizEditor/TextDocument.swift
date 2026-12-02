import AppKit

/// One open text file. Changes are saved automatically a moment after you stop typing, when you switch to
/// another note and when NotizEditor quits – in the file's own encoding and line endings.
@MainActor
final class TextDocument: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var url: URL
    let storage = NSTextStorage()
    let undoManager = UndoManager()
    @Published var encoding: String.Encoding
    @Published var hasBOM: Bool
    @Published var lineEnding: LineEnding
    @Published var mixedLineEndings: Bool
    @Published var syntax: Syntax
    @Published private(set) var isDirty = false
    @Published var isVertical = false
    @Published var rightToLeft = false
    /// Where you were, restored when you come back to this note.
    var selection: [NSRange] = [NSRange(location: 0, length: 0)]
    var scrollPosition: NSPoint = .zero
    private(set) var fileDate: Date?
    private var saveTimer: Timer?

    static let maximumSize = 64 * 1024 * 1024

    init(url: URL) throws {
        self.url = url
        let decoded = try Self.read(url)
        encoding = decoded.encoding
        hasBOM = decoded.hasBOM
        lineEnding = decoded.lineEnding
        mixedLineEndings = decoded.mixedLineEndings
        syntax = Syntax.detect(fileName: url.lastPathComponent)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: decoded.string)
        fileDate = Self.modificationDate(url)
    }

    var name: String { url.lastPathComponent }
    var text: String { storage.string }

    private static func read(_ url: URL, encoding: String.Encoding? = nil) throws -> DecodedText {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > maximumSize { throw DocumentError.tooLarge }
        let data = try Data(contentsOf: url)
        return try TextFile.decode(data, encoding: encoding, defaultLineEnding: AppSettings.shared.defaultLineEnding)
    }

    static func modificationDate(_ url: URL) -> Date? {
        // A fresh URL each time: a URL object keeps a value it has read once (until the next turn of the run loop), so
        // the date right after saving would be the old one. Resolved, so a note that is a symbolic link is compared by
        // its real file – the date of the link itself never changes.
        try? URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    var changedOnDisk: Bool {
        guard let date = Self.modificationDate(url) else { return false }
        return date != fileDate
    }

    var existsOnDisk: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Reads the file again – after a change outside NotizEditor, or in another encoding ("Reinterpret as").
    func reload(encoding forced: String.Encoding? = nil) throws {
        let decoded = try Self.read(url, encoding: forced)
        encoding = decoded.encoding
        hasBOM = decoded.hasBOM
        lineEnding = decoded.lineEnding
        mixedLineEndings = decoded.mixedLineEndings
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: decoded.string)
        undoManager.removeAllActions()
        fileDate = Self.modificationDate(url)
        saveTimer?.invalidate()
        isDirty = false
    }

    func textDidChange() {
        isDirty = true
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.saveAutomatically() }
        }
    }

    /// "Not Now" was answered to "Save as UTF-8?" – the automatic saving doesn't ask again after every pause in typing.
    /// Switching notes, ⌘S and quitting still ask.
    private var declinedUTF8 = false

    private func saveAutomatically() {
        if declinedUTF8, TextFile.encode(text, encoding: encoding, hasBOM: hasBOM, lineEnding: lineEnding) == nil { return }
        save()
    }

    /// The file was renamed or moved in NotizEditor.
    func moved(to newURL: URL) {
        let keepSyntax = syntax != Syntax.detect(fileName: url.lastPathComponent)
        url = newURL
        if !keepSyntax { syntax = Syntax.detect(fileName: newURL.lastPathComponent) }
    }

    /// Shown once that the folder is unavailable (see AppModel.checkExternalChanges).
    var warnedFolderMissing = false

    /// Replaces the file's content safely. A symbolic link stays a link (its target is written), and the file keeps
    /// its creation date, Finder tags and other metadata – a plain "atomic" write would create a new file each time.
    private static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let target = url.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: target.path),
              let folder = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true) else {
            try data.write(to: target, options: .atomic)
            return
        }
        defer { try? fm.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(target.lastPathComponent)
        do {
            try data.write(to: temporary)
            _ = try fm.replaceItemAt(target, withItemAt: temporary)
        } catch {
            try data.write(to: target, options: .atomic)   // e.g. a network drive that can't swap files
        }
    }

    /// True while the question "keep my version or load the changed file?" is on screen.
    private(set) static var isAskingAboutChange = false

    /// The file was changed by another program while there are unsaved changes here.
    /// Returns true if the text here should be kept (and saved over the file).
    func askKeepMyVersion() -> Bool {
        Self.isAskingAboutChange = true
        defer { Self.isAskingAboutChange = false }
        let alert = NSAlert()
        alert.messageText = L("“%@” was changed by another program.", name)
        alert.informativeText = L("Do you want to keep your version or load the changed file?")
        alert.addButton(withTitle: L("Keep My Version"))
        alert.addButton(withTitle: L("Load Changed File"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Writes the file if there are changes. Returns false if it couldn't (the reason was shown).
    /// With `ask: false` nothing is asked: a file another program has changed, or text the encoding can't hold, is left
    /// unsaved (and false is returned).
    @discardableResult
    func save(force: Bool = false, ask: Bool = true) -> Bool {
        saveTimer?.invalidate()
        guard isDirty || force else { return true }
        guard existsOnDisk || force else {
            // The whole folder is gone (drive disconnected): keep the text and try again later.
            if !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) { return false }
            // Deleted or moved away outside NotizEditor: don't bring it back silently.
            isDirty = false
            return true
        }
        // Changed by another program since it was read or saved (another editor, iCloud, Dropbox …): the automatic
        // saving must not overwrite that unasked – the other version would be lost.
        if !force, changedOnDisk {
            guard ask, !Self.isAskingAboutChange else { return false }
            if askKeepMyVersion() { return save(force: true) }
            do {
                try reload()
            } catch {
                let alert = NSAlert()
                alert.messageText = L("The file couldn't be read.")
                alert.runModal()
                return false
            }
            NotificationCenter.default.post(name: .documentReloaded, object: self)
            return true
        }
        guard var data = TextFile.encode(text, encoding: encoding, hasBOM: hasBOM, lineEnding: lineEnding) else {
            return ask ? saveWithUnsupportedCharacters() : false
        }
        if data.isEmpty, hasBOM { data = Data(TextEncodings.bom(encoding)) }
        do {
            let permissions = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            try Self.write(data, to: url)
            warnedFolderMissing = false
            if let permissions { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
            fileDate = Self.modificationDate(url)
            isDirty = false
            mixedLineEndings = false
            return true
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = L("“%@” couldn't be saved.", name)
            alert.runModal()
            return false
        }
    }

    /// The text has characters the file's encoding can't hold (an emoji in a Windows-1252 file, for example).
    private func saveWithUnsupportedCharacters() -> Bool {
        let characters = TextFile.unsupportedCharacters(in: text, encoding: encoding).map(String.init).joined(separator: " ")
        let alert = NSAlert()
        alert.messageText = L("“%@” contains characters that %@ can't store.", name, TextEncodings.name(encoding))
        alert.informativeText = L("Characters: %@\n\nSave the note as UTF-8 instead? UTF-8 can store every character and opens everywhere.", characters)
        alert.addButton(withTitle: L("Save as UTF-8"))
        alert.addButton(withTitle: L("Not Now"))
        guard alert.runModal() == .alertFirstButtonReturn else {
            saveTimer?.invalidate()
            declinedUTF8 = true
            return false
        }
        encoding = .utf8
        return save(force: true)
    }

    /// Format → Encoding: saves the same text in another encoding.
    func convert(to newEncoding: String.Encoding) {
        guard newEncoding != encoding else { return }
        if TextFile.encode(text, encoding: newEncoding, hasBOM: false, lineEnding: lineEnding) == nil {
            let alert = NSAlert()
            alert.messageText = L("Some characters can't be stored in %@.", TextEncodings.name(newEncoding))
            alert.informativeText = L("Characters: %@", TextFile.unsupportedCharacters(in: text, encoding: newEncoding)
                .map(String.init).joined(separator: " "))
            alert.runModal()
            return
        }
        encoding = newEncoding
        if !TextEncodings.supportsBOM(newEncoding) { hasBOM = false }
        // UTF-16 and UTF-32 need their mark: without it the file can't be told from binary data when it is opened again.
        else if newEncoding != .utf8 { hasBOM = true }
        isDirty = true
        save()
    }

    func setLineEnding(_ ending: LineEnding) {
        guard ending != lineEnding || mixedLineEndings else { return }
        lineEnding = ending
        isDirty = true
        save()
    }

    func setBOM(_ bom: Bool) {
        guard bom != hasBOM, TextEncodings.supportsBOM(encoding) else { return }
        hasBOM = bom
        isDirty = true
        save()
    }
}

enum DocumentError: LocalizedError {
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .tooLarge: L("The file is larger than 64 MB.")
        }
    }
}
