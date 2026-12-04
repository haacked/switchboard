import Foundation
import SwitchboardCore

/// `sb auto-mode [on|off]`.
func autoMode(_ a: Args) {
  // A session that read injected instructions could otherwise start every new session without permission prompts.
  onOffSetting(
    a, "auto-mode", key: "autoMode", absent: false,
    refusal: "auto-mode on|off needs the user, so it doesn't run inside Claude Code",
    on: "New sessions start in auto mode.", off: "New sessions start without auto mode.",
    keeps: "Sessions that already exist keep their mode.")
}

/// `sb <command> [on|off]` prints or sets the setting under `key`, which is `absent` when sbd's answer leaves it out.
/// With `refusal`, on and off refuse inside Claude Code.
func onOffSetting(
  _ a: Args, _ command: String, key: String, absent: Bool, refusal: String? = nil, on: String, off: String,
  keeps: String
) {
  var args: [String: JSON] = [:]
  switch a.positional {
  case []: break
  case ["on"]: args[key] = true
  case ["off"]: args[key] = false
  default: die("\(command) takes on or off")
  }
  if !args.isEmpty, let refusal { refuseInsideAgent(refusal) }
  guard let result = resultUnlessJSON(a, command, args) else { return }
  print((result[key]?.bool ?? absent) ? on : off)
  if !args.isEmpty { print(keeps) }
}
