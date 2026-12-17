#if os(macOS)
  import Darwin
  import Foundation

  /// Closing any independent descriptor for a SQLite lock file can drop process-wide
  /// POSIX locks. Watch the containing directory and data journals only. SQLite
  /// owns the database and shared-memory descriptors throughout the read.
  package enum SQLiteWatch {
    static func databasePath(_ path: String) -> String? {
      guard !path.isEmpty, path != ":memory:" else { return nil }
      return URL(fileURLWithPath: path).path
    }

    package static func journals(for database: String) -> [String] {
      [database + "-wal", database + "-journal"]
    }

    package static func openJournal(_ path: String, noFollowAny: Bool = false) -> Int32 {
      guard path.hasSuffix("-wal") || path.hasSuffix("-journal") else { return -1 }
      var info = stat()
      guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
        return -1
      }
      let follow = noFollowAny ? O_NOFOLLOW_ANY : O_NOFOLLOW
      return open(path, O_EVTONLY | O_CLOEXEC | follow)
    }

    package static func openDirectory(_ path: String, noFollowAny: Bool = false) -> Int32 {
      let follow = noFollowAny ? O_NOFOLLOW_ANY : O_NOFOLLOW
      return open(path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY | follow)
    }
  }
#endif
