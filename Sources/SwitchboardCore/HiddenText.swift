/// Characters that a card can't show, such as a right-to-left override or a zero-width space.
public enum HiddenText {
  /// A control character isn't one of these, because `sb cards` and the app escape it.
  static let categories: Set<Unicode.GeneralCategory> = [.format, .lineSeparator, .paragraphSeparator]

  /// Whether the text holds a scalar of `categories`.
  public static func isIn(_ text: String) -> Bool {
    text.unicodeScalars.contains { categories.contains($0.properties.generalCategory) }
  }
}
