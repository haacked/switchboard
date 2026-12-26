import Foundation
import Testing

@testable import SwitchboardCore

/// The text that sbd types for `type-held`, and the reply that the app reads.
@Suite struct HeldTextTests {
  /// Compares scalars, because Swift reads CRLF as one character and calls two spellings of an accent equal.
  private func expectCleaned(_ text: String, _ expected: String) {
    #expect(Array(HeldText.cleaned(text).unicodeScalars) == Array(expected.unicodeScalars))
  }

  // MARK: Dropped

  @Test(arguments: [
    ("a\u{1B}b", "ab"),
    ("a\u{1B}[201~b", "a[201~b"),
    ("a\u{1B}[201~\rb", "a[201~\nb"),
    ("a\u{1B}\u{1B}[201~b", "a[201~b"),
    ("a\u{0}b", "ab"),
    ("a\u{3}b", "ab"),
    ("a\u{8}b", "ab"),
    ("a\u{B}b", "ab"),
    ("a\u{C}b", "ab"),
    ("a\u{7F}b", "ab"),
    ("a\u{80}b", "ab"),
    ("a\u{85}b", "ab"),
    ("a\u{9B}201~b", "a201~b"),
    ("a\u{9F}b", "ab"),
    ("\u{1B}", ""),
  ])
  func aControlCharacterIsDropped(_ text: String, _ expected: String) {
    expectCleaned(text, expected)
  }

  // MARK: Line ends

  @Test(arguments: [
    ("a\rb", "a\nb"),
    ("a\r\nb", "a\nb"),
    ("a\r\r\nb", "a\n\nb"),
    ("a\r\n\r\nb", "a\n\nb"),
    ("a\n\rb", "a\n\nb"),
    ("a\r\n", "a\n"),
    ("a\r", "a\n"),
  ])
  func aCarriageReturnBecomesANewLine(_ text: String, _ expected: String) {
    expectCleaned(text, expected)
  }

  // MARK: Kept

  @Test(arguments: [
    Named("nothing", ""),
    Named("a tab and new lines", "\ta\n\n\tb\n"),
    Named("a joined emoji", "👩‍👩‍👧‍👦 🏳️‍🌈"),
    Named("a combining mark", "cafe\u{301}"),
    Named("a composed accent", "caf\u{E9}"),
    Named("format characters", "a\u{200F}b\u{AD}c\u{FEFF}d"),
    Named("a no-break space and a line separator", "a\u{A0}b\u{2028}c"),
    Named("spaces around the text", "  a  "),
    Named("shell syntax", "a; $(b) `c` #{d};"),
  ])
  func otherTextStaysAsItIs(_ text: Named<String>) {
    expectCleaned(text.value, text.value)
  }

  // MARK: The reply

  @Test(arguments: [
    HeldText.Reply(outcome: .typed, launch: nil, reason: nil),
    HeldText.Reply(outcome: .wait, launch: 1_766_000_000_123, reason: nil),
    HeldText.Reply(outcome: .refused, launch: nil, reason: "the session is paused"),
    HeldText.Reply(outcome: .wait, queued: 900),
  ])
  func theReplySurvivesAnEncodeAndDecode(_ reply: HeldText.Reply) throws {
    #expect(try JSONCoding.decode(HeldText.Reply.self, from: try JSONCoding.encode(reply)) == reply)
  }

  @Test(arguments: [
    (#"{"outcome":"typed"}"#, HeldText.Reply(outcome: .typed, launch: nil, reason: nil)),
    (#"{"outcome":"wait","launch":7}"#, HeldText.Reply(outcome: .wait, launch: 7, reason: nil)),
    (#"{"outcome":"wait","queued":900}"#, HeldText.Reply(outcome: .wait, queued: 900)),
    (#"{"outcome":"refused","reason":"no"}"#, HeldText.Reply(outcome: .refused, launch: nil, reason: "no")),
  ])
  func theReplyReadsItsWireForm(_ text: String, _ reply: HeldText.Reply) throws {
    #expect(try JSONCoding.decode(HeldText.Reply.self, from: text) == reply)
  }
}
