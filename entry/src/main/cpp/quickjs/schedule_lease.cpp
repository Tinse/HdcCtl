#include "schedule_lease.h"
#include <cerrno>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
namespace hdcctl {
LeaseStatus AcquireScheduleLease(const std::string &directory, int &fd) {
  fd = -1;
  if (directory.empty() || directory[0] != '/' || directory.find('\0') != std::string::npos) return LeaseStatus::Invalid;
  int dir = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (dir < 0) return LeaseStatus::IoError;
  int lock = openat(dir, "schedule.execution.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  close(dir);
  if (lock < 0) return LeaseStatus::IoError;
  struct stat st {};
  if (fstat(lock, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1) { close(lock); return LeaseStatus::IoError; }
  int result;
  do { result = flock(lock, LOCK_EX | LOCK_NB); } while (result != 0 && errno == EINTR);
  if (result != 0) { int error = errno; close(lock); return error == EWOULDBLOCK || error == EAGAIN ? LeaseStatus::Busy : LeaseStatus::IoError; }
  fd = lock; return LeaseStatus::Acquired;
}
void ReleaseScheduleLease(int fd) { if (fd >= 0) close(fd); }
}
