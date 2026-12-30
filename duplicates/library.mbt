///|
/// The other item in a match, with the reason for that specific pair.
///
/// ```mbt check
/// test {
///   let key = (partner : @duplicates.DuplicatePartner) => partner.key.0
///   ignore(key)
/// }
/// ```
pub struct DuplicatePartner {
  key : @sdk.ItemKey
  kind : MatchKind
}

///|
/// One affected key, with all partners in key order.
///
/// ```mbt check
/// test {
///   let count = (entry : @duplicates.DuplicateEntry) => entry.partners.length()
///   ignore(count)
/// }
/// ```
pub struct DuplicateEntry {
  key : @sdk.ItemKey
  partners : Array[DuplicatePartner]
}

///|
/// Duplicate evidence from one complete library scan, with its provenance.
/// `entries` is sorted by key. `user_id` is absent when unobserved or for groups.
///
/// ```mbt check
/// test {
///   let any = (report : @duplicates.DuplicateReport) => !report.entries.is_empty()
///   ignore(any)
/// }
/// ```
pub struct DuplicateReport {
  server_id : @sdk.ServerId
  library : @sdk.LibraryId
  user_id : Int64?
  version : @sdk.LibraryVersion
  entries : Array[DuplicateEntry]
}

///|
/// Read the selected library's active bibliographies and report duplicate
/// evidence. This does not query DOI services or perform edits.
///
/// ```mbt check
/// test {
///   let library = @sdk.Client::new().personal_library()
///   let check : async () -> @duplicates.DuplicateReport = () => {
///     @duplicates.check_library(library)
///   }
///   ignore(check)
/// }
/// ```
pub async fn check_library(library : @sdk.Library) -> DuplicateReport {
  let scan = library.items().scan_active_bibliography()
  let entries = []
  for index, peers in library_duplicate_partners(scan.entries) {
    entries.push({ key: scan.entries[index].key, partners: peers, })
  }
  entries.sort_by_key(entry => entry.key.0)
  {
    server_id: scan.server_id,
    library: scan.library,
    user_id: scan.user_id,
    version: scan.version,
    entries,
  }
}

///|
fn library_duplicate_partners(
  items : Array[@sdk.Item],
) -> Map[Int32, Array[DuplicatePartner]] {
  let input = items.map(item => {
    guard item.data is Bibliography(data) else {
      abort("expected bibliography from scan")
    }
    MatchInput::from_bibliography(data)
  })
  let partners : Map[Int32, Array[DuplicatePartner]] = Map([])
  for pair in find_matches(input) {
    partners
    .get_or_init(pair.first, () => [])
    .push({ key: items[pair.second].key, kind: pair.kind, })
    partners
    .get_or_init(pair.second, () => [])
    .push({ key: items[pair.first].key, kind: pair.kind, })
  }
  for _, peers in partners {
    peers.sort_by_key(peer => peer.key.0)
  }
  partners
}
