import Foundation
import ImageIO
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct HEICAttachmentTests {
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
  @Test(.enabled(if: HEICAttachmentTests.heic != nil)) func savesAHEICAsAPNGCopy() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let original = "\(sbd.home.path)/photo.heic"
    try #require(Self.heic).write(to: URL(fileURLWithPath: original))

    try sbd.sb("send", s.id, "--image", original, "look")

    let folder = sbd.home.attachmentsFolder(s.id)
    let files = try FileManager.default.contentsOfDirectory(atPath: folder)
    try #require(files.count == 1)
    #expect(files[0].range(of: #"^[0-9]+-photo\.png$"#, options: .regularExpression) != nil)
    #expect(Attachments.kind(of: try Data(contentsOf: URL(fileURLWithPath: "\(folder)/\(files[0])"))) == .png)
  }
}
