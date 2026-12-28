import Foundation

#if !os(Linux)
  import ImageIO
  import UniformTypeIdentifiers
#endif

/// Images that a message carries. A client reads the image, and sbd keeps a
/// copy in the session's attachments folder. The message ends with a line of
/// the copies' paths, which Claude Code attaches when they arrive as a paste
/// of their own.
public enum Attachments {
  public static let limit = 20 * 1024 * 1024
  /// The most images one message carries. The app and `sb` hold every image of a message in memory and send
  /// them in one request.
  public static let countLimit = 20
  public static let totalLimit = 100 * 1024 * 1024
  public static let extensions = Set(Kind.allCases.map(\.rawValue)).union(["jpg"])

  public enum Kind: String, CaseIterable, Sendable {
    case png, jpeg, gif, webp, heic

    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
  }

  /// The image kind that the data's first bytes name, or nil.
  public static func kind(of data: Data) -> Kind? {
    let b = [UInt8](data.prefix(12))
    func ascii(_ range: Range<Int>) -> String? {
      b.count >= range.upperBound ? String(bytes: b[range], encoding: .ascii) : nil
    }
    if b.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
    if b.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
    if ascii(0..<6) == "GIF87a" || ascii(0..<6) == "GIF89a" { return .gif }
    if ascii(0..<4) == "RIFF", ascii(8..<12) == "WEBP" { return .webp }
    let heifBrands: Set<String> = ["heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1"]
    if ascii(4..<8) == "ftyp", let brand = ascii(8..<12), heifBrands.contains(brand) { return .heic }
    return nil
  }

  /// One image of a `send` request.
  public static func json(name: String, data: Data) -> JSON {
    ["name": .string(name), "data": .string(data.base64EncodedString())]
  }

  private static func tooLarge(_ name: String) -> APIError {
    APIError("\(name) is larger than \(limit / 1024 / 1024) MB.")
  }

  private static var totalText: String { "a message's images can total at most \(totalLimit / 1024 / 1024) MB." }

  /// `read` throws this when a file is larger than the room left in the message.
  public struct OverTotalLimit: Error, CustomStringConvertible {
    public var description: String { Attachments.totalText }
  }

  /// Refuses a message of more than `countLimit` images or more than `totalLimit` bytes of them.
  public static func checkMessage(count: Int, total: Int) throws {
    guard count <= countLimit else { throw APIError("a message can carry at most \(countLimit) images.") }
    guard total <= totalLimit else { throw APIError(totalText) }
  }

  /// Checks the name's extension, the size, and the content.
  public static func validate(name: String, data: Data) throws -> Kind {
    guard data.count <= limit else { throw tooLarge(name) }
    let ext = (name as NSString).pathExtension.lowercased()
    guard extensions.contains(ext), let kind = kind(of: data) else { throw APIError("\(name) isn't an image.") }
    return kind
  }

  /// Reads an image file. It refuses a symlink, anything but a regular file,
  /// and a file over the limit or over `remaining` bytes before reading it.
  /// O_NONBLOCK keeps a FIFO from blocking the open.
  public static func read(path: String, remaining: Int = totalLimit) throws -> Data {
    let name = (path as NSString).lastPathComponent
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ELOOP { throw APIError("\(name) is a symlink.") }
      throw APIError("can't read \(name): \(UnixSocket.errnoText())")
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw APIError("can't read \(name): \(UnixSocket.errnoText())") }
    guard info.st_mode & S_IFMT == S_IFREG else { throw APIError("\(name) isn't an image.") }
    guard info.st_size <= limit else { throw tooLarge(name) }
    guard info.st_size <= remaining else { throw OverTotalLimit() }
    let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    _ = try validate(name: name, data: data)
    return data
  }

  /// Converts a HEIC image to PNG. Claude Code does not attach HEIC files.
  /// The PNG's pixels are upright. A camera HEIC stores a portrait photo as
  /// landscape pixels and an orientation, and the model reads only pixels.
  public static func png(fromHEIC data: Data) throws -> Data {
    #if os(Linux)
      throw APIError("can't convert the HEIC image on Linux.")
    #else
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        let image = CGImageSourceCreateThumbnailAtIndex(
          source, 0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
          ] as CFDictionary)
      else { throw APIError("can't read the HEIC image.") }
      let out = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
        throw APIError("can't convert the HEIC image.")
      }
      CGImageDestinationAddImage(destination, image, nil)
      guard CGImageDestinationFinalize(destination) else { throw APIError("can't convert the HEIC image.") }
      return out as Data
    #endif
  }

  /// The path with a backslash before each shell special ASCII character and each whitespace character, as a
  /// terminal escapes a dropped file's path. Claude Code, a shell, and `split` all read it back as the path when the
  /// path holds no control character. sbd names its copies without them. A terminal drop refuses them.
  public static func escapedPath(_ path: String) -> String {
    var out = String.UnicodeScalarView()
    for scalar in path.unicodeScalars {
      if escapes(scalar) { out.append("\\") }
      out.append(scalar)
    }
    return String(out)
  }

  private static let shellSpecials = Set(##" !"#$&'()*;<>?[\]^`{|}~"##.unicodeScalars)
  /// Claude Code keeps a backslash before a character that JavaScript's `.` does not match. A shell drops a
  /// backslash and a new line together.
  private static let lineTerminators: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]

  private static func escapes(_ scalar: Unicode.Scalar) -> Bool {
    shellSpecials.contains(scalar) || (scalar.properties.isWhitespace && !lineTerminators.contains(scalar))
  }

  /// The text, then a line of the paths, each escaped by `escapedPath` and separated by a space.
  public static func message(text: String, paths: [String]) -> String {
    let line = paths.map(escapedPath).joined(separator: " ")
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if line.isEmpty { return text }
    return text.isEmpty ? line : "\(text)\n\(line)"
  }

  /// The message's text, with the new line that ends it, and its last line,
  /// when every path on that line is in `folder`. Otherwise nil.
  public static func split(_ message: String, folder: String) -> (text: String, paths: String)? {
    let cut = message.lastIndex(of: "\n").map { message.index(after: $0) } ?? message.startIndex
    let line = String(message[cut...])
    let prefix = folder.hasSuffix("/") ? folder : folder + "/"
    let paths = unescapedPaths(line)
    let inside = { (path: String) in path.hasPrefix(prefix) && !path.split(separator: "/").contains("..") }
    guard !paths.isEmpty, paths.allSatisfy(inside) else { return nil }
    return (String(message[..<cut]), line)
  }

  /// Splits the line at each space that no backslash escapes.
  public static func unescapedPaths(_ line: String) -> [String] {
    var paths: [String] = []
    var current = String.UnicodeScalarView()
    var escaped = false
    for c in line.unicodeScalars {
      if escaped {
        current.append(c)
        escaped = false
      } else if c == "\\" {
        escaped = true
      } else if c == " " {
        if !current.isEmpty { paths.append(String(current)) }
        current.removeAll()
      } else {
        current.append(c)
      }
    }
    if !current.isEmpty { paths.append(String(current)) }
    return paths
  }
}
