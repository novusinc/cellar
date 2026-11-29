/// A named order in which a partition's objects are evicted: the three that ship as
/// `EvictionPolicy` values, and so the three a store that keeps its objects in a
/// database can serve from an index, without reading every object.
///
/// A custom `EvictionPolicy` has no named order (its `order` is null): a store cannot
/// use an index for it, and hands over every candidate for the policy to rank.
enum EvictionOrder {
  /// Written longest ago first (`lastModified`, ascending). `EvictionPolicy.oldestWritten`.
  oldestWritten,

  /// Used longest ago first: the later of the write and the last read, ascending.
  /// `EvictionPolicy.leastRecentlyUsed`.
  leastRecentlyUsed,

  /// Read the fewest times first, then the least recently used.
  /// `EvictionPolicy.leastFrequentlyUsed`.
  leastFrequentlyUsed,
}
