import SwitchboardCore

/// `sb brief <session>` prints the brief of the session's PR. From a terminal or a session it starts no new
/// brief, because sbd counts only the app's requests as the user's look.
func briefCommand(_ a: Args) {
  guard let s = resultUnlessJSON(a, "brief", ["session": .string(a.session("brief"))], as: SessionSummary.self) else {
    return
  }
  guard let pr = s.pr else { return print("\(s.name) has no PR".printable) }
  print("\(pr.line)  \(pr.url)".printable)
  if let brief = s.prBrief {
    printPRBrief(brief.value)
  } else if s.kind == .work, pr.takesBrief {
    print("  no brief yet")
  } else {
    print("  no brief: only a work session's open GitHub PR gets one")
  }
}

func printPRBrief(_ brief: PRBriefSummary) {
  if let goal = brief.goal { print("  goal:    \(goal)".printable) }
  if let touches = brief.touches { print("  touches: \(touches)".printable) }
  for risk in brief.breaks { print("  could break: \(risk.what) (\(risk.source))".printable) }
  if let undo = brief.undo { print("  undo:    \(undo)".printable) }
  for item in brief.unchecked { print("  not checked: \(item)".printable) }
  for note in brief.notes { print("  \(note)") }
}
