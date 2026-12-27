import AppKit
import Combine
import ImageIO
import SwitchboardCore
import UniformTypeIdentifiers

extension Attachments.Kind {
  /// The pasteboard type of an image of this kind.
  var pasteboardType: NSPasteboard.PasteboardType? {
    UTType(filenameExtension: fileExtension).map { NSPasteboard.PasteboardType($0.identifier) }
  }
}

extension MessageField {
  /// What the app still needs to know about a draft reply, or text typed on a decision or a card, once the item or the
  /// card that held it is gone.
  struct DraftSource: Codable, Equatable {
    /// The session's text, which the field starts with. Nil for a draft that an older app saved.
    var original: String?
    var label: String?
    /// The question that the text was typed on, or a permission card's tool call.
    var question: String?
    /// The GitHub comment that the draft answers.
    var url: String?
    /// Whether a post may have reached GitHub without an answer that says so.
    var mayBePosted: Bool?
  }

  /// What the field holds. MessageDrafts keeps one per target, so it outlives the view.
  final class Draft: ObservableObject {
    struct Image: Identifiable, Equatable {
      var id = UUID()
      let name: String
      let data: Data
      let thumbnail: NSImage?

      /// An image never changes under its id, and its data can be 20 MB.
      static func == (a: Image, b: Image) -> Bool { a.id == b.id }
    }

    @Published var text = ""
    @Published var images: [Image] = []
    /// What the app knows about the draft reply that this text edits, or about the decision or the card that it was
    /// typed on.
    var source: DraftSource?
    /// Why the last drop or paste left files out.
    @Published var error: String?
    /// The time of the first Esc. A second Esc within `escapeWindow` of it clears the draft.
    @Published private var armedAt: Date?
    var escapeHint: Bool { armedAt != nil }

    /// Whether the field holds images or text that the user typed. A text with no known original counts, because the
    /// app can't show that the user left it as it was. Outer blank lines don't count, because sbd posts without them.
    var isEdited: Bool {
      !images.isEmpty
        || !trimmed.isEmpty && TriageDrafts.trimBlankLines(text) != source?.original.map(TriageDrafts.trimBlankLines)
    }

    var isEmpty: Bool { trimmed.isEmpty && images.isEmpty }

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Sends the trimmed text and the images, and empties the field once sbd accepts them, unless the user
    /// changed it meanwhile. On an Operator question's ref, it answers through the item's Reply, so sbd sends the text
    /// to the Operator and not to the session's claude (Decision 49 in the notes repo's
    /// `plans/410-invisible-operator.md`).
    @MainActor func submit(_ session: String, ref: String? = nil, to model: BoardModel) {
      guard !isEmpty else { return }
      if let ref, Self.answersOperator(ref: ref) {
        answerOperator(session, ref: ref, to: model)
        return
      }
      let sent = trimmed
      let ids = images.map(\.id)
      model.send(session, sent, images: images.map { ($0.name, $0.data) }, ref: ref) { [weak self] in
        self?.clear(ifStill: sent, images: ids)
      }
    }

    /// Whether a field that answers the item with `ref` sends to the Operator. Only an ask's ref does.
    static func answersOperator(ref: String?) -> Bool { ref.map(Triage.isReportRef) == true }

    /// Sends the text as the Reply of the session's item with `ref`. It never falls back to a message to the
    /// session, so it sends nothing when the item has no Reply or the draft holds images.
    @MainActor private func answerOperator(_ session: String, ref: String, to model: BoardModel) {
      guard images.isEmpty else {
        error = "An answer to background follow-through can't carry images."
        return
      }
      let item = model.allSessions.first { $0.id == session }?.triage
      guard item?.ref == ref, let index = item?.options.firstIndex(where: { $0.action == .reply }) else {
        error = "This question is no longer open."
        return
      }
      let sent = trimmed
      model.choose(session, ref: ref, option: index + 1, action: .reply, text: sent) { [weak self] in
        self?.clear(ifStill: sent)
      }
    }

    /// Empties the text unless the user changed it after `sent` was sent, and removes the sent images.
    func clear(ifStill sent: String, images sentImages: [Image.ID] = []) {
      if trimmed == sent { text = "" }
      images.removeAll { sentImages.contains($0.id) }
      error = nil
    }

    /// Adds dropped files as `add(paths:)` does, and returns the ones it left out. `missing` holds an entry for each
    /// promised image that didn't arrive: its name, or nil when its name is unknown. `error` then names each of them
    /// after the errors of the files.
    func add(dropped urls: [URL], missing: [String?] = []) -> [URL] {
      let leftOut = add(paths: urls.map(\.path)).map { URL(fileURLWithPath: $0) }
      let notArrived = missing.map { "can't read \($0 ?? "an image"): it didn't arrive." }
      if !notArrived.isEmpty { error = ([error].compactMap { $0 } + notArrived).joined(separator: " ") }
      return leftOut
    }

    /// Adds each image file in order, and sets `error` for each file that is not one.
    /// Returns the paths it left out.
    @discardableResult
    func add(paths: [String]) -> [String] {
      attach(
        paths.map { path in
          ((path as NSString).lastPathComponent, { try Attachments.read(path: path, remaining: $0) })
        }
      ).map { paths[$0] }
    }

