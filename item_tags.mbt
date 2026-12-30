///|
const LIST_ITEM_TAGS = "items.tags"

///|
/// List tags on active matching items. With `top`, only direct tags on
/// matching top-level items count. Name and item filters are independent.
/// Repeated literal `item_tags` must all be present on the same item. Keys
/// and types are also checked on each row: a service scope can include children.
/// Verification reads complete item data at the tag response's library version.
/// When a keyword is combined with key, type, or tag conditions, intersect
/// with Zotero's keyword-only results. `everything` can include children of
/// matching parents; membership is not proof of a text match on each item.
/// Expanded children identified as trashed do not contribute tags.
/// Counts remain the service's library-wide values.
/// Without `top`, active annotations of matched attachments can also supply
/// direct tag evidence. If omitted tag arrays leave candidates unresolved,
/// this raises `InvalidResponse` with operation `tags.membership_unavailable`.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let read : async () -> @zotctl.Page[@zotctl.Tag] = () => {
///     items.tags(top=true, query="C", item_query="Research")
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::tags(
  self : Items,
  top~ : Bool = false,
  query? : String,
  starts_with~ : Bool = false,
  item_query? : String,
  item_query_mode? : String,
  item_tags~ : Array[String] = [],
  item_type? : String,
  item_keys~ : Array[ItemKey] = [],
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[Tag] {
  let operation = LIST_ITEM_TAGS
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  validate_tag_query(query, starts_with, operation)
  validate_tag_query(item_query, false, operation)
  guard !(item_query is Some(q) && q.trim().is_empty()) &&
    (
      item_query_mode is None ||
      (
        item_query is Some(_) &&
        item_query_mode is Some("titleCreatorYear" | "everything")
      )
    ) &&
    item_tags
    .iter()
    .all(name => {
      !name.trim().is_empty() &&
      name.trim() == name[:] &&
      !name.contains("||") &&
      !name.has_prefix("\\-") &&
      !name.iter().any(unsafe_tag_input)
    }) else {
    raise diagnostic(InputError, operation~)
  }
  let type_filter = item_type.map(expression => {
    parse_tag_item_types(expression, operation)
  })
  let route = if top { "items/top" } else { "items" }
  let keyword = []
  let aggregate = []
  for
    (plain, scoped, value) in [
      ("q", "itemQ", item_query),
      ("qmode", "itemQMode", item_query_mode),
    ] {
    if value is Some(value) {
      keyword.push((plain, value))
      aggregate.push((scoped, value))
    }
  }
  let ordinary = keyword.copy()
  for name in item_tags {
    let expression = if name.has_prefix("-") { "\\" + name } else { name }
    ordinary.push(("tag", expression))
    aggregate.push(("itemTag", expression))
  }
  if item_type is Some(kind) {
    ordinary.push(("itemType", kind))
    aggregate.push(("itemType", kind))
  }
  if !item_keys.is_empty() {
    let keys = item_keys.map(key => key.0).join(",")
    ordinary.push(("itemKey", keys))
    aggregate.push(("itemKey", keys))
  }
  if query is Some(q) {
    aggregate.push(("q", q))
  }
  if starts_with {
    aggregate.push(("qmode", "startsWith"))
  }
  let (tags, rows) = self.library.scan_tags(
    tag_query_path(route + "/tags", aggregate),
    operation,
  )
  let rows = filter_tag_names(rows, query, starts_with)
  // Key, type, and tag scopes can expand to children even on /items/top.
  let expands_children = !item_keys.is_empty() ||
    type_filter is Some(_) ||
    !item_tags.is_empty()
  let independent = if expands_children { keyword } else { [] }
  let allow_trashed_children = item_query_mode is Some("everything")
  let (verified, evidence, missing_match) = if top {
    let hits = self.library.read_scoped_tag_items(
      route,
      ordinary,
      independent,
      tags,
      operation~,
      allow_trashed_children=allow_trashed_children && expands_children,
    )
    let top_level = hits.entries.filter(item => {
      item.parent_key(operation~) is None && item.item_type != "annotation"
    })
    guard expands_children || top_level.length() == hits.entries.length() else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    let (matched, missing) = match_item_conditions(
      top_level, item_keys, type_filter, item_tags, operation,
    )
    (matched, hits, missing)
  } else if rows.is_empty() {
    ([], tags, false)
  } else {
    let active = self.library.read_active_tag_items(tags, operation)
    if ordinary.is_empty() {
      (active.entries, active, false)
    } else {
      let hits = self.library.read_scoped_tag_items(
        route,
        ordinary,
        independent,
        active,
        operation~,
        active_scope=true,
        allow_trashed_children~,
      )
      let (matched, missing) = scoped_active_items(
        active.entries,
        hits.entries,
        item_keys,
        type_filter,
        item_tags,
        operation,
      )
      (matched, active, missing)
    }
  }
  let matches = verify_direct_tags(rows, verified, operation, missing_match~)
  evidence.page(matches, offset, size, all)
}

///|
priv struct TagItemTypeFilter {
  negative : Bool
  names : Array[StringView]
}

///|
fn parse_tag_item_types(
  expression : String,
  operation : String,
) -> TagItemTypeFilter raise ClientError {
  let prefixed = expression.strip_prefix("-")
  let types = prefixed.unwrap_or(expression[:])
  let names = types.split("||").map(part => part.trim()).to_array()
  guard names
    .iter()
    .all(name => {
      !name.is_empty() &&
      name.iter().all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9'))
    }) else {
    raise diagnostic(InputError, operation~)
  }
  { negative: prefixed is Some(_), names, }
}

///|
fn tag_query_path(route : String, pairs : Array[(String, String)]) -> String {
  if pairs.is_empty() {
    route
  } else {
    route +
    "?" +
    pairs.map(pair => pair.0 + "=" + percent_encode(pair.1)).join("&")
  }
}

///|
async fn Library::read_tag_items(
  self : Library,
  path : String,
  tags : RecordScan,
  annotations~ : Bool = false,
  allow_trashed_children~ : Bool = false,
  operation~ : String,
) -> RecordScan {
  let (server_id, reply) = self.read_tag_resource(path, operation)
  guard server_id.0 == tags.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~, status=200)
  }
  let version = LibraryVersion(collection_version(reply, operation))
  guard version.0 == tags.version.0 else {
    raise diagnostic(VersionConflict, operation~, status=200)
  }
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let rows = complete_tag_rows(reply, operation)
  let seen : Map[String, Item] = Map([])
  if annotations {
    for item in tags.entries {
      seen[item.key.0] = item
    }
  }
  let mut personal_users = tags.personal_users
  for raw in rows {
    let item = decode_item(raw, server_id, library=self.target_id()) catch {
      _ => raise invalid
    }
    guard item.version.0 <= version.0 else { raise invalid }
    let parent = item.parent_key(operation~)
    guard !annotations || (item.item_type == "annotation" && parent is Some(_)) else {
      raise invalid
    }
    if item.tag_evidence_trashed(operation) {
      // Only the child attachment/note rows added by full-text postprocessing
      // can explain a marked-deleted record in this otherwise live scope.
      guard allow_trashed_children &&
        parent is Some(_) &&
        item.item_type is ("attachment" | "note") else {
        raise invalid
      }
    }
    personal_users = personal_users.observe(item)
    guard !(personal_users is ConflictingPersonalUsers) else {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    if seen.get(item.key.0) is Some(previous) {
      guard previous.raw.stringify() == raw.stringify() else { raise invalid }
    } else {
      seen[item.key.0] = item
    }
  }
  { personal_users, entries: seen.values().to_array(), server_id, version, }
}

