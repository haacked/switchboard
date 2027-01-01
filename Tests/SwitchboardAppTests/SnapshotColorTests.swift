import AppKit
import Foundation
import QuartzCore
import Testing

@testable import SwitchboardApp

@Suite struct SnapshotVibrancy {
  static let identity: [Float] = [
    1, 0, 0, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0,
  ]

  static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

  /// Whether `color`'s sRGB components are `expected`, to three decimal places.
  static func matches(_ color: CGColor, _ expected: [CGFloat]) -> Bool {
    let components =
      color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!.components!
    return components.count == expected.count && zip(components, expected).allSatisfy { abs($0 - $1) < 0.001 }
  }

  @Test func identityKeepsTheColor() {
    let orange = CGColor(srgbRed: 1, green: 0.55, blue: 0.16, alpha: 1)
    #expect(Self.matches(Snapshot.apply(Self.identity, to: orange), [1, 0.55, 0.16, 1]))
  }

  @Test func eachRowIsADotProductPlusItsOffset() {
    // Red takes half of green plus 0.1, green takes blue, blue takes red, and alpha stays.
    let matrix: [Float] = [
      0, 0.5, 0, 0, 0.1,
      0, 0, 1, 0, 0,
      1, 0, 0, 0, 0,
      0, 0, 0, 1, 0,
    ]
    let out = Snapshot.apply(matrix, to: CGColor(srgbRed: 0.2, green: 0.6, blue: 0.4, alpha: 1))
    #expect(Self.matches(out, [0.4, 0.4, 0.2, 1]))
  }

  @Test func clampsToTheUnitRange() {
    let matrix: [Float] = [
      2, 0, 0, 0, 0,
      0, 0, 0, 0, -1,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0,
    ]
    let out = Snapshot.apply(matrix, to: CGColor(srgbRed: 0.8, green: 0.5, blue: 0.3, alpha: 1))
    #expect(Self.matches(out, [1, 0, 0.3, 1]))
  }

  @Test func aMatrixOfTheWrongSizeKeepsTheColor() {
    let color = CGColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1)
    #expect(Snapshot.apply([1, 0, 0], to: color) == color)
  }

  /// The offsets make the output orange for any input. AppKit's sidebar matrices color a status dot the same way.
  static let orange: [Float] = [
    0, 0, 0, 0, 1,
    0, 0, 0, 0, 0.5,
    0, 0, 0, 0, 0,
    0, 0, 0, 1, 0,
  ]

  /// A color matrix filter of `type`, such as the `vibrantColorMatrix` filter that AppKit puts on sidebar layers.
  /// CAFilter is private.
  static func filter(_ type: String, _ matrix: [Float]) -> NSObject {
    let filterClass = NSClassFromString("CAFilter") as! NSObject.Type
    let filter =
      filterClass.perform(NSSelectorFromString("filterWithType:"), with: type).takeUnretainedValue() as! NSObject
    let encoding = "{CAColorMatrix=" + String(repeating: "f", count: 20) + "}"
    let value = matrix.withUnsafeBytes { NSValue(bytes: $0.baseAddress!, objCType: encoding) }
    filter.setValue(value, forKey: "inputColorMatrix")
    return filter
  }

  @MainActor @Test func recolorsAFilteredBackgroundAndPutsItBack() {
    let root = CALayer()
    let dot = CALayer()
    dot.backgroundColor = Self.white
    dot.filters = [Self.filter("vibrantColorMatrix", Self.orange)]
    root.addSublayer(dot)
    let restore = Snapshot.applyVibrancy(root)
    #expect(Self.matches(dot.backgroundColor!, [1, 0.5, 0, 1]))
    restore()
    #expect(dot.backgroundColor == Self.white)
  }

  /// SwiftUI draws a rounded rectangle's stroke in a sidebar row, such as a highlight ring, as the layer's border.
  @MainActor @Test func recolorsAFilteredBorderAndPutsItBack() {
    let root = CALayer()
    let ring = CALayer()
    ring.borderColor = Self.white
    ring.borderWidth = 2.5
    ring.filters = [Self.filter("vibrantColorMatrix", Self.orange)]
    root.addSublayer(ring)
    let restore = Snapshot.applyVibrancy(root)
    #expect(Self.matches(ring.borderColor!, [1, 0.5, 0, 1]))
    restore()
    #expect(ring.borderColor == Self.white)
  }

  /// A layer's border color defaults to black, which draws nothing while the border has no width.
  @MainActor @Test func keepsTheBorderColorOfAFilteredLayerWithoutABorder() {
    let root = CALayer()
    let dot = CALayer()
    dot.borderColor = Self.white
    dot.filters = [Self.filter("vibrantColorMatrix", Self.orange)]
    root.addSublayer(dot)
    let restore = Snapshot.applyVibrancy(root)
    #expect(dot.borderColor == Self.white)
    restore()
    #expect(dot.borderColor == Self.white)
  }

  @MainActor @Test func leavesLayersWithoutTheFilterAlone() {
    let root = CALayer()
    let child = CALayer()
    child.backgroundColor = Self.white
    root.addSublayer(child)
    let restore = Snapshot.applyVibrancy(root)
    #expect(child.backgroundColor == Self.white)
    restore()
    #expect(child.backgroundColor == Self.white)
  }

  @MainActor @Test func leavesOtherColorMatrixFiltersAlone() {
    let root = CALayer()
    let child = CALayer()
    child.backgroundColor = Self.white
    child.filters = [Self.filter("colorMatrix", Self.orange)]
    root.addSublayer(child)
    let restore = Snapshot.applyVibrancy(root)
    #expect(child.backgroundColor == Self.white)
    restore()
    #expect(child.backgroundColor == Self.white)
  }

  /// SwiftUI draws a colored symbol as a template image that the layer multiplies by the color.
  @MainActor @Test func drawsATemplateImageInItsLayersColorAndPutsItBack() throws {
    let context = try #require(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    let image = try #require(context.makeImage())
    let symbol = CALayer()
    symbol.contents = image
    symbol.setValue(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), forKey: "contentsMultiplyColor")

    let restore = Snapshot.applyVibrancy(symbol)

    let drawn = try #require(symbol.contents) as! CGImage
    let color = try #require(NSBitmapImageRep(cgImage: drawn).colorAt(x: 0, y: 0))
    #expect(color.redComponent > 0.9 && color.greenComponent < 0.2 && color.blueComponent < 0.2, "\(color)")
    restore()
    #expect(try #require(symbol.contents) as AnyObject === image)
  }

  /// A filter on the layer also keeps a multiply color out of a snapshot, as it did before.
  @MainActor @Test func keepsFilteredContentsWithAMultiplyColor() throws {
    let image = try MultiplyCase.image(MultiplyCase.gray)
    let root = CALayer()
    let symbol = CALayer()
    symbol.contents = image
    symbol.setValue(MultiplyCase.red, forKey: "contentsMultiplyColor")
    symbol.filters = [Self.filter("vibrantColorMatrix", Self.orange)]
    root.addSublayer(symbol)

    let restore = Snapshot.applyVibrancy(root)

    #expect(try #require(symbol.contents) as AnyObject === image)
    restore()
  }

  @MainActor @Test func keepsFilteredContentsThatAreNotATintedImage() throws {
    let context = try #require(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let root = CALayer()
    let symbol = CALayer()
    symbol.contents = image
    symbol.filters = [Self.filter("vibrantColorMatrix", Self.orange)]
    root.addSublayer(symbol)
    let restore = Snapshot.applyVibrancy(root)
    let applied = try #require(symbol.contents) as AnyObject
    #expect(applied === image)
    restore()
    let restored = try #require(symbol.contents) as AnyObject
    #expect(restored === image)
  }
}

