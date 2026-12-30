///|
/// The planned disposition of one source row. Duplicate positions are zero based.
///
/// ```mbt check
/// test {
///   let first = (action : @import.ImportAction) => action is Duplicate(0)
///   ignore(first)
/// }
/// ```
pub enum ImportAction {
  Create
  Existing
  Duplicate(Int32)
  Review
  Failed
}

///|
/// Pairwise match evidence. Library matches include the actual trash state.
///
/// ```mbt check
/// test {
///   let recycled = (candidate : @import.ImportCandidate) => {
///     candidate is ExactLibraryCandidate(_, true)
///   }
///   ignore(recycled)
/// }
/// ```
pub enum ImportCandidate {
  ExactLibraryCandidate(@sdk.ItemKey, Bool)
  MetadataLibraryCandidate(@sdk.ItemKey, Bool)
  MetadataInputCandidate(Int32)
}

///|
/// The local validation or matching reason for a failed or review row.
///
/// ```mbt check
/// test {
///   let invalid = (reason : @import.ImportIssue) => reason is InvalidRow
///   ignore(invalid)
/// }
/// ```
pub enum ImportIssue {
  InvalidRow
  UnavailableCollection
  InvalidDoi
  UnstableDoi
  UncertainTagName
  UnsupportedType
  IncompleteMetadata
  ExactMatches
  MetadataMatches
}

///|
/// One ordered import decision and the outbound data, if creation is planned.
///
/// ```mbt check
/// test {
///   let position = (entry : @import.ImportEntry) => entry.index
///   ignore(position)
/// }
/// ```
pub struct ImportEntry {
  index : Int32
  action : ImportAction
  issue : ImportIssue?
  key : @sdk.ItemKey?
  write : Json?
  candidates : Array[ImportCandidate]
}

///|
/// A read-only plan against a single target library observation.
///
/// ```mbt check
/// test {
///   let count = (plan : @import.ImportPlan) => plan.entries().length()
///   ignore(count)
/// }
/// ```
struct ImportPlan {
  target : @sdk.ImportSnapshot
  input : ImportInput
  rows : Array[PlannedImportRow]
}

///|
/// Return the original rows for review, isolated from execution state.
///
/// ```mbt check
/// test {
///   let source = (plan : @import.ImportPlan) => plan.source_rows()
///   ignore(source)
/// }
/// ```
pub fn ImportPlan::source_rows(self : ImportPlan) -> Array[Json] {
  self.input.rows()
}

///|
/// Return the selected instance, library, account observation and version.
///
/// ```mbt check
/// test {
///   let target = (plan : @import.ImportPlan) => plan.target()
///   ignore(target)
/// }
/// ```
pub fn ImportPlan::target(
  self : ImportPlan,
) -> (@sdk.ServerId, @sdk.LibraryId, Int64?, @sdk.LibraryVersion) {
  let target = self.target
  (target.server_id, target.library, target.user_id, target.version)
}

///|
priv struct PlannedImportRow {
  action : ImportAction
  issue : ImportIssue?
  key : @sdk.ItemKey?
  draft : @sdk.NewItem?
  candidates : Array[ImportCandidate]
}

///|
fn planned_row(
  action : ImportAction,
  issue~ : ImportIssue? = None,
  draft~ : @sdk.NewItem? = None,
  key~ : @sdk.ItemKey? = None,
  candidates~ : Array[ImportCandidate] = [],
) -> PlannedImportRow {
  { action, issue, key, draft, candidates, }
}

///|
/// Return decisions in source order. Outbound JSON is copied on each call.
///
/// ```mbt check
/// test {
///   let rows = (plan : @import.ImportPlan) => plan.entries()
///   ignore(rows)
/// }
/// ```
pub fn ImportPlan::entries(self : ImportPlan) -> Array[ImportEntry] {
  self.rows.mapi((index, row) => {
    index,
    action: row.action,
    issue: row.issue,
    key: match row.action {
      Duplicate(first) => self.rows[first].key
      _ => row.key
    },
    write: row.draft.map(item => item.to_json()),
    candidates: row.candidates.copy(),
  })
}

