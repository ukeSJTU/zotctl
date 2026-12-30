///|
/// The planned disposition of one source row. Duplicate positions are zero based.
///
/// ```mbt check
/// test {
///   let appends = (action : @import.ImportAction) => action is AddToExisting
///   ignore(appends)
/// }
/// ```
pub enum ImportAction {
  Create
  AddToExisting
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
///   let cannot_append = (reason : @import.ImportIssue) => {
///     reason is UnsafeExistingItem
///   }
///   ignore(cannot_append)
/// }
/// ```
pub enum ImportIssue {
  InvalidRow
  UnavailableCollection
  InvalidDoi
  DoiResolutionFailed
  UnstableDoi
  UncertainTagName
  UnsupportedType
  UnmappedCslField
  IncompleteMetadata
  ExactMatches
  MetadataMatches
  UnsafeExistingItem
}

///|
/// One ordered import decision and the outbound data, if a write is planned.
/// `addition` lists only the proposed additions to an existing item.
/// `resolution_source` is present only when a DOI service was identified;
/// `resolution_failure` contains the classified lookup failure, if any.
///
/// ```mbt check
/// test {
///   let evidence = (entry : @import.ImportEntry) => {
///     (entry.index, entry.resolution_source, entry.resolution_failure)
///   }
///   ignore(evidence)
/// }
/// ```
pub struct ImportEntry {
  index : Int32
  action : ImportAction
  issue : ImportIssue?
  key : @sdk.ItemKey?
  write : Json?
  addition : ImportAddition?
  candidates : Array[ImportCandidate]
  resolution_failure : @doi.Failure?
  resolution_source : @doi.Source?
  ignored_service_metadata : Bool
}

///|
/// The original object version and the direct memberships actually to append.
///
/// ```mbt check
/// test {
///   let labels = (addition : @import.ImportAddition) => addition.tags
///   ignore(labels)
/// }
/// ```
pub struct ImportAddition {
  version : @sdk.ObjectVersion
  collections : Array[@sdk.CollectionKey]
  tags : Array[String]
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
  on_existing : ImportExistingPolicy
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
/// Return a copy of the successful resolver's original CSL, before mapping.
/// Offline input and skipped or failed lookups have no resolved record.
///
/// ```mbt check
/// test {
///   let record = (plan : @import.ImportPlan) => plan.resolved_csl(0)
///   ignore(record)
/// }
/// ```
pub fn ImportPlan::resolved_csl(self : ImportPlan, index : Int32) -> Json? {
  self.rows
  .get(index)
  .bind(row => row.resolved_csl)
  .map(text => {
    @json.parse(text, preserve_number_repr=true) catch {
      _ => abort("resolved CSL could not be read")
    }
  })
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
  append : @sdk.ImportAppend?
  candidates : Array[ImportCandidate]
  resolution_failure : @doi.Failure?
  resolution_source : @doi.Source?
  ignored_service_metadata : Bool
  resolved_csl : String?
}

///|
fn planned_row(
  action : ImportAction,
  issue~ : ImportIssue? = None,
  draft~ : @sdk.NewItem? = None,
  key~ : @sdk.ItemKey? = None,
  candidates~ : Array[ImportCandidate] = [],
  resolution_failure? : @doi.Failure,
) -> PlannedImportRow {
  {
    action,
    issue,
    key,
    draft,
    append: None,
    candidates,
    resolution_failure,
    resolution_source: resolution_failure.bind(failure => failure.source),
    ignored_service_metadata: false,
    resolved_csl: None,
  }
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
    write: match row.append {
      Some(append) => Some(append.patch())
      None => row.draft.map(item => item.to_json())
    },
    addition: row.append.map(append => {
      let (version, collection, tags) = append.additions()
      let collections = match collection {
        Some(key) => [key]
        None => []
      }
      { version, collections, tags, }
    }),
    candidates: row.candidates.copy(),
    resolution_failure: row.resolution_failure,
    resolution_source: row.resolution_source,
    ignored_service_metadata: row.ignored_service_metadata,
  })
}

///|
/// How an exact match to an active existing item is handled.
///
/// ```mbt check
/// test {
///   let policy : @import.ImportExistingPolicy = Add
///   assert_true(policy is Add)
/// }
/// ```
pub(all) enum ImportExistingPolicy {
  Skip
  Add
}