/// An image one pixel high on a layer with a multiply color, and what a snapshot draws for it.
struct MultiplyCase: Sendable, CustomTestStringConvertible {
  struct Pixels: Sendable {
    let bytes: [UInt8]
    let components: Int
    let alpha: CGImageAlphaInfo
    let rgb: Bool
  }

  /// Black, mid gray, and white, each opaque.
  static let gray = Pixels(bytes: [0, 128, 255], components: 1, alpha: .none, rgb: false)
  /// White that is opaque, clear, and half transparent, as gray and premultiplied alpha.
  static let template = Pixels(bytes: [255, 255, 0, 0, 128, 128], components: 2, alpha: .premultipliedLast, rgb: false)
  static let color = Pixels(bytes: [0, 255, 0, 255], components: 4, alpha: .premultipliedLast, rgb: true)

  static let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)

  let testDescription: String
  let pixels: Pixels
  /// nil leaves the layer's default color.
  let multiply: [CGFloat]?
  /// Each pixel's premultiplied red, green, blue, and alpha from 0 to 255, or nil when the layer keeps its image.
  let expected: [[UInt8]]?

  static let all = [
    MultiplyCase(testDescription: "gray with the default color", pixels: gray, multiply: nil, expected: nil),
    MultiplyCase(testDescription: "gray with white", pixels: gray, multiply: [1, 1, 1, 1], expected: nil),
    MultiplyCase(
      testDescription: "gray with red", pixels: gray, multiply: [1, 0, 0, 1],
      expected: [[0, 0, 0, 255], [128, 0, 0, 255], [255, 0, 0, 255]]),
    MultiplyCase(
      testDescription: "gray with half transparent red", pixels: gray, multiply: [1, 0, 0, 0.5],
      expected: [[0, 0, 0, 128], [64, 0, 0, 128], [128, 0, 0, 128]]),
    MultiplyCase(
      testDescription: "gray with light blue", pixels: gray, multiply: [0.5, 0.75, 1, 1],
      expected: [[0, 0, 0, 255], [64, 96, 128, 255], [128, 191, 255, 255]]),
    MultiplyCase(
      testDescription: "a template with red", pixels: template, multiply: [1, 0, 0, 1],
      expected: [[255, 0, 0, 255], [0, 0, 0, 0], [128, 0, 0, 128]]),
    MultiplyCase(testDescription: "a color image with red", pixels: color, multiply: [1, 0, 0, 1], expected: nil),
  ]

  static func image(_ pixels: Pixels) throws -> CGImage {
    let width = pixels.bytes.count / pixels.components
    let provider = try #require(CGDataProvider(data: Data(pixels.bytes) as CFData))
    return try #require(
      CGImage(
        width: width, height: 1, bitsPerComponent: 8, bitsPerPixel: 8 * pixels.components,
        bytesPerRow: pixels.bytes.count,
        space: pixels.rgb ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGBitmapInfo(rawValue: pixels.alpha.rawValue), provider: provider, decode: nil,
        shouldInterpolate: false, intent: .defaultIntent))
  }
}

