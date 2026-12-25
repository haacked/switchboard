import Foundation
import SwitchboardCore

/// The width of the terminal behind the descriptor. nil when it isn't a terminal or doesn't know its width.
func terminalColumns(_ descriptor: Int32) -> Int? {
  var size = winsize()
  guard ioctl(descriptor, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0 else { return nil }
  return Int(size.ws_col)
}

/// Prints one line that can hold the words of a manifest or a marketplace. It shows a line break as an escape.
func printWrapped(_ line: String) {
  print(line.printable.wrapped(columns: terminalColumns(STDOUT_FILENO)))
}
