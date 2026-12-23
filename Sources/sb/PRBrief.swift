import SwitchboardCore

/// `sb brief <session>` prints the brief of the session's PR, and tells sbd that the caller is looking at the session.
func briefCommand(_ a: Args) {
  guard let s = resultUnlessJSON(a, "brief", ["session": .string(a.session("brief"))], as: SessionSummary.self) else {
    return
  }
  guard let pr = s.pr else { return print("\(s.name) has no PR".printable) }
  print("\(pr.line)  \(pr.url)".printable)
  if let brief = s.prBrief { printPRBrief(brief.value) } else { print("  no brief yet") }
}

func printPRBrief(_ brief: PRBriefSummary) {
  if let goal = brief.goal { print("  goal:    \(goal)".printable) }
  if let touches = brief.touches { print("  touches: \(touches)".printable) }
  for risk in brief.breaks { print("  could break: \(risk.what) (\(risk.source))".printable) }
  if let undo = brief.undo { print("  undo:    \(undo)".printable) }
  for item in brief.unchecked { print("  not checked: \(item)".printable) }
  for note in brief.notes { print("  \(note)") }
}
