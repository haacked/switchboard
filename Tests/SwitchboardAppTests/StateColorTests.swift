import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct StateColors {
  // The switch has no default, so a new state fails to build until it gets a color here.
  func expected(_ state: AttentionState, _ mode: Mode) -> RGB {
    let (light, dark) =
      switch state {
      case .needsYou: (0xff9f1c, 0xff9f1c)
      case .readyToMerge: (0x15803d, 0x5fd083)
      case .canContinue: (0x1d5fc4, 0x86b4ff)
      case .working: (0x7440c4, 0xc3a1ff)
      case .readyForReview, .waiting, .done, .stale, .notStarted: (0x5f6778, 0x929bad)
      }
    return RGB(hex: mode == .light ? light : dark)
  }

  @Test(arguments: AttentionState.allCases, Mode.allCases)
  func drawsItsColorInEachTheme(state: AttentionState, mode: Mode) {
    let color = RGB(state.color, in: mode)

    #expect(color.isClose(to: expected(state, mode)), "\(state) in \(mode) is \(color)")
  }
}

@Suite struct StateMarks {
  static let grayStates: [AttentionState] = [.readyForReview, .waiting, .done, .stale, .notStarted]

  @Test(arguments: [AttentionState.needsYou, .readyToMerge, .canContinue])
  func aStateToActOnDrawsASolidDot(state: AttentionState) {
    #expect(state.mark == .dot)
  }

  @Test func workingDrawsAnOpenRing() {
    #expect(AttentionState.working.mark == .ring)
  }

  @Test func eachGrayStateDrawsItsOwnGlyph() {
    let marks = Self.grayStates.map(\.mark)

    #expect(Set(marks).count == marks.count)
    #expect(Set(marks).isDisjoint(with: [.dot, .ring]))
  }

  @Test(arguments: AttentionState.allCases)
  func itsSymbolExists(state: AttentionState) {
    guard case .symbol(let name) = state.mark else { return }

    #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
  }

  @MainActor
  @Test(arguments: AttentionState.allCases)
  func aStoppedAgentChangesWhatTheMarkDraws(state: AttentionState) throws {
    func picture(stopped: Bool) throws -> Data {
      let host = NSHostingView(rootView: StateGlyph(state: state, stopped: stopped).padding(4))
      host.frame.size = host.fittingSize
      return try host.picture()
    }

    #expect(try picture(stopped: true) != picture(stopped: false))
  }

  @Test func aSessionWithoutAnAgentIsNotStopped() {
    var stopped = needsItem("s1", state: .waiting)
    stopped.live = false
    var running = stopped
    running.live = true
    var docketReview = stopped
    docketReview.cwd = ""
    var notStarted = stopped
    notStarted.followup = Followup(prompt: "p")

    #expect(SessionRow.agentStopped(stopped))
    #expect(!SessionRow.agentStopped(running))
    #expect(!SessionRow.agentStopped(docketReview))
    #expect(!SessionRow.agentStopped(notStarted))
    #expect(SessionRow.agentStatus(stopped).hasSuffix("is stopped"))
    #expect(SessionRow.agentStatus(running).hasSuffix("is running"))
    #expect(SessionRow.agentStatus(docketReview) == "docket review")
    #expect(SessionRow.agentStatus(notStarted) == "not started")
  }
}
