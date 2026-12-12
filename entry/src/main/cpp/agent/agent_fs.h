/* SPDX-License-Identifier: Apache-2.0. HdcCtl non-destructive filesystem primitives. */
#ifndef HDCCTL_AGENT_FS_H
#define HDCCTL_AGENT_FS_H
#include <cerrno>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/syscall.h>
#include <unistd.h>
namespace hdcagent {
inline int TryLockFileDescriptor(int fd)
{
    int result;
    do { result = flock(fd, LOCK_EX | LOCK_NB); } while (result != 0 && errno == EINTR);
    return result == 0 ? 0 : errno;
}
inline int RemoveEmptyDirectoryPath(const char* path)
{
    return rmdir(path) == 0 ? 0 : errno;
}
inline int RenameNoReplacePath(const char* source, const char* destination)
{
#ifdef SYS_renameat2
    constexpr unsigned RENAME_WITHOUT_REPLACEMENT = 1;
    return syscall(SYS_renameat2, AT_FDCWD, source, AT_FDCWD, destination, RENAME_WITHOUT_REPLACEMENT) == 0 ? 0 : errno;
#else
    return ENOSYS;
#endif
}
}
#endif
