import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The characters that a `script` proposal refuses, because the user's card can't show them.
@Suite struct LocalStartHiddenTextTests {
  private enum Field: String, CaseIterable, CustomTestStringConvertible { case command, reason }

  private static let refusal =
    "the command or the reason holds a right-to-left override, a zero-width character, or a line or paragraph separator. The user's card can't show those, so a proposed script has none"

  /// Proposes a script whose `field` holds the text, and returns how many `script` cards are then open.
  private func propose(_ text: String, in field: Field) throws -> Int {
    var open = 0
    try withService { service, _ in
      let schedule = try ScheduleRequest(
        every: "30m", prompt: field == .command ? text : "git fetch", by: nil, runner: "script"
      ).makeSchedule(id: "j1", now: 1_800_000_000_000)
      open = try onQueue(service) {
        service.entries["w1"] = Service.Entry(session: session("w1", .work))
        _ = try service.openScriptProposal(
          from: "w1", target: "w1", schedule: schedule, before: nil, reason: field == .reason ? text : nil)
        return service.entries["w1"]?.facts.cards.count { $0.kind == .script } ?? 0
      }
    }
    return open
  }

  @Test(
    arguments: [
      Named("right-to-left override", "\u{202E}"), Named("zero-width space", "\u{200B}"),
      Named("zero-width joiner", "\u{200D}"), Named("byte order mark", "\u{FEFF}"), Named("tag letter", "\u{E0041}"),
      Named("line separator", "\u{2028}"), Named("paragraph separator", "\u{2029}"),
    ], Field.allCases)
  private func aHiddenCharacterIsRefused(_ hidden: Named<String>, in field: Field) throws {
    let error = #expect(throws: APIError.self) { try propose("git \(hidden.value)fetch", in: field) }

    #expect(error.map { "\($0)" } == Self.refusal)
  }

  /// `sb cards` and the app escape a control character, so a proposal may hold one.
  @Test(
    arguments: [
      Named("escape", "\u{1B}"), Named("newline", "\n"), Named("tab", "\t"), Named("no-break space", "\u{A0}"),
      Named("combining accent", "e\u{301}"), Named("variation selector", "\u{26A0}\u{FE0F}"),
    ], Field.allCases)
  private func anyOtherCharacterOpensACard(_ shown: Named<String>, in field: Field) throws {
    #expect(try propose("git \(shown.value)fetch", in: field) == 1)
  }
}
