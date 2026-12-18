## Wall-clock helper for benchmarks.
##
## `std/times.cpuTime` has ~15 ms granularity on Windows, which makes
## sub-10 ms medians meaningless; the monotonic clock does not.
import std/monotimes

proc wallSeconds*(): float =
  float(getMonoTime().ticks) / 1.0e9
