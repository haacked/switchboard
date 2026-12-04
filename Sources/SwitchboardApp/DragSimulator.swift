import AppKit
import UniformTypeIdentifiers

/// Drives a drag in a window for the self tests. A script cannot move the mouse without the Accessibility
/// permission. So a simulated drag asks AppKit's own drag hit test for the view under a point and calls that
/// view's drag-destination methods with a pasteboard of its own.
@MainActor
enum DragSimulator {
  /// The view that AppKit's drag hit test picks at the point in window coordinates: NSView's private
  /// `_hitTest:dragTypes:`, called on the window's frame view, which takes a pointer to the point. A real drag also
  /// offers the types that the pasteboard's types conform to, so a view that registers public.item, as SwiftUI's
  /// onDrop does, matches a file.
  static func destination(in window: NSWindow, at point: NSPoint, for board: NSPasteboard) -> NSView? {
    guard let frame = window.contentView?.superview else { return nil }
    let selector = NSSelectorFromString("_hitTest:dragTypes:")
    guard frame.responds(to: selector) else {
      FileHandle.standardError.write(Data("drag: error: AppKit has no _hitTest:dragTypes:\n".utf8))
      return nil
    }
    typealias HitTest = @convention(c) (NSView, Selector, UnsafeMutablePointer<NSPoint>, NSSet) -> NSView?
    let hitTest = unsafeBitCast(frame.method(for: selector), to: HitTest.self)
    var point = point
    let types = (board.types ?? []).map(\.rawValue)
    let supertypes = types.compactMap { UTType($0) }.flatMap { $0.supertypes.map(\.identifier) }
    return hitTest(frame, selector, &point, NSSet(array: types + supertypes))
  }

  /// The class of the view that AppKit picks at the point, and what that view would do with the drag.
  static func route(_ board: NSPasteboard, at point: NSPoint, in window: NSWindow) -> String {
    guard let target = destination(in: window, at: point, for: board) else { return "<none>" }
    let operation = target.draggingEntered(DraggingInfo(window: window, location: point, pasteboard: board))
    if target.responds(to: #selector(NSDraggingDestination.draggingExited(_:))) { target.draggingExited(nil) }
    return "targets \(type(of: target)) \(operation == .copy ? "copy" : "\(operation.rawValue)")"
  }

  /// Drops the pasteboard on the view that AppKit picks at the point, and returns that view's class, with
  /// "-refused" when the view refused the drop. Like AppKit, it skips the optional steps that the view does not
  /// implement, because NSView raises an exception for some of them.
  static func drop(_ board: NSPasteboard, at point: NSPoint, in window: NSWindow) -> String {
    guard let target = destination(in: window, at: point, for: board) else { return "<none>" }
    let info = DraggingInfo(window: window, location: point, pasteboard: board)
    let name = "\(type(of: target))"
    let implements = { (selector: Selector) in target.responds(to: selector) }
    guard !target.draggingEntered(info).isEmpty, !target.draggingUpdated(info).isEmpty,
      !implements(#selector(NSDraggingDestination.prepareForDragOperation(_:))) || target.prepareForDragOperation(info),
      target.performDragOperation(info)
    else { return "\(name)-refused" }
    if implements(#selector(NSDraggingDestination.concludeDragOperation(_:))) { target.concludeDragOperation(info) }
    if implements(#selector(NSDraggingDestination.draggingEnded(_:))) { target.draggingEnded(info) }
    return name
  }

  /// A drag from another app when `source` is nil.
  final class DraggingInfo: NSObject, NSDraggingInfo {
    let window: NSWindow?
    let location: NSPoint
    let pasteboard: NSPasteboard
    let source: Any?

    init(window: NSWindow?, location: NSPoint, pasteboard: NSPasteboard, source: Any? = nil) {
      self.source = source
      self.window = window
      self.location = location
      self.pasteboard = pasteboard
    }

    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func enumerateDraggingItems(
      options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
      searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
      using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
      let objects = pasteboard.readObjects(forClasses: classArray, options: searchOptions) ?? []
      var stop: ObjCBool = false
      for (index, object) in objects.enumerated() {
        guard let writer = object as? NSPasteboardWriting else { continue }
        block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
        if stop.boolValue { break }
      }
    }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
  }
}
