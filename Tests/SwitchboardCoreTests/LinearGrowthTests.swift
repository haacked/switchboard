import Testing

struct LinearGrowthTests {
  @Test func aQuadraticScanFails() {
    withKnownIssue {
      _ = expectLinearGrowth({ Array(repeating: 1, count: $0 * 2) }) { values in
        var sum = 0
        for a in values { for b in values { sum &+= a &* b } }
        return sum
      }
    }
  }
}