///|
/// Plan an import using the selected library. This does not authorize a write.
/// A supplied resolver is used only for DOI-list rows with no exact hit;
/// otherwise the default resolver is used for those lookups.
///
/// ```mbt check
/// test {
///   let library = @sdk.Client::new().personal_library()
///   let plan : async (@import.ImportInput) -> @import.ImportPlan = input => {
///     @import.plan_import(
///       library,
///       input,
///       on_existing=Skip,
///       resolver=@doi.Resolver::new(),
///     )
///   }
///   ignore(plan)
/// }
/// ```
pub async fn plan_import(
  library : @sdk.Library,
  input : ImportInput,
  tags~ : ArrayView[String] = [],
  collection? : @sdk.CollectionSelector,
  resolver? : @doi.Resolver,
  on_existing~ : ImportExistingPolicy = Skip,
) -> ImportPlan {
  guard !(on_existing is Add && tags.is_empty() && collection is None) else {
    raise MissingImportMembership
  }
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
  let scan = library
    .items()
    .scan_import(with_schema=true, track_records=on_existing is Add)
  let raw_rows = input.rows()
  let (snapshot, destination) = if collection is Some(_) ||
    (
      input.format is ZoteroJson &&
      raw_rows.iter().any(row => row is { "collections": [_, ..], .. })
    ) {
    scan.bind_collections(selector?=collection)
  } else {
    (scan, None)
  }
  guard snapshot.schema is Some(schema) else {
    abort("requested import schema")
  }
  let library_by_doi : Map[String, Array[ImportCandidate]] = Map([])
  let target = snapshot.entries.copy()
  let target_by_key = Map::from_array(
    target.map(row => (row.item.key.0, row.item)),
  )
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
  fn exact_decision(
    index : Int32,
    metadata : @duplicates.MatchInput,
    invalid : ImportAction,
  ) -> PlannedImportRow? {
    match metadata.doi {
      Invalid => Some(planned_row(invalid, issue=Some(InvalidDoi)))
      Valid(doi) => {
        if first_by_doi.get(doi) is Some(first) {
          return Some(planned_row(Duplicate(first)))
        }
        first_by_doi[doi] = index
        if library_by_doi.get(doi) is Some(candidates) {
          inputs[index] = metadata
          return Some(
            match candidates {
              [ExactLibraryCandidate(key, false)] => {
                let existing = planned_row(Existing, key=Some(key), candidates~)
                if on_existing is Skip {
                  existing
                } else {
                  let append = snapshot.plan_import_append(
                    target_by_key[key.0],
                    tags[:],
                    collection?=destination,
                  ) catch {
                    _ =>
                      return Some({
                        ..existing,
                        action: Review,
                        issue: Some(UnsafeExistingItem),
                      })
                  }
                  match append {
                    None => existing
                    Some(_) => { ..existing, action: AddToExisting, append, }
                  }
                }
              }
              _ => planned_row(Review, issue=Some(ExactMatches), candidates~)
            },
          )
        }
        None
      }
      Missing => None
    }
  }
  let pending_dois : Array[(Int32, String)] = []
  fn finish_row(
    index : Int32,
    metadata : @duplicates.MatchInput,
    prepared : @sdk.ImportDraft?,
    issue : ImportIssue?,
  ) -> PlannedImportRow {
    guard !(issue is Some(InvalidRow)) else {
      return planned_row(Failed, issue~)
    }
    inputs[index] = metadata
    remaining.insert(index)
    guard prepared is Some(prepared) else { return planned_row(Review, issue~) }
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
  }
  let rows = raw_rows.mapi((index, row) => {
    if input.format is DoiList {
      guard row is String(doi) else { abort("DOI text row") }
      let metadata = @duplicates.MatchInput::new(doi~)
      if exact_decision(index, metadata, Failed) is Some(decision) {
        return decision
      }
      if metadata.doi is Valid(_) {
        pending_dois.push((index, doi))
        return planned_row(Failed, issue=Some(DoiResolutionFailed))
      }
      return planned_row(Failed, issue=Some(InvalidDoi))
    }
    if input.format is CslJson {
      let csl = prepare_csl_import(schema, row)
      let decision = if csl.issue is Some(InvalidRow) {
        planned_row(Failed, issue=csl.issue)
      } else if csl.issue is Some(InvalidDoi) {
        planned_row(Review, issue=csl.issue)
      } else if exact_decision(index, csl.metadata, Review) is Some(decision) {
        decision
      } else {
        finish_row(index, csl.metadata, csl.draft, csl.issue)
      }
      return {
        ..decision,
        ignored_service_metadata: csl.ignored_service_metadata,
      }
    }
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
    if exact_decision(index, metadata, Review) is Some(decision) {
      return decision
    }
    finish_row(index, metadata, Some(prepared), None)
  })
  if !pending_dois.is_empty() {
    let resolver = match resolver {
      Some(resolver) => resolver
      None => @doi.Resolver::new()
    }
    let raw = pending_dois.map(entry => entry.1)
    let resolved = resolver.resolve_many(raw[:])
    snapshot.revalidate()
    for index, resolution in resolved {
      let position = pending_dois[index].0
      match resolution.outcome {
        Failed(failure) => {
          let action : ImportAction = match failure.reason {
            DoiConflict | InvalidRecordDoi => Review
            _ => Failed
          }
          rows[position] = planned_row(
            action,
            issue=Some(DoiResolutionFailed),
            resolution_failure=failure,
          )
        }
        Resolved(record) => {
          guard resolution.normalized_doi is Some(doi) else {
            abort("resolved DOI without a normalized value")
          }
          let csl = prepare_csl_import(schema, record.csl, doi~)
          rows[position] = {
            ..finish_row(position, csl.metadata, csl.draft, csl.issue),
            resolution_source: Some(record.source),
            resolved_csl: Some(record.csl.stringify()),
            ignored_service_metadata: csl.ignored_service_metadata,
          }
        }
      }
    }
  }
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
  { target: snapshot, input, on_existing, rows, }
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
