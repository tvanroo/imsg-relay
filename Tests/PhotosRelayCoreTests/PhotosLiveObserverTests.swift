#if os(macOS)
  import Testing

  @testable import PhotosRelayCore

  struct PhotosLiveObserverTests {
    @Test func nonIncrementalChangeReconcilesWithoutReadingObjectLists() {
      func unexpectedRead<T>(_ value: T) -> T {
        Issue.record("Read incremental details for a non-incremental change")
        return value
      }

      let identifiers = PhotosLiveObserver.changedIdentifiers(
        incremental: false, removed: unexpectedRead(false),
        inserted: unexpectedRead(["added"]), updated: unexpectedRead(["edited"]))
      #expect(identifiers == [])
    }

    @Test func deletionReconcilesEvenWithSimultaneousAdditionsAndEdits() {
      let identifiers = PhotosLiveObserver.changedIdentifiers(
        incremental: true, removed: true, inserted: ["added"], updated: ["edited"])
      #expect(identifiers == [])
    }

    @Test func unchangedMembershipAndContentSkipTheCallback() {
      let identifiers = PhotosLiveObserver.changedIdentifiers(
        incremental: true, removed: false, inserted: [], updated: [])
      #expect(identifiers == nil)
    }

    @Test func incrementalChangeForwardsEachAffectedAssetOnce() {
      let identifiers = PhotosLiveObserver.changedIdentifiers(
        incremental: true, removed: false, inserted: ["b", "a"], updated: ["c", "a"])
      #expect(identifiers == ["a", "b", "c"])
    }
  }
#endif
