#pragma once
#include <cstdint>
#include <string>
namespace hdcctl {
struct ScheduleSnapshot { uint64_t revision = 0; std::string json; };
enum class StoreStatus { Ok, Conflict, Invalid, IoError, CommitUnknown };
// Directory must be app-private and already exist. Both calls serialize through
// the same persistent flock file, including readers. No user data is overwritten
// on corrupt input. A CommitUnknown result must be reconciled by reading again.
StoreStatus ReadSchedule(const std::string &directory, ScheduleSnapshot &out);
StoreStatus CompareSwapSchedule(const std::string &directory, uint64_t expected,
                                const std::string &json, ScheduleSnapshot &out);
}
