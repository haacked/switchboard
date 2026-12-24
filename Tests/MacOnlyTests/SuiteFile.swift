/// The text of a test file that declares one suite with these tests.
func suiteFile(_ type: String, _ tests: String...) -> String {
  "import Testing\n\nstruct \(type) {\n" + tests.map { "  @Test func \($0)() {}\n" }.joined() + "}\n"
}
