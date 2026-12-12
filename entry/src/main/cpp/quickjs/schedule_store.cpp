#include "schedule_store.h"
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <limits>
#include <cstdio>
#include <utility>
#include <vector>
namespace hdcctl {
namespace {
constexpr size_t MAX_DATA = 1024 * 1024;
struct Fd { int value; explicit Fd(int fd) : value(fd) {} ~Fd() { if (value >= 0) close(value); } };
bool WriteAll(int fd, const char *data, size_t size) {
  while (size) { ssize_t n = write(fd, data, size); if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false; data += n; size -= size_t(n); } return true;
}
bool Regular(int fd) { struct stat st {}; return fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1; }
struct LockedDirectory {
  Fd dir{-1}; Fd lock{-1};
  bool Open(const std::string &path) {
    if (path.empty() || path[0] != '/' || path.find('\0') != std::string::npos) return false;
    dir.value = open(path.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir.value < 0) return false;
    lock.value = openat(dir.value, "schedule.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock.value < 0 || !Regular(lock.value)) return false;
    int status; do { status = flock(lock.value, LOCK_EX); } while (status < 0 && errno == EINTR);
    return status == 0;
  }
};
StoreStatus ReadLocked(int dir, ScheduleSnapshot &out) {
  Fd file(openat(dir, "schedule.state", O_RDONLY | O_NOFOLLOW | O_CLOEXEC));
  if (file.value < 0) {
    if (errno == ENOENT) { out = {}; return StoreStatus::Ok; }
    return StoreStatus::IoError;
  }
  struct stat st {};
  if (!Regular(file.value) || fstat(file.value, &st) != 0 || st.st_size < 3 || st.st_size > off_t(MAX_DATA + 32))
    return StoreStatus::Invalid;
  std::vector<char> buf(size_t(st.st_size)); size_t used = 0;
  while (used < buf.size()) { ssize_t n = read(file.value, buf.data() + used, buf.size() - used);
    if (n < 0 && errno == EINTR) continue; if (n <= 0) return StoreStatus::IoError; used += size_t(n); }
  size_t pos = 0; uint64_t rev = 0;
  while (pos < buf.size() && buf[pos] >= '0' && buf[pos] <= '9') {
    unsigned digit = unsigned(buf[pos++] - '0');
    if (rev > (std::numeric_limits<uint64_t>::max() - digit) / 10) return StoreStatus::Invalid;
    rev = rev * 10 + digit;
  }
  if (pos == 0 || pos >= buf.size() || buf[pos++] != '\n' || rev == 0 || buf.size() - pos > MAX_DATA)
    return StoreStatus::Invalid;
  out.revision = rev; out.json.assign(buf.data() + pos, buf.size() - pos); return StoreStatus::Ok;
}
}
StoreStatus ReadSchedule(const std::string &directory, ScheduleSnapshot &out) {
  LockedDirectory locked; if (!locked.Open(directory)) return StoreStatus::IoError;
  return ReadLocked(locked.dir.value, out);
}
StoreStatus CompareSwapSchedule(const std::string &directory, uint64_t expected,
                                const std::string &json, ScheduleSnapshot &out) {
  if (json.empty() || json.size() > MAX_DATA || json.find('\0') != std::string::npos ||
      expected == std::numeric_limits<uint64_t>::max()) return StoreStatus::Invalid;
  LockedDirectory locked; if (!locked.Open(directory)) return StoreStatus::IoError;
  ScheduleSnapshot current; StoreStatus status = ReadLocked(locked.dir.value, current);
  if (status != StoreStatus::Ok) return status;
  if (current.revision != expected) { out = std::move(current); return StoreStatus::Conflict; }
  // Lock is held, so a fixed temporary name is safe; O_EXCL prevents following
  // or overwriting a stale path left after a crash.
  Fd temp(openat(locked.dir.value, "schedule.next", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600));
  if (temp.value < 0 && errno == EEXIST) {
    struct stat st {};
    if (fstatat(locked.dir.value, "schedule.next", &st, AT_SYMLINK_NOFOLLOW) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        unlinkat(locked.dir.value, "schedule.next", 0) != 0) return StoreStatus::IoError;
    temp.value = openat(locked.dir.value, "schedule.next", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
  }
  if (temp.value < 0) return StoreStatus::IoError;
  const std::string content = std::to_string(expected + 1) + "\n" + json;
  if (!WriteAll(temp.value, content.data(), content.size()) || fsync(temp.value) != 0) {
    unlinkat(locked.dir.value, "schedule.next", 0); return StoreStatus::IoError;
  }
  if (renameat(locked.dir.value, "schedule.next", locked.dir.value, "schedule.state") != 0) {
    unlinkat(locked.dir.value, "schedule.next", 0); return StoreStatus::IoError;
  }
  out.revision = expected + 1; out.json = json;
  if (fsync(locked.dir.value) != 0) return StoreStatus::CommitUnknown;
  return StoreStatus::Ok;
}
}
