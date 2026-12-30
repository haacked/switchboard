import Foundation
import SwitchboardCore

/// Runs a script of the repo with a `gh` at the front of PATH whose bash body is `gh`.
func runWithGh(_ script: String, _ args: [String], gh: String, input: Data? = nil) throws -> CommandResult {
  let repos = try Repos()
  let stubs = "\(repos.root)/stubs"
  try writeScript("\(stubs)/gh", gh)
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = "\(stubs):\(env["PATH"] ?? "/usr/bin:/bin")"
  let path = Instance.root.appendingPathComponent(script).path
  return try withExtendedLifetime(repos) {
    try runCommand("/bin/bash", [path] + args, env: env, input: input, timeout: 30)
  }
}