///|
fn Item::tag_evidence_trashed(
  self : Item,
  operation : String,
) -> Bool raise ClientError {
  match self.raw {
    { "data": { "deleted": True | Number(1, ..), .. }, .. } => true
    { "data": { "deleted": False | Number(0, ..), .. }, .. } => false
    { "data": { "deleted": _, .. }, .. } =>
      raise diagnostic(InvalidResponse, operation~, status=200)
    _ => false
  }
}

///|
async fn Library::read_active_tag_items(
  self : Library,
  tags : RecordScan,
  operation : String,
) -> RecordScan {
  let items = self.read_tag_items("items", tags, operation~)
  // A plain item response can omit annotations. Read the same active library
  // scope explicitly for attachments, then reject any conflicting duplicates.
  let active = if items.entries
    .iter()
    .any(item => item.item_type == "attachment") {
    self.read_tag_items(
      "items?itemType=annotation",
      items,
      annotations=true,
      operation~,
    )
  } else {
    items
  }
  let attachments = Set::from_array(
    active.entries.filter_map(item => {
      if item.item_type == "attachment" {
        Some(item.key.0)
      } else {
        None
      }
    }),
  )
  for item in active.entries {
    if item.item_type == "annotation" {
      guard item.parent_key(operation~) is Some(parent) &&
        attachments.contains(parent.0) else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
    }
  }
  active
}

