import Foundation
import SwitchboardCore

/// The width of the terminal behind the descriptor. nil when it isn't a terminal or doesn't know its width.
func terminalColumns(_ descriptor: Int32) -> Int? {
  var size = winsize()
  guard ioctl(descriptor, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0 else { return nil }
  return Int(size.ws_col)
}

/// Prints text that can hold the words of a manifest or a marketplace. The text must be `printable`.
func printWrapped(_ text: String, terminator: String = "\n") {
  print(text.wrapped(columns: terminalColumns(STDOUT_FILENO)), terminator: terminator)
}
