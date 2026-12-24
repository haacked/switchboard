import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The Inbox detail of a paused session. A woken item shows a strip with the pause and Resume above its card.
@MainActor
@Suite struct PauseStripTests {
  static func woken(state: AttentionState = .needsYou) -> SessionSummary {
    var s = pausedItem("flags", state: state, woke: "CI failed")
    s.heldMessages = 2
    return s
  }

  static func detail(_ s: SessionSummary, model: BoardModel) -> HostedView {
    HostedView(TriageDetail(session: s).environmentObject(model).frame(width: 700, height: 600))
  }

  /// The card's title carries the wake note too, so the strip's note is another text.
  @Test(arguments: AttentionState.inbox)
  func theStripShowsWhyTheItemWoke(_ state: AttentionState) {
    let session = Self.woken(state: state)
    let hosted = Self.detail(session, model: offlineModel())

    let texts = hosted.elements.filter { $0.role == "AXStaticText" }
      .compactMap { $0.object.value(forKey: "accessibilityValue") as? String }
    #expect(texts.contains { $0.contains("CI failed") && $0 != session.inboxTitle }, "texts: \(texts)")
  }

  @Test func aWokenItemShowsThePauseSummary() {
    let hosted = Self.detail(Self.woken(), model: offlineModel())

    // SwiftUI exposes a selectable text as two elements.
    #expect(!hosted.staticTexts("Paused by you").isEmpty)
    #expect(hosted.staticTexts("2 messages wait for the resume").count == 1)
  }

  /// sbd refuses a merge and an enqueue on a woken item until the resume.
  @Test(arguments: AttentionState.inbox)
  func onlyAReadyToMergeItemSaysThatMergeWaits(_ state: AttentionState) {
    let line = PauseBanner.wakeLine(Self.woken(state: state))

    let refused = state == .readyToMerge ? ". Merge and Enqueue wait for the resume" : ""
    #expect(line == "Woke: CI failed\(refused)")
  }

  @Test func anItemThatAsksForAReviewSaysThatRequestReviewWaits() {
    var s = Self.woken()
    s.triage?.options = [TriageOption(label: "Request review", action: .requestReview, recommended: true)]

    #expect(PauseBanner.wakeLine(s) == "Woke: CI failed. Request review waits for the resume")
  }

  @Test func stopNowStopsAClaudeThatStillRuns() async throws {
    var running = Self.woken()
    running.claudePid = 42
    let (model, sent) = recordingModel([running])
    let hosted = Self.detail(running, model: model)

    let stop = try #require(hosted.buttons(naming: "Stop Now").first)
    #expect(stop.press())
    await sent.wait(for: "stop")

    #expect(sent.value.first { $0.op == "stop" }?.args["session"] == "flags")
  }

  @Test func aStoppedClaudeHasNoStopNow() {
    #expect(Self.detail(Self.woken(), model: offlineModel()).buttons(naming: "Stop Now").isEmpty)
  }

  @Test func theStripsResumeResumesTheSession() async throws {
    let (model, sent) = recordingModel([Self.woken()])
    let hosted = Self.detail(Self.woken(), model: model)

    let resume = try #require(hosted.buttons(naming: "Resume flags").first)
    #expect(resume.press())
    await sent.wait(for: "resume")

    #expect(sent.value.first { $0.op == "resume" }?.args["session"] == "flags")
  }

  /// `PauseDueActions` already has Resume, so a strip would show a second one.
  @Test(arguments: [PauseDue.reminder, .answer])
  func aDuePauseShowsOneResume(_ due: PauseDue) {
    let hosted = Self.detail(pausedItem("flags", state: .needsYou, due: due), model: offlineModel())

    #expect(hosted.buttons(naming: "Resume flags").count == 1)
  }

  @Test func anItemWithoutAPauseShowsNoResume() {
    #expect(Self.detail(needsItem("flags"), model: offlineModel()).buttons(naming: "Resume flags").isEmpty)
  }
}