///|
async fn Library::read_scoped_tag_items(
  self : Library,
  route : String,
  combined_query : Array[(String, String)],
  independent_query : Array[(String, String)],
  anchor : RecordScan,
  operation~ : String,
  active_scope~ : Bool = false,
  allow_trashed_children~ : Bool,
) -> RecordScan {
  let combined = self.read_tag_items(
    tag_query_path(route, combined_query),
    anchor,
    allow_trashed_children~,
    operation~,
  )
  let active = if active_scope {
    Some(Map::from_array(anchor.entries.map(item => (item.key.0, item))))
  } else {
    None
  }
  if active is Some(by_key) {
    confirm_active_tag_items(by_key, combined.entries, operation)
  }
  if independent_query.is_empty() {
    let entries = combined.entries.filter(item => {
      !item.tag_evidence_trashed(operation)
    })
    return { ..combined, entries, }
  }
  // A nested scope can include children absent from the keyword-only result.
  let keyword = self.read_tag_items(
    tag_query_path(route, independent_query),
    combined,
    allow_trashed_children~,
    operation~,
  )
  if active is Some(by_key) {
    confirm_active_tag_items(by_key, keyword.entries, operation)
  }
  let by_key = Map::from_array(keyword.entries.map(item => (item.key.0, item)))
  let entries = combined.entries.filter(item => {
    guard by_key.get(item.key.0) is Some(corroborated) else { return false }
    guard item.raw.stringify() == corroborated.raw.stringify() else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    !item.tag_evidence_trashed(operation)
  })
  { ..keyword, entries, }
}

///|
fn confirm_active_tag_items(
  by_key : Map[String, Item],
  hits : Array[Item],
  operation : String,
) -> Unit raise ClientError {
  for item in hits {
    let agrees = match by_key.get(item.key.0) {
      Some(confirmed) => confirmed.raw.stringify() == item.raw.stringify()
      // The live scan must omit a marked-deleted expanded child.
      None => item.tag_evidence_trashed(operation)
    }
    guard agrees else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
  }
}

///|
fn scoped_active_items(
  active : Array[Item],
  hits : Array[Item],
  item_keys : Array[ItemKey],
  type_filter : TagItemTypeFilter?,
  item_tags : Array[String],
  operation : String,
) -> (Array[Item], Bool) raise ClientError {
  let (hits, missing) = match_item_conditions(
    hits, item_keys, type_filter, item_tags, operation,
  )
  // Only a confirmed matching attachment can contribute its annotations.
  let matched = Map::from_array(hits.map(item => (item.key.0, item)))
  let verified = active.filter(item => {
    matched.contains(item.key.0) ||
    (
      item.item_type == "annotation" &&
      item.parent_key(operation~) is Some(parent) &&
      matched.get(parent.0) is Some(attachment) &&
      attachment.item_type == "attachment"
    )
  })
  (verified, missing)
}

///|
fn match_item_conditions(
  items : Array[Item],
  keys : Array[ItemKey],
  type_filter : TagItemTypeFilter?,
  required : Array[String],
  operation : String,
) -> (Array[Item], Bool) raise ClientError {
  let keyed = if keys.is_empty() {
    items
  } else {
    let requested = Set::from_array(keys.map(key => key.0))
    items.filter(item => requested.contains(item.key.0))
  }
  let typed = if type_filter is Some(filter) {
    // The service ORs the individual predicates, including for isNot.
    keyed.filter(item => {
      filter.names
      .iter()
      .any(name => (item.item_type[:] == name) != filter.negative)
    })
  } else {
    keyed
  }
  if required.is_empty() {
    return (typed, false)
  }
  let matched = []
  let mut missing = false
  for item in typed {
    match item.direct_tag_pairs(operation) {
      Some(tags) =>
        if required
          .iter()
          .all(name => tags.contains((name, 0L)) || tags.contains((name, 1L))) {
          matched.push(item)
        }
      None => missing = true
    }
  }
  (matched, missing)
}

///|
fn Item::direct_tag_pairs(
  self : Item,
  operation : String,
) -> Set[(String, Int64)]? raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  match self.raw {
    { "data": { "tags": Array(values), .. }, .. } => {
      let pairs = Set([])
      for value in values {
        guard value is { "tag": String(name), .. } &&
          !name.trim().is_empty() &&
          !name.contains("\u{0000}") else {
          raise invalid
        }
        let kind = match value {
          { "type": kind, .. } => nonnegative(kind) catch { _ => raise invalid }
          _ => 0L
        }
        guard kind == 0L || kind == 1L else { raise invalid }
        pairs.insert((name, kind))
      }
      Some(pairs)
    }
    { "data": { "tags": _, .. }, .. } => raise invalid
    _ => None
  }
}

///|
fn verify_direct_tags(
  candidates : Array[Tag],
  items : Array[Item],
  operation : String,
  missing_match~ : Bool = false,
) -> Array[Tag] raise ClientError {
  let direct : Set[(String, Int64)] = Set([])
  let mut missing = missing_match
  for item in items {
    match item.direct_tag_pairs(operation) {
      Some(tags) =>
        for pair in tags {
          direct.insert(pair)
        }
      None => missing = true
    }
  }
  let verified = candidates.filter(tag => {
    direct.contains((tag.tag, tag.tag_type))
  })
  if missing && verified.length() < candidates.length() {
    raise diagnostic(
      InvalidResponse,
      operation="tags.membership_unavailable",
      status=200,
    )
  }
  verified
}
