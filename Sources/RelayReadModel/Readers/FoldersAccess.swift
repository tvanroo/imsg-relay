#if os(macOS)
  import Darwin
  import Foundation

  /// One synchronous operation owns each scope. The scope and its file descriptors never
  /// escape into the continuation token, the item key or a long-lived enumerator.
  struct FoldersAccess: Sendable {
    struct Scope {
      let url: URL
      let release: () -> Void

      static func resolve(_ bookmark: Data) throws -> Self {
        var stale = false
        guard
          let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &stale
          ), !stale
        else { throw ReaderError.invalid }
        guard url.startAccessingSecurityScopedResource() else { throw ReaderError.denied }
        return Self(url: url, release: { url.stopAccessingSecurityScopedResource() })
      }
    }

    let resolve: @Sendable (Data) throws -> Scope

    init(resolve: @escaping @Sendable (Data) throws -> Scope = Scope.resolve) {
      self.resolve = resolve
    }

    func withRoot<T>(_ id: String, in selection: MCPResourceSelection, _ body: (Entry) throws -> T)
      throws -> T
    {
      guard !id.isEmpty, selection.resourceIDs.contains(id),
        let bookmark = selection.bookmarks[id], !bookmark.isEmpty
      else { throw ReaderError.denied }

      // Disallow hydration even if a provider evicts a file between the stat and the read.
      // No suspension is allowed between setting and restoring this thread's I/O policy.
      let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
      let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
      guard previous >= 0,
        setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
      else { throw ReaderError.unavailable }
      defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }

      let scope = try resolve(bookmark)
      defer { scope.release() }
      let url = scope.url
      guard url.isFileURL, url.path.hasPrefix("/"), url.pathComponents.count > 1,
        url.pathComponents.dropFirst().allSatisfy(Self.validComponent),
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
        let root = Entry(parent: nil, url: url), root.isDirectory
      else { throw ReaderError.denied }
      let result = try body(root)
      guard root.isCurrent else { throw MCPErrorPayload.itemUnavailable() }
      return result
    }

    static func validComponent(_ value: String) -> Bool {
      !value.isEmpty
        && value.caseInsensitiveCompare("9K33E3U3T4.net.shinyfrog.bear") != .orderedSame
        && !value.hasPrefix(".") && !value.contains("/")
        && !value.contains("\0") && !value.contains("\\") && !value.contains(":")
    }

    final class Entry {
      let url: URL
      let info: stat
      let descriptor: Int32
      let isDirectory: Bool
      private let parent: Entry?

      init?(parent: Entry?, url: URL) {
        let relative = parent == nil ? url.path : url.lastPathComponent
        let directoryFD = parent?.descriptor ?? AT_FDCWD
        var before = stat()
        guard fstatat(directoryFD, relative, &before, AT_SYMLINK_NOFOLLOW) == 0,
          before.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
          parent == nil || parent?.info.st_dev == before.st_dev
        else { return nil }
        let type = before.st_mode & S_IFMT
        let directory = type == S_IFDIR
        guard directory || (type == S_IFREG && before.st_nlink == 1) else { return nil }
        let options = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        let fd = openat(directoryFD, relative, options | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { return nil }
        var after = stat()
        guard fstat(fd, &after) == 0, Self.stamp(before) == Self.stamp(after),
          let flags = try? url.resourceValues(forKeys: [
            .isHiddenKey, .isAliasFileKey, .isPackageKey, .isSymbolicLinkKey,
          ]), flags.isHidden == false, flags.isAliasFile == false, flags.isSymbolicLink == false,
          !directory || flags.isPackage == false
        else {
          close(fd)
          return nil
        }
        self.url = url
        self.descriptor = fd
        self.info = after
        self.isDirectory = directory
        self.parent = parent
      }

      deinit { close(descriptor) }

      var isCurrent: Bool {
        var current = stat()
        return lstat(url.path, &current) == 0 && Self.stamp(current) == stamp
          && (parent?.isCurrent ?? true)
      }

      var stamp: String { Self.stamp(info) }

      private static func stamp(_ info: stat) -> String {
        let created = info.st_birthtimespec
        let changed = info.st_ctimespec
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mode):"
          + "\(created.tv_sec):\(created.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
      }

      func descendant(_ path: [String]) -> Entry? {
        guard path.count <= 32, path.allSatisfy(FoldersAccess.validComponent) else { return nil }
        var current = self
        for part in path {
          guard current.isDirectory,
            let child = Entry(
              parent: current, url: current.url.appendingPathComponent(part, isDirectory: false))
          else { return nil }
          current = child
        }
        return current
      }

      func data(maxBytes: Int) throws -> Data {
        guard !isDirectory, info.st_size >= 0, info.st_size <= maxBytes else {
          throw ReaderError.tooLarge
        }
        let size = Int(info.st_size)
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { bytes in
          pread(descriptor, bytes.baseAddress, size, 0)
        }
        guard count == size, isCurrent else { throw ReaderError.unavailable }
        return data
      }
    }
  }
#endif
