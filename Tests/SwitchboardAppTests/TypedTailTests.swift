import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// What the app replays of the keys that went straight to a claude that then crashed (#1144).
@Suite struct TypedTailTests {
  /// A tail with one entry for each key, 10 ms apart from 1,000.
  private func tail(_ keys: HeldInput.Key...) -> TypedTail {
    var tail = TypedTail()
    for (i, key) in keys.enumerated() { tail.append(key, now: 1_000 + Int64(i) * 10) }
    return tail
  }

  // MARK: The bound

  @Test func theTextStartsAtTheBoundAndIncludesIt() {
    let tail = tail(.text("a"), .text("b"), .text("c"))

    #expect(tail.text(since: 1_010) == "bc")
    #expect(tail.text(since: 1_011) == "c")
  }

  @Test func aBoundAfterTheLastKeyGivesNil() {
    #expect(tail(.text("a"), .text("b")).text(since: 1_011) == nil)
  }

  // MARK: Text

  @Test func textPastesAndNewLinesJoinInOrder() {
    let tail = tail(.text("a"), .newline, .paste("b\nc"), .text(" d"), .newline, .text("e"))

    #expect(tail.text(since: 0) == "a\nb\nc d\ne")
  }

  /// A hold cleans its text the same way.
  @Test(arguments: [("x\u{1B}[201~y", "x[201~y"), ("x\r\ny\rz", "x\ny\nz"), ("x\u{7}y", "xy"), ("x\ty", "x\ty")])
  func typedAndPastedTextLosesItsControlCharacters(_ raw: String, _ cleaned: String) {
    #expect(tail(.text(raw)).text(since: 0) == cleaned)
    #expect(tail(.paste(raw)).text(since: 0) == cleaned)
  }

  @Test func theSpaceAroundTheTextIsDropped() {
    #expect(tail(.newline, .text("  a"), .newline, .newline, .text("b "), .newline).text(since: 0) == "a\n\nb")
  }

  static let blank: [Named<[HeldInput.Key]>] = [
    Named("spaces", [.text("  ")]), Named("new lines", [.newline, .newline]), Named("a blank paste", [.paste(" \n\t")]),
    Named("a dead key", [.text("")]), Named("text that was deleted", [.text("a"), .delete]),
  ]

  @Test(arguments: blank)
  func blankTextGivesNil(_ keys: Named<[HeldInput.Key]>) {
    var tail = TypedTail()
    for key in keys.value { tail.append(key, now: 1_000) }

    #expect(tail.text(since: 0) == nil)
  }

  // MARK: Delete

  @Test func deleteRemovesOneCharacter() {
    #expect(tail(.text("abc"), .delete, .text("d")).text(since: 0) == "abd")
  }

  /// The user sees one character in each of these.
  @Test(arguments: ["é", "e\u{301}", "👩‍👩‍👧", "日"])
  func deleteRemovesAWholeCharacter(_ character: String) {
    #expect(tail(.text("a" + character), .delete).text(since: 0) == "a")
  }

  @Test func deleteJoinsTwoLines() {
    #expect(tail(.text("a"), .newline, .delete, .text("b")).text(since: 0) == "ab")
  }

  @Test func deleteWithNothingBeforeItDoesNothing() {
    #expect(tail(.delete, .delete, .text("a")).text(since: 0) == "a")
  }

  /// The character before the bound was in claude's prompt, which the card doesn't show.
  @Test func deleteDoesNotReachBeforeTheBound() {
    #expect(tail(.text("a"), .delete, .delete, .text("b")).text(since: 1_010) == "b")
  }

  @Test func aDeleteBeforeTheBoundChangesNothingAfterIt() {
    #expect(tail(.text("a"), .delete, .text("bc")).text(since: 1_020) == "bc")
  }

  // MARK: Other keys

  @Test(arguments: [HeldInput.Key.cancel, .other, .click])
  func anyOtherKeyChangesNothing(_ key: HeldInput.Key) {
    #expect(tail(.text("a"), key, .text("b")).text(since: 0) == "ab")
    #expect(tail(key).text(since: 0) == nil)
  }

  // MARK: The limit of 60 s

  @Test func anAppendDropsWhatIsOlderThanAMinute() {
    var tail = TypedTail()
    tail.append(.text("a"), now: 1_000)
    tail.append(.text("b"), now: 3_000)

    tail.append(.text("c"), now: 62_000)

    #expect(tail.text(since: 0) == "bc")
  }

  @Test func aPruneDropsWhatIsOlderThanAMinute() {
    var tail = TypedTail()
    tail.append(.text("a"), now: 1_000)
    tail.append(.text("b"), now: 3_000)

    tail.prune(now: 60_000)
    #expect(tail.text(since: 0) == "ab")
    tail.prune(now: 62_000)
    #expect(tail.text(since: 0) == "b")
    tail.prune(now: 64_000)
    #expect(tail.text(since: 0) == nil)
  }
}
