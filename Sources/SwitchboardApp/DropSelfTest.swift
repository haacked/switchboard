import AppKit
import SwitchboardCore

#if DEBUG
  /// A scripted check of drops and pastes on the message field, run by `bin/test-gui`. SB_DROP_TEST=<folder>
  /// writes image files, a text file, and a folder there. It then drops sets of them on the Inbox message field of
  /// the session that SB_INBOX focused, first without focus and then with it. Each drop
  /// goes through `DragSimulator` at the field's center. Each step logs the draft's chips, error, and text to
  /// standard error. The last step clicks Send, and the app quits at the end.
  ///
  /// SB_TERMINAL_DROP_TEST=<folder> writes `a b.png` and `c(1).png` there and waits for the terminals of the session
  /// that SB_SELECT selected. It logs the view that AppKit's drag hit test picks in the Claude pane's left margin, over
  /// its copy button when one shows, and at the shell pane's center. It then drops both files at the Claude pane's
  /// center, logs the view that took the drop, and quits.
  @MainActor
  enum DropSelfTest {
    static func start(_ model: BoardModel) {
      let env = ProcessInfo.processInfo.environment
      guard let folder = env["SB_DROP_TEST"], let session = env["SB_INBOX"] else { return }
      Task { @MainActor in
        if let field = await DraftSelfTest.waitForField(model, session),
          let draft = DraftSelfTest.draft(model, session)
        {
          do {
            try await run(field, draft, folder: folder)
          } catch {
            log("error: \(error)")
          }
        }
        log("done")
        NSApp.terminate(nil)
      }
    }

    static func startTerminalDrop(_ model: BoardModel) {
      guard let folder = ProcessInfo.processInfo.environment["SB_TERMINAL_DROP_TEST"] else { return }
      Task { @MainActor in
        do {
          try await dropOnTerminal(model, folder: folder)
        } catch {
          log("error: \(error)")
        }
        log("done")
        NSApp.terminate(nil)
      }
    }

    private static func dropOnTerminal(_ model: BoardModel, folder: String) async throws {
      let names = ["a b.png", "c(1).png"]
      for name in names { try png.write(to: URL(fileURLWithPath: "\(folder)/\(name)")) }
      let files = pasteboard(names.map { URL(fileURLWithPath: "\(folder)/\($0)") as NSURL })
      log("folder \(files.fileURLs.first?.deletingLastPathComponent().path ?? "<none>")")
      await TerminalSelfTest.waitForAttach(model)
      let panes = TerminalSelfTest.panes().compactMap(PaddedTerminalView.containing)
      guard let claude = panes.first, let window = claude.window else { return log("no terminal pane") }
      // A paste before tmux passes on the stand-in's bracketed paste mode would arrive without its brackets.
      for _ in 0..<100 where !claude.terminal.terminalStateSnapshot().bracketedPasteMode { await pause() }
      log("bracketed paste: \(claude.terminal.terminalStateSnapshot().bracketedPasteMode)")
      func target(_ name: String, at point: NSPoint) {
        let view = DragSimulator.destination(in: window, at: point, for: files)
        log("\(name): \(view.map { "\(type(of: $0))" } ?? "<none>")")
      }
      let frame = claude.convert(claude.bounds, to: nil)
      target("left margin", at: NSPoint(x: frame.minX + 4, y: frame.midY))
      if let button = claude.copyOverlay?.button, button.window != nil, !button.isHidden {
        target("copy button", at: center(of: button))
      } else {
        log("copy button: none")
      }
      if panes.count > 1 { target("shell pane", at: center(of: panes[1])) } else { log("shell pane: none") }
      log("claude pane: \(DragSimulator.drop(files, at: center(of: claude), in: window))")
      log("first responder is the terminal: \(window.firstResponder === claude.terminal)")
      try? await Task.sleep(for: .seconds(1))
    }

    private static func run(_ field: NSTextField, _ draft: MessageField.Draft, folder: String) async throws {
      let numbered = (1...(Attachments.countLimit + 2)).map { String(format: "n%02d.png", $0) }
      for name in ["a.png", "b.jpg", "c.gif", "d.png", "e.png"] + numbered {
        try png.write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
      }
      try Data("just some text".utf8).write(to: URL(fileURLWithPath: "\(folder)/notes.txt"))
      try FileManager.default.createDirectory(atPath: "\(folder)/shots", withIntermediateDirectories: true)
      let files = { (names: [String]) in pasteboard(names.map { URL(fileURLWithPath: "\(folder)/\($0)") as NSURL }) }

      func step(_ name: String, typed: String = "", _ drags: [NSPasteboard]) async {
        draft.text = typed
        draft.images = []
        draft.error = nil
        await pause()
        var targets: [String] = []
        for board in drags {
          targets.append(drop(board, on: field))
          await pause()
        }
        log(
          "\(name): targets \(targets.joined(separator: " ")) | chips \(chips(draft)) | error \(draft.error ?? "")"
            + " | text \(field.stringValue)")
      }

      await step("two", [files(["a.png", "b.jpg"])])
      await step("three", [files(["a.png", "b.jpg", "c.gif"])])
      await step("five", [files(["e.png", "a.png", "d.png", "b.jpg", "c.gif"])])
      await step("two drags", [files(["a.png"]), files(["b.jpg", "c.gif"])])
      await step("mixed", [files(["a.png", "notes.txt", "b.jpg"])])
      await step("folder", [files(["a.png", "shots"])])
      await step("over the count limit", [files(numbered)])

      field.window?.makeFirstResponder(nil)
      await pause()
      click(at: field)
      await pause()
      log("a click focuses the field: \(field.currentEditor() != nil)")
      let editor = field.currentEditor() as? NSTextView
      let typesLog = { (when: String) in
        log(
          "editor types \(when): \((editor?.registeredDraggedTypes ?? []).map(\.rawValue).sorted().joined(separator: " "))"
        )
      }
      typesLog("after a click")
      for character in "typed" {
        editor?.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause()
      }
      typesLog("after typing")
      draft.text = "set by code"
      await pause()
      typesLog("after the draft changed")
      let other = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false
      )
      other.isReleasedWhenClosed = false
      other.makeKeyAndOrderFront(nil)
      await pause()
      field.window?.makeKeyAndOrderFront(nil)
      other.close()
      await pause()
      typesLog("after another window was key")
      await step("focused one", [files(["a.png"])])
      await step("focused two", [files(["a.png", "b.jpg"])])
      await step("typed then three", typed: "look at these", [files(["a.png", "b.jpg", "c.gif"])])
      await step("focused two drags", [files(["a.png"]), files(["b.jpg", "c.gif"])])
      await step("file with its text", [fileWithText("\(folder)/a.png")])
      log("promise drag: \(route(thumbnailDrag().board, on: field))")
      await step("text drag", typed: "look ", [pasteboard(["at this" as NSString])])
      await step("link drag", typed: "see ", [link("https://example.com/a.png")])

      field.window?.makeFirstResponder(nil)
      await pause()
      typesLog("after focus left")
      field.window?.makeFirstResponder(field)
      await pause()

      draft.images = []
      let items = (0..<3).map { _ in
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        return item
      }
      log("paste of three handled \(draft.paste(from: pasteboard(items))) | chips \(chips(draft))")

      draft.images = []
      draft.add(paths: ["\(folder)/a.png"])
      await pause()
      let oneChip = field.convert(field.bounds, to: nil).minY
      draft.add(paths: numbered.prefix(Attachments.countLimit - 1).map { "\(folder)/\($0)" })
      await pause()
      log("field moved with \(draft.images.count) chips: \(field.convert(field.bounds, to: nil).minY - oneChip)")
      Snapshot.write(to: "\(folder)/chips.png")

      await step("remove setup", [files(["a.png", "b.jpg", "c.gif"])])
      if let middle = draft.images.first(where: { $0.name == "b.jpg" }) { draft.remove(middle.id) }
      log("after removing b.jpg: chips \(chips(draft))")

      await step("send", typed: "look at these", [files(["a.png", "b.jpg", "c.gif"])])
      // The Send button follows the field in an HStack with the default spacing of 8 points.
      let frame = field.convert(field.bounds, to: nil)
      if let window = field.window {
        TerminalSelfTest.click(at: NSPoint(x: frame.maxX + 28, y: frame.midY), in: window)
      }
      for _ in 0..<100 where !draft.images.isEmpty { try? await Task.sleep(for: .seconds(0.1)) }
      log("after send: chips \(chips(draft)) | text \(draft.text)")
    }

    /// Sends a left click at the view's center through its window, as a click of the mouse arrives.
    private static func click(at view: NSView) {
      guard let window = view.window else { return }
      TerminalSelfTest.click(at: center(of: view), in: window)
    }

    private static func chips(_ draft: MessageField.Draft) -> String { draft.images.map(\.name).joined(separator: " ") }

    private static func pasteboard(_ objects: [NSPasteboardWriting]) -> NSPasteboard {
      let board = NSPasteboard(name: NSPasteboard.Name("droptest-\(UUID().uuidString)"))
      board.clearContents()
      board.writeObjects(objects)
      return board
    }

    /// A file dragged from an app that also puts the file's path on the pasteboard as text.
    private static func fileWithText(_ path: String) -> NSPasteboard {
      let item = NSPasteboardItem()
      item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
      item.setString(path, forType: .string)
      return pasteboard([item])
    }

    /// A drag that offers its file only as a promise, as the screenshot thumbnail does. AppKit fulfills a promise
    /// only during a real drag, so the step checks which view takes the drag and does not drop it.
    private static func thumbnailDrag() -> (board: NSPasteboard, promise: Promise) {
      let promise = Promise()
      return (pasteboard([NSFilePromiseProvider(fileType: "public.png", delegate: promise)]), promise)
    }

    private final class Promise: NSObject, NSFilePromiseProviderDelegate {
      func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "Screenshot.png"
      }
      func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
      ) { completionHandler(nil) }
    }

    /// The class of the view that AppKit picks under the field's center, and what that view would do with the drag.
    private static func route(_ board: NSPasteboard, on field: NSTextField) -> String {
      guard let window = field.window else { return "<no window>" }
      return DragSimulator.route(board, at: center(of: field), in: window)
    }

    /// A link dragged from a browser: its URL, and its text.
    private static func link(_ string: String) -> NSPasteboard {
      let item = NSPasteboardItem()
      item.setString(string, forType: .URL)
      item.setString(string, forType: .string)
      return pasteboard([item])
    }

    /// Drops the pasteboard on the view that AppKit picks under the field's center, and returns that view's
    /// class, with "-refused" when the view refused the drop.
    private static func drop(_ board: NSPasteboard, on field: NSTextField) -> String {
      guard let window = field.window else { return "<no window>" }
      return DragSimulator.drop(board, at: center(of: field), in: window)
    }

    private static func center(of view: NSView) -> NSPoint {
      view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    private static func pause() async { try? await Task.sleep(for: .seconds(0.3)) }

    private static func log(_ text: String) { FileHandle.standardError.write(Data("droptest: \(text)\n".utf8)) }

    /// A valid 1×1 PNG.
    static let png = Data([
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00,
      0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49,
      0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00,
      0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ])
  }
#endif
