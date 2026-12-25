import Testing

@testable import SwitchboardCore

@Suite struct MountTableTests {
  @Test func aFolderLosesTheKernelsEscapes() {
    let text = """
      /dev/sda1 / ext4 rw,relatime 0 0
      tmpfs /home/ann/my\\040work/a\\011b\\012c\\134d\\043e tmpfs rw 0 0
      host:/x /mnt/caf\u{e9} nfs rw 0 0

      """

    #expect(MountTable.folders(in: text) == ["/", "/home/ann/my work/a\tb\nc\\d#e", "/mnt/caf\u{e9}"])
  }

  /// nil says that sbd can't tell what is mounted, and the caller refuses.
  @Test(arguments: [
    "", "tmpfs /a\\04 tmpfs rw 0 0", "tmpfs /a\\999 tmpfs rw 0 0", "tmpfs /a\\777 tmpfs rw 0 0", "tmpfs",
    "tmpfs a tmpfs rw 0 0",
  ])
  func aTableThatCannotBeReadGivesNoFolders(_ text: String) {
    #expect(MountTable.folders(in: text) == nil)
  }
}
