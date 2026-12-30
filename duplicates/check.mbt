///|
/// Select a read-only rule for a library check.
///
/// ```mbt check
/// test {
///   let rule : @duplicates.CheckRule = MissingAttachment
///   assert_true(rule is MissingAttachment)
/// }
/// ```
pub(all) enum CheckRule {
  Duplicates
  MissingDoi
  MissingAttachment
}

///|
/// One affected bibliography and its reasons, in rule order.
///
/// ```mbt check
/// test {
///   let count = (entry : @duplicates.CheckEntry) => entry.reasons.length()
///   ignore(count)
/// }
/// ```
pub struct CheckEntry {
  key : @sdk.ItemKey
  reasons : Array[CheckRule]
  partners : Array[DuplicatePartner]
}

///|
/// A stable, key-sorted report from a complete scan of one library version.
///
/// ```mbt check
/// test {
///   let keys = (result : @duplicates.CheckReport) => {
///     result.entries.map(e => e.key.0)
///   }
///   ignore(keys)
/// }
/// ```
pub struct CheckReport {
  server_id : @sdk.ServerId
  library : @sdk.LibraryId
  user_id : Int64?
  version : @sdk.LibraryVersion
  entries : Array[CheckEntry]
}

///|
/// Check one library, optionally restricted to one bibliographic item type.
/// The default runs all rules. Specify `rules` to only collect evidence needed
/// for those rules. No items or files are modified or opened by this SDK.
///
/// ```mbt check
/// test {
///   let library = @sdk.Client::new().personal_library()
///   let check : async () -> @duplicates.CheckReport = () => {
///     @duplicates.check_library_rules(
///       library,
///       rules=[MissingAttachment],
///       item_type="book",
///     )
///   }
///   ignore(check)
/// }
/// ```
pub async fn check_library_rules(
  library : @sdk.Library,
  rules~ : ArrayView[CheckRule] = [Duplicates, MissingDoi, MissingAttachment],
  item_type? : String,
) -> CheckReport {
  let check_duplicates = rules.iter().any(rule => rule is Duplicates)
  let check_doi = rules.iter().any(rule => rule is MissingDoi)
  let check_files = rules.iter().any(rule => rule is MissingAttachment)
  let scan = library
    .items()
    .scan_library_check(doi=check_doi, files=check_files, item_type?)
  let items = scan.items
  let partners = if check_duplicates {
    library_duplicate_partners(items.entries)
  } else {
    Map([])
  }
  let entries = []
  for index, item in items.entries {
    let key = item.key
    let peers = partners.get(index).unwrap_or([])
    let reasons = []
    if !peers.is_empty() {
      reasons.push(Duplicates)
    }
    if check_doi && scan.missing_doi.contains(key.0) {
      reasons.push(MissingDoi)
    }
    if check_files && !scan.file_parents.contains(key.0) {
      reasons.push(MissingAttachment)
    }
    if !reasons.is_empty() {
      entries.push({ key, reasons, partners: peers, })
    }
  }
  entries.sort_by_key(entry => entry.key.0)
  {
    server_id: items.server_id,
    library: items.library,
    user_id: items.user_id,
    version: items.version,
    entries,
  }
}