///|
/// Plan an import using the selected library. This does not authorize a write.
///
/// ```mbt check
/// test {
///   let library = @sdk.Client::new().personal_library()
///   let plan : async (@import.ImportInput) -> @import.ImportPlan = input => {
///     @import.plan_import(library, input)
///   }
///   ignore(plan)
/// }
/// ```
pub async fn plan_import(
  library : @sdk.Library,
  input : ImportInput,
  tags~ : ArrayView[String] = [],
  collection? : @sdk.CollectionSelector,
) -> ImportPlan {
  let tags = tags.to_owned()
  let collection = collection.map(selector => {
    match selector {
      Path(path) => @sdk.Path(path.copy())
      _ => selector
    }
  })
  for tag in tags {
    guard !tag.is_empty() &&
      @sdk.import_trim_text(tag) == tag[:] &&
      !tag
      .iter()
      .any(c => {
        c
        is ('\u{0000}'..<='\u{001F}'
        | '\u{007F}'..<='\u{009F}'
        | '\u{2028}'
        | '\u{2029}')
      }) else {
      raise InvalidImportTag
    }
  }
  let scan = library.items().scan_import(with_schema=true)
  let raw_rows = input.rows()
  let (snapshot, destination) = if collection is Some(_) ||
    raw_rows.iter().any(row => row is { "collections": [_, ..], .. }) {
    scan.bind_collections(selector?=collection)
  } else {
    (scan, None)
  }
  guard snapshot.schema is Some(schema) else {
    abort("requested import schema")
  }
  let library_by_doi : Map[String, Array[ImportCandidate]] = Map([])
  let target = snapshot.entries.copy()
  target.sort_by_key(row => row.item.key.0)
  let inputs = Array::make(raw_rows.length(), @duplicates.MatchInput::new())
  for row in target {
    guard row.item.data is Bibliography(data) else {
      abort("non-bibliographic import scan row")
    }
    let metadata = @duplicates.MatchInput::from_bibliography(data)
    inputs.push(metadata)
    if metadata.doi is Valid(doi) {
      library_by_doi
      .get_or_init(doi, () => [])
      .push(ExactLibraryCandidate(row.item.key, row.recycled))
    }
  }
  let remaining : Set[Int32] = Set([])
  let first_by_doi : Map[String, Int32] = Map([])
  let rows = raw_rows.mapi((index, row) => {
    let prepared = schema.prepare_import_draft(row) catch {
      @sdk.ClientError(failure) if failure.reason is InputError =>
        return planned_row(Failed, issue=Some(InvalidRow))
      error => raise error
    }
    guard prepared.data.collections
      .iter()
      .all(key => snapshot.contains_collection(key)) else {
      return planned_row(Failed, issue=Some(UnavailableCollection))
    }
    let metadata = @duplicates.MatchInput::from_bibliography(prepared.data)
    match metadata.doi {
      Invalid => return planned_row(Review, issue=Some(InvalidDoi))
      Valid(doi) => {
        if first_by_doi.get(doi) is Some(first) {
          return planned_row(Duplicate(first))
        }
        first_by_doi[doi] = index
        if library_by_doi.get(doi) is Some(candidates) {
          inputs[index] = metadata
          return match candidates {
            [ExactLibraryCandidate(key, false)] =>
              planned_row(Existing, key=Some(key), candidates~)
            _ => planned_row(Review, issue=Some(ExactMatches), candidates~)
          }
        }
      }
      Missing => ()
    }
    inputs[index] = metadata
    remaining.insert(index)
    guard prepared.mapped else {
      return planned_row(Review, issue=Some(UnsupportedType))
    }
    guard !prepared.data.title.trim().is_empty() &&
      (!(metadata.doi is Missing) || metadata.has_metadata()) &&
      prepared.draft is Some(draft) else {
      return planned_row(Review, issue=Some(IncompleteMetadata))
    }
    guard prepared.doi_write_stable else {
      return planned_row(Review, issue=Some(UnstableDoi))
    }
    let merged = append_import_memberships(schema, draft, tags[:], destination) catch {
      _ => return planned_row(Failed, issue=Some(InvalidRow))
    }
    guard merged is Some(draft) else {
      return planned_row(Review, issue=Some(UncertainTagName))
    }
    planned_row(Create, draft=Some(draft))
  })
  for
    pair in @duplicates.find_matches(
      inputs,
      selected=index => remaining.contains(index),
      exact_doi=false,
    ) {
    if remaining.contains(pair.first) {
      let peer = if pair.second < rows.length() {
        MetadataInputCandidate(pair.second)
      } else {
        let row = target[pair.second - rows.length()]
        MetadataLibraryCandidate(row.item.key, row.recycled)
      }
      rows[pair.first].candidates.push(peer)
    }
    if remaining.contains(pair.second) {
      rows[pair.second].candidates.push(MetadataInputCandidate(pair.first))
    }
  }
  for index in remaining {
    let row = rows[index]
    if !row.candidates.is_empty() {
      rows[index] = {
        ..row,
        action: Review,
        issue: Some(MetadataMatches),
        draft: None,
      }
    }
  }
  { target: snapshot, input, rows, }
}

///|
fn append_import_memberships(
  schema : @sdk.Schema,
  draft : @sdk.NewItem,
  tags : ArrayView[String],
  destination : @sdk.CollectionKey?,
) -> @sdk.NewItem? raise @sdk.ClientError {
  guard !tags.is_empty() || destination is Some(_) else { return Some(draft) }
  guard draft.to_json() is Object(fields) else {
    abort("invalid bibliography draft")
  }
  let rows = match fields.get("tags") {
    Some(Array(rows)) => rows
    _ => []
  }
  let seen : Set[String] = Set([])
  let mut has_automatic = false
  let mut has_unstable_automatic = false
  for row in rows {
    guard row is { "tag": String(name), .. } else {
      abort("invalid bibliography tag")
    }
    let trimmed = @sdk.import_trim_text(name).to_owned()
    seen.insert(trimmed)
    if row is { "type": Number(1, ..), .. } {
      has_automatic = true
      has_unstable_automatic = has_unstable_automatic ||
        !@sdk.is_item_tag_name(trimmed)
    }
  }
  for tag in tags {
    guard seen.insert_and_check(tag) else { continue }
    // Only proven stable, distinct names can safely coexist with an
    // automatic tag when Zotero normalizes both names before storing them.
    if has_unstable_automatic || (has_automatic && !@sdk.is_item_tag_name(tag)) {
      return None
    }
    rows.push({ "tag": Json::string(tag) })
  }
  if !tags.is_empty() {
    fields["tags"] = Json::array(rows)
  }
  if destination is Some(key) {
    let collections = match fields.get("collections") {
      Some(Array(collections)) => collections
      _ => []
    }
    let value = Json::string(key.0)
    if !collections.contains(value) {
      collections.push(value)
    }
    fields["collections"] = Json::array(collections)
  }
  Some(schema.new_item(Json::object(fields).stringify()))
}
