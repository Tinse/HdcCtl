#include "schedule_store.h"
#include "schedule_lease.h"
#include <cassert>
#include <cstdlib>
#include <fcntl.h>
#include <iostream>
#include <sys/stat.h>
#include <sys/wait.h>
#include <signal.h>
#include <unistd.h>
using namespace hdcctl;
int main() {
  char path[] = "/data/local/tmp/hdcctl-schedule-test-XXXXXX";
#ifndef __OHOS__
  char local[] = "/tmp/hdcctl-schedule-test-XXXXXX";
  char *dir = mkdtemp(local);
#else
  char *dir = mkdtemp(path);
#endif
  assert(dir);
  int ready[2]; assert(pipe(ready) == 0);
  pid_t owner = fork(); assert(owner >= 0);
  if (owner == 0) {
    close(ready[0]); int lease = -1;
    if (AcquireScheduleLease(dir, lease) != LeaseStatus::Acquired) _exit(2);
    if (write(ready[1], "x", 1) != 1) _exit(3);
    for (;;) pause();
  }
  close(ready[1]); char signalByte = 0; assert(read(ready[0], &signalByte, 1) == 1); close(ready[0]);
  int lease = -1; assert(AcquireScheduleLease(dir, lease) == LeaseStatus::Busy);
  assert(kill(owner, SIGKILL) == 0); int ownerStatus = 0; assert(waitpid(owner, &ownerStatus, 0) == owner);
  assert(WIFSIGNALED(ownerStatus));
  assert(AcquireScheduleLease(dir, lease) == LeaseStatus::Acquired);
  int second = -1; assert(AcquireScheduleLease(dir, second) == LeaseStatus::Busy);
  ReleaseScheduleLease(lease);
  assert(AcquireScheduleLease(dir, lease) == LeaseStatus::Acquired);
  ReleaseScheduleLease(lease);
  ScheduleSnapshot out;
  assert(ReadSchedule(dir, out) == StoreStatus::Ok && out.revision == 0);
  assert(CompareSwapSchedule(dir, 0, "{\"state\":\"pending\"}", out) == StoreStatus::Ok && out.revision == 1);
  constexpr int count = 12;
  for (int i = 0; i < count; i++) {
    pid_t pid = fork(); assert(pid >= 0);
    if (pid == 0) {
      ScheduleSnapshot snapshot;
      StoreStatus s = CompareSwapSchedule(dir, 1, "{\"state\":\"claimed\"}", snapshot);
      _exit(s == StoreStatus::Ok ? 0 : s == StoreStatus::Conflict ? 1 : 2);
    }
  }
  int won = 0, lost = 0;
  for (int i = 0; i < count; i++) { int status; assert(wait(&status) > 0 && WIFEXITED(status));
    if (WEXITSTATUS(status) == 0) won++; else if (WEXITSTATUS(status) == 1) lost++; else assert(false); }
  assert(won == 1 && lost == count - 1);
  assert(ReadSchedule(dir, out) == StoreStatus::Ok && out.revision == 2 && out.json == "{\"state\":\"claimed\"}");
  std::string base(dir);
  int stale = open((base + "/schedule.next").c_str(), O_CREAT | O_WRONLY | O_EXCL, 0600);
  assert(stale >= 0); close(stale);
  assert(CompareSwapSchedule(dir, 2, "{\"state\":\"interrupted\"}", out) == StoreStatus::Ok && out.revision == 3);
  assert(symlink("/dev/null", (base + "/schedule.next").c_str()) == 0);
  assert(CompareSwapSchedule(dir, 3, "{}", out) == StoreStatus::IoError);
  assert(ReadSchedule(dir, out) == StoreStatus::Ok && out.revision == 3);
  unlink((base + "/schedule.next").c_str());
  int damaged = open((base + "/schedule.state").c_str(), O_WRONLY | O_TRUNC);
  assert(damaged >= 0 && write(damaged, "invalid", 7) == 7); close(damaged);
  assert(ReadSchedule(dir, out) == StoreStatus::Invalid);
  assert(CompareSwapSchedule(dir, 0, "{}", out) == StoreStatus::Invalid);
  struct stat unchanged {};
  assert(stat((base + "/schedule.state").c_str(), &unchanged) == 0 && unchanged.st_size == 7);
  unlink((base + "/schedule.state").c_str());
  unlink((base + "/schedule.lock").c_str()); unlink((base + "/schedule.execution.lock").c_str());
  assert(rmdir(dir) == 0);
  std::cout << "schedule store: PASS\n";
}
