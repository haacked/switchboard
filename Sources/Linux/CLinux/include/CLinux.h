// The Linux calls that Swift's Glibc module doesn't declare.
#pragma once

// The pid of the process that connected the Unix socket, or -1 with errno set.
int linux_peer_pid(int fd);

// Renames `from` in one open folder to `to` in another. It fails with EEXIST when `to` exists.
int linux_rename_exclusive(int from_folder, const char *from, int to_folder, const char *to);

// 1 when the open file has an access control list besides its mode, 0 when it has none, and -1 with errno set when the
// kernel can't say.
int linux_has_acl(int fd);
