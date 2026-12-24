import Foundation

@testable import SwitchboardCore

public func ms(_ iso: String) -> Int64 {
  let f = ISO8601DateFormatter()
  f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return Int64((f.date(from: iso)!.timeIntervalSince1970 * 1000).rounded())
}
