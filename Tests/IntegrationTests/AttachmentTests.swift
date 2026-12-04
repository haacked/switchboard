import Foundation
import ImageIO
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct AttachmentTests {
  /// A valid 1×1 PNG.
  static let png = Data([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49,
    0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00,
    0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
  ])

  /// The start of a JPEG. sbd sniffs only the magic bytes.
  static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])

  /// Writes the data to a file in the home's pictures folder, outside every session's folder.
  private func picture(_ sbd: Instance, _ name: String, _ data: Data = png) throws -> String {
    let dir = "\(sbd.home.path)/pictures"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = "\(dir)/\(name)"
    try data.write(to: URL(fileURLWithPath: path))
    return path
  }

  /// A session whose first turn has ended.
  private func readySession(_ sbd: Instance) throws -> SessionSummary {
    let s = try sbd.new(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    return s
  }

  /// The full paths of the files in the session's attachments folder, sorted by name.
  private func copies(_ sbd: Instance, _ id: String) -> [String] {
    let folder = sbd.home.attachmentsFolder(id)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    return names.sorted().map { "\(folder)/\($0)" }
  }

  private func name(_ path: String) -> String { (path as NSString).lastPathComponent }

  private func sentTexts(_ sbd: Instance, _ id: String) throws -> [String] {
    try sbd.events(id).filter { $0.kind == "sent" }.compactMap { $0.data["text"]?.string }
  }

  /// The message that sbd sends for the copies, by the home's path or by its real path. /tmp is a link to /private/tmp.
  private func messages(_ sbd: Instance, text: String, copies: [String]) -> Set<String> {
    let home = sbd.home.path
    let realHome = real(home)
    return [
      Attachments.message(text: text, paths: copies),
      Attachments.message(text: text, paths: copies.map { realHome + $0.dropFirst(home.count) }),
    ]
  }

  /// Waits for the sent event and the reply to the message with the copies, and returns the sent text.
  /// Claude Code attaches the images only when their paths arrive as a paste of their own.
  @discardableResult
  private func expectDelivered(_ sbd: Instance, _ id: String, text: String, copies: [String]) throws -> String {
    let accepted = messages(sbd, text: text, copies: copies)
    let sent = try #require(try sentTexts(sbd, id).last)
    #expect(accepted.contains(sent))
    try sbd.waitFor(id, "the reply to the message with images", timeout: 20) { $0.lastReply == "Done: \(sent)" }
    let paths = String(sent.split(separator: "\n").last ?? "")
    let input = (try? String(contentsOfFile: "\(sbd.home.path)/stub-input.log", encoding: .utf8)) ?? ""
    #expect(input.contains("\u{1B}[200~\(paths)\u{1B}[201~"))
    return sent
  }

  /// A request near the limit is a line of about 27 MB of base64.
  @Test func sendsAnImageAtTheLimit() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    var data = Self.png
    data.append(Data(count: Attachments.limit - data.count))
    let original = try picture(sbd, "big.png", data)

    let started = Date()
    #expect(["pasted\n", "queued\n"].contains(try sbd.sb("send", s.id, "--image", original)))
    #expect(Date().timeIntervalSince(started) < 20)
    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(try Data(contentsOf: URL(fileURLWithPath: files[0])) == data)
  }

  @Test func copiesTheImageIntoTheSessionsAttachmentsFolder() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")

    let out = try sbd.sb("send", s.id, "--image", original, "look at this")

    #expect(["pasted\n", "queued\n"].contains(out))
    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(name(files[0]).range(of: #"^[0-9]+-shot(\.png)?\.png$"#, options: .regularExpression) != nil)
    #expect(try Data(contentsOf: URL(fileURLWithPath: files[0])) == Self.png)
    #expect(try Data(contentsOf: URL(fileURLWithPath: original)) == Self.png)
  }

  @Test func repliesToTheTextAndThePathsOfTheCopies() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")

    try sbd.sb("send", s.id, "--image", original, "look at this")

    try expectDelivered(sbd, s.id, text: "look at this", copies: copies(sbd, s.id))
  }

  @Test func sendsSeveralImagesInTheOrderGiven() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let b = try picture(sbd, "b.png")
    let a = try picture(sbd, "a.png")

    try sbd.sb("send", s.id, "--image", b, "--image", a, "compare these")

    let files = copies(sbd, s.id)
    try #require(files.count == 2)
    func copy(of base: String) throws -> String {
      try #require(files.first { name($0).range(of: "^[0-9]+-\(base)\\.", options: .regularExpression) != nil })
    }
    try expectDelivered(sbd, s.id, text: "compare these", copies: [try copy(of: "b"), try copy(of: "a")])
  }

  /// The app names every pasted image the same, and the copies of one message share a timestamp.
  @Test func numbersTheCopiesOfImagesWithTheSameName() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let image = Attachments.json(name: "Pasted image.png", data: Self.png)

    _ = try sbd.client.call("send", ["session": .string(s.id), "text": "two", "images": [image, image]])

    let files = copies(sbd, s.id)
    try #require(files.count == 2)
    let first = try #require(files.first { name($0).hasSuffix("-Pasted-image.png") })
    let second = try #require(files.first { name($0).hasSuffix("-Pasted-image-2.png") })
    try expectDelivered(sbd, s.id, text: "two", copies: [first, second])
  }

  @Test func sendsAnImageWithoutText() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")

    try sbd.sb("send", s.id, "--image", original)

    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    let sent = try expectDelivered(sbd, s.id, text: "", copies: files)
    #expect(!sent.contains("\n"))
  }

  /// Only `--image` pairs right after the session are flags.
  @Test func sendsAnImageFlagAfterTheTextAsText() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")

    try sbd.sb("send", s.id, "look", "--image", original)

    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "Done: look --image \(original)" }
    #expect(copies(sbd, s.id).isEmpty)
  }

  @Test func namesTheCopyByTheKindOfItsContent() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "photo.png", Self.jpeg)

    try sbd.sb("send", s.id, "--image", original, "look")

    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(name(files[0]).range(of: #"^[0-9]+-photo(\.png)?\.jpg$"#, options: .regularExpression) != nil)
  }

  /// A 2×2 HEIC that ImageIO wrote, or nil on a machine whose ImageIO can't encode HEIC.
  static let heic: Data? = {
    guard
      let context = CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
      let image = context.makeImage()
    else { return nil }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination), data.length > 0 else { return nil }
    return data as Data
  }()

  /// Claude Code does not attach a HEIC, so sbd keeps a PNG copy.
  @Test(.enabled(if: AttachmentTests.heic != nil)) func savesAHEICAsAPNGCopy() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "photo.heic", try #require(Self.heic))

    try sbd.sb("send", s.id, "--image", original, "look")

    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(name(files[0]).range(of: #"^[0-9]+-photo\.png$"#, options: .regularExpression) != nil)
    #expect(Attachments.kind(of: try Data(contentsOf: URL(fileURLWithPath: files[0]))) == .png)
  }

  @Test func replacesCharactersOutsideTheSafeSetInTheName() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "my shot (1).png")

    try sbd.sb("send", s.id, "--image", original, "look")

    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(name(files[0]).range(of: #"^[0-9]+-my-shot--1-(\.png)?\.png$"#, options: .regularExpression) != nil)
    try expectDelivered(sbd, s.id, text: "look", copies: files)
  }

  /// A name with slashes from an API caller stays one file in the attachments folder.
  @Test func keepsANameWithSlashesInsideTheAttachmentsFolder() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)

    _ = try sbd.client.call(
      "send",
      [
        "session": .string(s.id), "text": "look",
        "images": [["name": "../../../escaped.png", "data": .string(Self.png.base64EncodedString())]],
      ])

    let files = copies(sbd, s.id)
    try #require(files.count == 1)
    #expect(try Data(contentsOf: URL(fileURLWithPath: files[0])) == Self.png)
    let strays = FileManager.default.enumerator(atPath: sbd.home.path)?.compactMap { $0 as? String } ?? []
    #expect(strays.filter { $0.hasSuffix("escaped.png") }.allSatisfy { "\(sbd.home.path)/\($0)" == files[0] })
  }

  @Test func refusesANonImageInSb() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let notes = try picture(sbd, "notes.png", Data("just some text".utf8))
    let before = try sentTexts(sbd, s.id)

    let r = try sbd.run(["send", s.id, "--image", notes, "look"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("notes.png isn't an image."))
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func refusesANonImageInSbd() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let before = try sentTexts(sbd, s.id)

    #expect(throws: APIError.self) {
      try sbd.client.call(
        "send",
        [
          "session": .string(s.id),
          "images": [["name": "x.png", "data": .string(Data("just some text".utf8).base64EncodedString())]],
        ])
    }
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func refusesDataThatIsNotBase64InSbd() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)

    #expect(throws: APIError.self) {
      try sbd.client.call(
        "send", ["session": .string(s.id), "images": [["name": "x.png", "data": "not base64 at all!"]]])
    }
    #expect(copies(sbd, s.id).isEmpty)
  }

  /// One bad image refuses the whole message, so the good one is not sent alone.
  @Test func refusesAMessageWithOneBadImageInSbd() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let before = try sentTexts(sbd, s.id)

    #expect(throws: APIError.self) {
      try sbd.client.call(
        "send",
        [
          "session": .string(s.id), "text": "look",
          "images": [
            ["name": "good.png", "data": .string(Self.png.base64EncodedString())],
            ["name": "bad.png", "data": .string(Data("text".utf8).base64EncodedString())],
          ],
        ])
    }
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  /// sbd saves the copies before the send, so a send that it then refuses must remove them.
  @Test func keepsNoCopyWhenTheSendIsRefused() throws {
    let sbd = try Instance()
    let parent = try sbd.new(name: "parent")
    let out = try sbd.sb(
      ["followup", "add", "--json", "--repo", "acme/widgets", "Fix the cache."], env: ["SB_SESSION_ID": parent.id])
    let f = try JSONCoding.decode(SessionSummary.self, from: out)

    let refused = failure(
      sbd, "send",
      ["session": .string(f.id), "text": "look", "images": [Attachments.json(name: "shot.png", data: Self.png)]])

    #expect(refused.contains("hasn't started"))
    #expect(copies(sbd, f.id).isEmpty)
  }

  @Test func refusesASymlinkInSb() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")
    let link = "\(sbd.home.path)/pictures/link.png"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: original)
    let before = try sentTexts(sbd, s.id)

    let r = try sbd.run(["send", s.id, "--image", link, "look"])

    #expect(r.status != 0)
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func refusesAnImageOverTheLimitInSb() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let big = try picture(sbd, "big.png")
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: big))
    try handle.truncate(atOffset: UInt64(Attachments.limit + 1))
    try handle.close()

    let r = try sbd.run(["send", s.id, "--image", big, "look"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("big.png is larger than 20 MB."))
    #expect(copies(sbd, s.id).isEmpty)
  }

  /// A PNG of exactly the per-image limit in the pictures folder. The file is sparse, so it costs no disk.
  private func bigPicture(_ sbd: Instance, _ name: String) throws -> String {
    let path = try picture(sbd, name)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    try handle.truncate(atOffset: UInt64(Attachments.limit))
    try handle.close()
    return path
  }

  /// The stub reads a prompt in the terminal's canonical mode, which never completes a line over 1024 bytes.
  /// This line of 20 paths is longer, so the test checks what sbd sent and not the stub's reply.
  @Test func sendsTheMostImagesAMessageCanCarry() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let names = (0..<Attachments.countLimit).map { String(format: "%02d", $0) }
    let args = try names.flatMap { ["--image", try picture(sbd, "\($0).png")] }

    try sbd.sb(["send", s.id] + args + ["look at all of these"])

    let files = copies(sbd, s.id)
    try #require(files.count == Attachments.countLimit)
    #expect(files.map(name).map { $0.split(separator: "-").last } == names.map { "\($0).png" })
    let sent = try #require(try sentTexts(sbd, s.id).last)
    #expect(messages(sbd, text: "look at all of these", copies: files).contains(sent))
  }

  @Test func refusesOneImageOverTheCountLimitInSb() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let path = try picture(sbd, "shot.png")
    let before = try sentTexts(sbd, s.id)

    let r = try sbd.run(
      ["send", s.id] + Array(repeating: ["--image", path], count: Attachments.countLimit + 1).flatMap { $0 } + ["look"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("a message can carry at most 20 images."))
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func refusesOneImageOverTheCountLimitInSbd() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let before = try sentTexts(sbd, s.id)
    let images = (0...Attachments.countLimit).map { Attachments.json(name: "\($0).png", data: Self.png) }

    let refused = failure(sbd, "send", ["session": .string(s.id), "text": "look", "images": .array(images)])

    #expect(refused.contains("a message can carry at most 20 images."))
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func refusesImagesOverTheTotalLimitInSb() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let count = Attachments.totalLimit / Attachments.limit
    let args = try (0..<count).flatMap { ["--image", try bigPicture(sbd, "big\($0).png")] }

    let r = try sbd.run(["send", s.id] + args + ["--image", try picture(sbd, "one.png"), "look"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("a message's images can total at most 100 MB."))
    #expect(copies(sbd, s.id).isEmpty)
  }

  /// The request is a line of about 140 MB of base64.
  @Test func refusesImagesOverTheTotalLimitInSbd() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let before = try sentTexts(sbd, s.id)
    let big = Self.png + Data(count: Attachments.limit - Self.png.count)
    let images =
      (0..<(Attachments.totalLimit / Attachments.limit)).map { Attachments.json(name: "big\($0).png", data: big) }
      + [Attachments.json(name: "one.png", data: Self.png)]

    let refused = failure(sbd, "send", ["session": .string(s.id), "text": "look", "images": .array(images)])

    #expect(refused.contains("a message's images can total at most 100 MB."))
    #expect(copies(sbd, s.id).isEmpty)
    #expect(try sentTexts(sbd, s.id) == before)
  }

  @Test func queuesAMessageWithImagesToAStoppedSession() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "claude to exit") { !$0.live }
    let original = try picture(sbd, "shot.png")

    let out = try sbd.sb("send", s.id, "--image", original, "look at this")

    #expect(out == "queued\n")
    try expectDelivered(sbd, s.id, text: "look at this", copies: copies(sbd, s.id))
    #expect(
      sbd.stubArgs().last == "--resume \(s.claudeSessionId) --settings \(sbd.home.claudeSettings(s.id)) --model opus")
  }

  @Test func sendsTextAloneAsBefore() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)

    try sbd.sb("send", s.id, "no images here")

    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "Done: no images here" }
    #expect(try sentTexts(sbd, s.id).last == "no images here")
    #expect(copies(sbd, s.id).isEmpty)
  }

  @Test func removingTheSessionRemovesItsAttachmentsAndKeepsTheOriginal() throws {
    let sbd = try Instance()
    let s = try readySession(sbd)
    let original = try picture(sbd, "shot.png")
    try sbd.sb("send", s.id, "--image", original, "look at this")
    try #require(copies(sbd, s.id).count == 1)

    try sbd.sb("rm", s.id)

    #expect(!FileManager.default.fileExists(atPath: sbd.home.attachmentsFolder(s.id)))
    #expect(try Data(contentsOf: URL(fileURLWithPath: original)) == Self.png)
  }

  // MARK: Reserved names

  private func operators(_ sbd: Instance) throws -> [SessionSummary] {
    try sbd.client.call("ls", as: [SessionSummary].self).filter { $0.kind == .operator }
  }

  /// A reserved name means its kind's session. A send with images creates Follow-through as a text send does.
  @Test func anImageSentToFollowThroughByNameCreatesIt() throws {
    let sbd = try Instance()
    let original = try picture(sbd, "shot.png")

    let r = try sbd.run(["send", Manager.operatorName, "--image", original, "watch"])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    let op = try #require(try operators(sbd).first)
    #expect(op.name == Manager.operatorName)
    #expect(copies(sbd, op.id).count == 1)
  }

  /// Only the user writes to the Operator chat. sbd refuses a Claude's images to it before it creates the chat.
  @Test func aConversationsImageToTheOperatorChatIsRefusedAndCreatesNoChat() throws {
    let sbd = try Instance()
    let c = try idleConversation(sbd)
    let original = try picture(sbd, "shot.png")

    let r = try sbd.run(["send", Manager.operatorChatName, "--image", original, "look"], env: inside(c.id))

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("sb send \(Manager.operatorName)"), Comment(rawValue: r.stderr))
    let chats = try sbd.client.call("ls", as: [SessionSummary].self).filter { $0.kind == .operatorChat }
    #expect(chats.isEmpty)
  }
}
