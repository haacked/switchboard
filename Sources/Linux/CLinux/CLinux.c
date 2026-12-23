#define _GNU_SOURCE
#include "CLinux.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/socket.h>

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

int linux_rename_exclusive(const char *from, const char *to) {
  return renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE);
}
