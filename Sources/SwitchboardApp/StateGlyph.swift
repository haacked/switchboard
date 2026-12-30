import SwiftUI
import SwitchboardCore

/// The shape that shows a session's state. The three states to act on share a solid dot and differ by color. The gray
/// states share a color and differ by shape.
struct StateMark: Hashable {
  enum Shape: Hashable {
    case dot, ring
    case symbol(String)
  }

  let shape: Shape
  /// Draws a small square at the mark's corner, because the session's agent is stopped.
  var stopped = false

  static let dot = StateMark(shape: .dot)
  static let ring = StateMark(shape: .ring)
}

extension AttentionState {
  func mark(stopped: Bool) -> StateMark {
    let shape: StateMark.Shape =
      switch self {
      case .needsYou, .readyToMerge, .canContinue: .dot
      case .working: .ring
      case .readyForReview: .symbol("smallcircle.filled.circle")
      case .waiting: .symbol("clock")
      case .done: .symbol("checkmark.circle")
      case .stale: .symbol("moon")
      case .notStarted: .symbol("circle.dashed")
      }
    return StateMark(shape: shape, stopped: stopped)
  }
}

/// A session's state mark, in a square as wide for every state so that the text beside it lines up.
struct StateGlyph: View {
  static let size: CGFloat = 12

  let state: AttentionState
  /// Marks the session's agent as stopped.
  var stopped = false

  var body: some View {
    let mark = state.mark(stopped: stopped)
    let glyph = shape(mark.shape).frame(width: Self.size, height: Self.size)
    if mark.stopped {
      glyph
        .mask {
          // The blend leaves a gap around the square. A clip shape would do it too, but `Snapshot` draws a clipped
          // symbol white.
          Rectangle().overlay(alignment: .bottomTrailing) {
            Rectangle().frame(width: 5, height: 5).blendMode(.destinationOut)
          }
          .compositingGroup()
        }
        .overlay(alignment: .bottomTrailing) {
          Rectangle().fill(Ink.secondary).frame(width: 5, height: 5).offset(x: 2, y: 2)
        }
    } else {
      glyph
    }
  }

  @ViewBuilder private func shape(_ shape: StateMark.Shape) -> some View {
    switch shape {
    case .dot:
      Circle().fill(state.color).frame(width: 8, height: 8)
    case .ring:
      Circle().trim(from: 0, to: 0.75).stroke(state.color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        .frame(width: 8.4, height: 8.4)
    case .symbol(let name):
      Image(systemName: name).font(.system(size: 10.5, weight: .medium)).foregroundStyle(state.color)
    }
  }
}
