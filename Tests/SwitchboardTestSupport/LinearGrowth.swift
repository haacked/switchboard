import Foundation
import Testing

/// The checks for a linear scan.
///
/// A wall-clock time counts the time that the thread waits for a busy runner's CPU, so these checks measure the thread's CPU time.
/// The speed of a CPU also varies, so they compare two sizes measured in the same run.
/// A linear scan's time grows by about `growth` from the small input to the large one. A quadratic scan's time grows by `growth` squared.
public enum LinearGrowth {
  /// The size of the large input.
  public static let largeCount = 2_000
  fileprivate static let growth = 8
  /// A linear scan's ratio stays near `growth`. A quadratic scan's ratio comes near `growth` squared.
  fileprivate static let maxRatio = 3 * growth
  fileprivate static let rounds = 3
}

/// Expects the time of `work` to grow linearly with its input.
///
/// `input` builds the input of a size. Every part of the input must grow with that size, so that a scan that does work for each pair of parts is quadratic.
/// The two sizes alternate for several rounds, and the fastest round of each size counts. A burst of load on a shared runner changes the result only if it slows every round of one size.
/// `work` must run on the calling thread, because the time of another thread doesn't count.
/// - Returns: the large input and the result of `work` on it.
public func expectLinearGrowth<Input, Output>(
  _ input: (Int) -> Input, sourceLocation: SourceLocation = #_sourceLocation, _ work: (Input) -> Output
) -> (input: Input, output: Output) {
  let small = input(LinearGrowth.largeCount / LinearGrowth.growth)
  let large = input(LinearGrowth.largeCount)
  var output: Output?
  var fastestSmall = cpuTime { _ = work(small) }
  var fastestLarge = cpuTime { output = work(large) }
  for _ in 1..<LinearGrowth.rounds {
    fastestSmall = min(fastestSmall, cpuTime { _ = work(small) })
    fastestLarge = min(fastestLarge, cpuTime { _ = work(large) })
  }

  #expect(
    fastestLarge < fastestSmall * LinearGrowth.maxRatio,
    "small input took \(fastestSmall) of CPU time, large input took \(fastestLarge)", sourceLocation: sourceLocation)
  return (large, output!)
}

/// The CPU time that the calling thread spends in `work`.
private func cpuTime(_ work: () -> Void) -> Duration {
  let start = threadCPUTime()
  work()
  return threadCPUTime() - start
}

private func threadCPUTime() -> Duration {
  var time = timespec()
  let status = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
  precondition(status == 0, "clock_gettime failed: errno \(errno)")
  return .seconds(time.tv_sec) + .nanoseconds(time.tv_nsec)
}
