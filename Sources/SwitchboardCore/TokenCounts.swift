/// The tokens of one or more calls. `cacheWrite` counts the input tokens that the calls wrote to the cache.
public struct TokenCounts: Codable, Equatable, Sendable {
  public var input = 0
  public var output = 0
  public var cacheRead = 0
  public var cacheWrite = 0

  public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
    self.input = input
    self.output = output
    self.cacheRead = cacheRead
    self.cacheWrite = cacheWrite
  }

  /// Every token of the calls. Cache reads are usually most of it.
  public var total: Int { input + output + cacheRead + cacheWrite }

  public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
    TokenCounts(
      input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
      cacheWrite: a.cacheWrite + b.cacheWrite)
  }
}
