/// The durability levels of a write.
library;

/// How durable an acknowledged write is.
enum SyncMode {
  /// Records are buffered in memory and written opportunistically. Fastest;
  /// a crash may lose recently acknowledged writes.
  none,

  /// Records are handed to the operating system (`write`) before the write
  /// returns. Survives process death, not power loss.
  os,

  /// Records are fsynced (`RandomAccessFile.flush`) before the write
  /// returns. Survives power loss.
  full,
}
