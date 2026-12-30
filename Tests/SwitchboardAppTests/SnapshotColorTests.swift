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
