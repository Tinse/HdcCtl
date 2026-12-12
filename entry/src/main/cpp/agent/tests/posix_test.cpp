/* SPDX-License-Identifier: Apache-2.0. Real Linux/OHOS filesystem contract tests. */
#include "agent_fs.h"
#include <cassert>
#include <cstdlib>
#include <iostream>
#include <string>
#include <sys/stat.h>
using namespace hdcagent;
int main()
{
    char root[] = "/tmp/hdcagent-posix-XXXXXX";
    assert(mkdtemp(root));
    const std::string first = std::string(root) + "/first";
    const std::string second = std::string(root) + "/second";
    const std::string target = std::string(root) + "/renamed";
    int fd1 = open(first.c_str(), O_RDWR | O_CREAT | O_EXCL, 0600);
    int fd2 = open(first.c_str(), O_RDWR);
    assert(fd1 >= 0 && fd2 >= 0);
    assert(TryLockFileDescriptor(fd1) == 0);
    assert(TryLockFileDescriptor(fd2) == EWOULDBLOCK);
    assert(write(fd1, "original", 8) == 8); // locking never closes the caller's FD.
    close(fd1);
    assert(TryLockFileDescriptor(fd2) == 0); // real lock releases at close.
    close(fd2);
    assert(TryLockFileDescriptor(-1) == EBADF);
    int other = open(second.c_str(), O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(other >= 0 && write(other, "keep", 4) == 4);
    close(other);
    assert(RenameNoReplacePath(first.c_str(), second.c_str()) == EEXIST);
    struct stat a{}, b{};
    assert(stat(first.c_str(), &a) == 0 && a.st_size == 8);
    assert(stat(second.c_str(), &b) == 0 && b.st_size == 4);
    assert(RemoveEmptyDirectoryPath(root) == ENOTEMPTY);
    assert(RenameNoReplacePath(first.c_str(), target.c_str()) == 0);
    assert(access(first.c_str(), F_OK) != 0 && stat(target.c_str(), &a) == 0 && a.st_size == 8);
    assert(unlink(second.c_str()) == 0 && unlink(target.c_str()) == 0);
    assert(RemoveEmptyDirectoryPath(root) == 0);
    std::cout << "PASS real flock contention/release, rename no-replace and nonrecursive rmdir\n";
}
