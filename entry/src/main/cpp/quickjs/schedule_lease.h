#pragma once
#include <string>
namespace hdcctl {
enum class LeaseStatus { Acquired, Busy, Invalid, IoError };
// One lock covers all scheduled device automation. Keep the returned FD open
// until execution really ends; process death releases it automatically.
LeaseStatus AcquireScheduleLease(const std::string &directory, int &fd);
void ReleaseScheduleLease(int fd);
}
