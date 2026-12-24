#define _GNU_SOURCE
#include "CLinux.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/xattr.h>

int linux_peer_pid(int fd) {
  struct ucred peer;
  socklen_t length = sizeof(peer);
  if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &length) != 0) return -1;
  // The kernel answers pid 0 for a peer whose pid this process's namespace can't see.
  if (length != sizeof(peer) || peer.pid <= 0) {
    errno = ESRCH;
    return -1;
  }
  return peer.pid;
}

int linux_rename_exclusive(int from_folder, const char *from, int to_folder, const char *to) {
  return renameat2(from_folder, from, to_folder, to, RENAME_NOREPLACE);
}

int linux_has_acl(int fd) {
  const char *names[] = {"system.posix_acl_access", "system.posix_acl_default"};
  for (int i = 0; i < 2; i++) {
    if (fgetxattr(fd, names[i], NULL, 0) >= 0) return 1;
    if (errno != ENODATA && errno != ENOTSUP) return -1;
  }
  return 0;
}