@Suite struct SnapshotMultiplyColor {
  @MainActor @Test(arguments: MultiplyCase.all)
  func drawsEachPixelTimesTheLayersColor(_ multiply: MultiplyCase) throws {
    let image = try MultiplyCase.image(multiply.pixels)
    let layer = CALayer()
    layer.contents = image
    if let c = multiply.multiply {
      layer.setValue(CGColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3]), forKey: "contentsMultiplyColor")
    }

    let restore = Snapshot.applyVibrancy(layer)

    let contents = try #require(layer.contents)
    if let expected = multiply.expected {
      let drawn = contents as! CGImage
      let data = try #require(drawn.dataProvider?.data) as Data
      for (x, pixel) in expected.enumerated() {
        let actual = Array(data[(x * 4)..<(x * 4 + 4)])
        #expect(zip(actual, pixel).allSatisfy { abs(Int($0) - Int($1)) <= 2 }, "pixel \(x) is \(actual)")
      }
    } else {
      #expect(contents as AnyObject === image)
    }
    restore()
    #expect(try #require(layer.contents) as AnyObject === image)
  }

  /// SwiftUI draws a symbol as a black image whose alpha the window server fills with the layer's color.
  @MainActor @Test(arguments: [[1, 0, 0, 1], [1, 1, 1, 1], [0, 0, 0, 1]] as [[CGFloat]])
  func fillsTheAlphaOfASwizzledImage(_ color: [CGFloat]) throws {
    let black = MultiplyCase.Pixels(
      bytes: [0, 0, 0, 255, 0, 0, 0, 0], components: 4, alpha: .premultipliedLast, rgb: true)
    let image = try MultiplyCase.image(black)
    let layer = CALayer()
    layer.frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    layer.magnificationFilter = .nearest
    layer.contents = image
    layer.setValue("AAAA", forKey: "contentsSwizzle")
    layer.setValue(
      CGColor(srgbRed: color[0], green: color[1], blue: color[2], alpha: color[3]), forKey: "contentsMultiplyColor")

    let restore = Snapshot.applyVibrancy(layer)

    let data = try #require((layer.contents as! CGImage).dataProvider?.data) as Data
    #expect(Array(data[0..<4]) == color.map { UInt8($0 * 255) })
    #expect(Array(data[4..<8]) == [0, 0, 0, 0])
    let context = try #require(
      CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    layer.render(in: context)
    let rendered = try #require(context.data).bindMemory(to: UInt8.self, capacity: 4)
    #expect((0..<4).map { rendered[$0] } == color.map { UInt8($0 * 255) })
    restore()
    #expect(try #require(layer.contents) as AnyObject === image)
    #expect(layer.value(forKey: "contentsSwizzle") as? String == "AAAA")
  }

  /// `Snapshot` draws a blended layer with `render(in:)`, which applies the multiply color by itself.
  @MainActor @Test(arguments: MultiplyCase.all)
  func aLayerRendersItsColorOnce(_ multiply: MultiplyCase) throws {
    let image = try MultiplyCase.image(multiply.pixels)
    let layer = CALayer()
    layer.frame = CGRect(x: 0, y: 0, width: image.width, height: 1)
    layer.contents = image
    layer.magnificationFilter = .nearest
    if let c = multiply.multiply {
      layer.setValue(CGColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3]), forKey: "contentsMultiplyColor")
    }
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    func rendered() throws -> [UInt8] {
      let context = try #require(
        CGContext(
          data: nil, width: image.width, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      layer.render(in: context)
      let data = try #require(context.makeImage()?.dataProvider?.data) as Data
      return Array(data.prefix(image.width * 4))
    }
    let original = try rendered()

    let restore = Snapshot.applyVibrancy(layer)

    let changed = try rendered()
    #expect(zip(original, changed).allSatisfy { abs(Int($0) - Int($1)) <= 2 }, "\(original) became \(changed)")
    restore()
    #expect(try rendered() == original)
  }
}
