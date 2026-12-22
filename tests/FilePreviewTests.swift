import AppKit
import Carbon.HIToolbox

@MainActor func testFilePreview(_ launcher: Launcher) {
    let original = (launcher.scope, launcher.text, launcher.hits, launcher.selected)
    defer {
        launcher.previewedFile = nil
        (launcher.scope, launcher.text, launcher.hits, launcher.selected) = original
    }
    func press(_ key: Int, _ modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false,
               editor: NSTextView? = nil) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                     charactersIgnoringModifiers: "", isARepeat: repeatKey, keyCode: UInt16(key))!
        return launcher.handleFilePreview(event, editor: editor)
    }

    let file = Hit(title: "Notes.txt", path: "/tmp/Notes.txt", kind: .file)
    let folder = Hit(title: "Notes", path: "/tmp/Notes", kind: .folder)
    let app = Hit(title: "Notes", path: "/Applications/Notes.app", kind: .app)
    launcher.scope = .all
    launcher.text = "Notes"
    launcher.hits = [app, file, .google, folder]
    for index in [0, 2, -1, launcher.hits.count] {
        launcher.selected = index
        precondition(!press(kVK_Space) && launcher.previewedFile == nil)
    }
    launcher.selected = 1
    for input in ["gs", "TR", "翻译", "port", "ps", "kill", "json", "ts", "b64"] {
        launcher.text = input
        precondition(!press(kVK_Space))
    }
    launcher.text = "Notes"
    for modifiers: NSEvent.ModifierFlags in [.shift, .command, .control, .option] {
        precondition(!press(kVK_Space, modifiers))
    }
    precondition(press(kVK_Space) && launcher.previewedFile == file)
    precondition(press(kVK_Space, repeatKey: true) && launcher.previewedFile == file)
    precondition(press(kVK_DownArrow) && launcher.previewedFile == folder && launcher.selected == 3)
    precondition(press(kVK_DownArrow) && launcher.previewedFile == file)
    precondition(press(kVK_UpArrow) && launcher.previewedFile == folder)
    precondition(press(kVK_Escape) && launcher.previewedFile == nil && launcher.selected == 3)
    precondition(!press(kVK_Escape))
    launcher.scope = .files
    precondition(press(kVK_Space) && launcher.previewedFile == folder)
    precondition(press(kVK_Space) && launcher.previewedFile == nil)
    precondition(press(kVK_Space) && !press(kVK_Space, .shift) && launcher.previewedFile == nil)
    let editor = NSTextView(frame: .zero)
    editor.string = "NotesPDF"
    editor.setSelectedRange(NSRange(location: 5, length: 0))
    precondition(press(kVK_Space) && press(kVK_Space, .shift, editor: editor))
    precondition(editor.string == "Notes PDF" && launcher.previewedFile == nil)
    editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
    precondition(editor.hasMarkedText() && !press(kVK_Space, editor: editor) && launcher.previewedFile == nil)
    precondition(launcher.text == "Notes" && launcher.selected == 3)
    do { try testFilePreviewContent() }
    catch { preconditionFailure("File preview fixtures failed: \(error)") }
    print("File and folder preview, navigation and Space routing OK")
}

private func testFilePreviewContent() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let swift = root.appendingPathComponent("Example.swift")
    let source = "import Foundation\nlet message = \"你好\"\n"
    try Data(("\u{FEFF}" + source).utf8).write(to: swift)
    guard case .code(let text, let language) = FilePreviewContent.load(swift) else {
        preconditionFailure("Expected a Swift source preview")
    }
    precondition(text == source && language.lowercased() == "swift")
    let alias = root.appendingPathComponent("Link.swift")
    try files.createSymbolicLink(at: alias, withDestinationURL: swift)
    precondition(FilePreviewContent.load(alias) == .unavailable)
    precondition(FilePreviewContent.load(URL(string: "file://remote.invalid/sample.swift")!) == .unavailable)
    precondition(FilePreviewContent.load(root) == .quickLook)
    let plain = root.appendingPathComponent("Notes.txt")
    try Data("This is an ordinary note.".utf8).write(to: plain)
    precondition(FilePreviewContent.load(plain) == .quickLook)
    let json = #"{"status":"ok"}"#
    try Data(json.utf8).write(to: plain)
    precondition(FilePreviewContent.load(plain) == .code(json, "JSON"))
    try Data([65, 0, 66]).write(to: swift)
    precondition(FilePreviewContent.load(swift) == .quickLook)
    try Data([0xFF, 0xFE]).write(to: swift)
    precondition(FilePreviewContent.load(swift) == .quickLook)
    try Data(repeating: 65, count: CodeHighlight.byteLimit + 1).write(to: swift)
    precondition(FilePreviewContent.load(swift) == .quickLook)
}