    /// Adds each file in order while the message stays within `Attachments.checkMessage`. It leaves out a file
    /// that fails to read or would pass a limit, and `error` names that file. The files after it still attach.
    /// A file past the count limit is not read. A file larger than the room left under the total limit is not read.
    /// Returns the indexes of the files it left out.
    @discardableResult
    private func attach(_ files: [(name: String, read: (_ remaining: Int) throws -> Data)]) -> [Int] {
      var refused: [String] = []
      var overLimit: [(reason: String, names: [String])] = []
      var leftOut: [Int] = []
      func leaveOut(_ name: String, _ error: any Error) {
        let reason = "\(error)"
        if let i = overLimit.firstIndex(where: { $0.reason == reason }) {
          overLimit[i].names.append(name)
        } else {
          overLimit.append((reason, [name]))
        }
      }
      var total = images.reduce(0) { $0 + $1.data.count }
      for (index, file) in files.enumerated() {
        leftOut.append(index)
        do {
          try Attachments.checkMessage(count: images.count + 1, total: total)
        } catch {
          leaveOut(file.name, error)
          continue
        }
        let data: Data
        do {
          data = try file.read(Attachments.totalLimit - total)
        } catch let error as Attachments.OverTotalLimit {
          leaveOut(file.name, error)
          continue
        } catch {
          refused.append("\(error)")
          continue
        }
        do {
          try Attachments.checkMessage(count: images.count + 1, total: total + data.count)
        } catch {
          leaveOut(file.name, error)
          continue
        }
        leftOut.removeLast()
        append(name: file.name, data: data)
        total += data.count
      }
      for (reason, names) in overLimit {
        refused.append("\(names.joined(separator: ", ")) \(names.count == 1 ? "isn't" : "aren't") attached: \(reason)")
      }
      error = refused.isEmpty ? nil : refused.joined(separator: " ")
      return leftOut
    }

    /// Adds the pasteboard's images and returns true, or returns false and leaves the paste to the
    /// text field. It takes file URLs when every one names an image file, and the PNG or TIFF data of
    /// each item when no item has text.
    func paste(from pasteboard: NSPasteboard) -> Bool {
      let urls = pasteboard.fileURLs
      if !urls.isEmpty {
        guard urls.allSatisfy({ Attachments.extensions.contains($0.pathExtension.lowercased()) }) else {
          return false
        }
        attach(
          urls.map { url in
            let name = url.lastPathComponent
            return (
              name,
              { remaining in
                do {
                  return try Attachments.read(path: url.path, remaining: remaining)
                } catch {
                  // The copy of a kept image holds its bytes beside its file, which a later copy or the system removes.
                  guard let data = Self.imageData(besideFile: url, on: pasteboard) else { throw error }
                  _ = try Attachments.validate(name: name, data: data)
                  return data
                }
              }
            )
          })
        return true
      }
      let items = pasteboard.pasteboardItems ?? []
      guard !items.contains(where: { $0.types.contains(.string) }) else { return false }
      let images = items.filter { $0.types.contains(.png) || $0.types.contains(.tiff) }
      guard !images.isEmpty else { return false }
      attach(images.map { item in (Self.pastedName, { _ in try Self.png(item) }) })
      return true
    }

    /// The image bytes of the item whose file URL is `file`, or nil.
    private static func imageData(besideFile file: URL, on pasteboard: NSPasteboard) -> Data? {
      let item = pasteboard.pasteboardItems?.first {
        $0.string(forType: .fileURL).flatMap(URL.init(string:))?.path == file.path
      }
      guard let item else { return nil }
      return Attachments.Kind.allCases.lazy.compactMap { $0.pasteboardType.flatMap(item.data(forType:)) }.first
    }

    /// The item's PNG data, or its TIFF data converted to PNG.
    private static func png(_ item: NSPasteboardItem) throws -> Data {
      let png =
        item.data(forType: .png)
        ?? item.data(forType: .tiff).flatMap {
          NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
        } ?? Data()
      _ = try Attachments.validate(name: pastedName, data: png)
      return png
    }

    func remove(_ id: Image.ID) {
      images.removeAll { $0.id == id }
    }

    static let escapeWindow: TimeInterval = 1

    /// Handles an Esc and returns true when it cleared the draft. A first Esc on a draft with something in it
    /// only sets `escapeHint`. The field then handles the key as it would without a draft.
    func escape(at now: Date) -> Bool {
      guard !isEmpty else {
        disarmEscape()
        return false
      }
      if let armedAt, now.timeIntervalSince(armedAt) <= Self.escapeWindow {
        text = ""
        images = []
        error = nil
        disarmEscape()
        return true
      }
      armedAt = now
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.escapeWindow) { [weak self] in
        if self?.armedAt == now { self?.disarmEscape() }
      }
      return false
    }

    /// Ends the window in which a second Esc clears the draft.
    func disarmEscape() {
      if armedAt != nil { armedAt = nil }
    }

    static let pastedName = "Pasted image.png"

    func append(id: UUID = UUID(), name: String, data: Data) {
      images.append(Image(id: id, name: name, data: data, thumbnail: Self.thumbnail(data)))
    }

    /// A small decoded copy, so that a chip or a kept draft does not keep the full image's bitmap. A kept draft draws
    /// it up to 80 points wide.
    private static func thumbnail(_ data: Data) -> NSImage? {
      let options =
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160,
          kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
      else { return nil }
      return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
  }
}
