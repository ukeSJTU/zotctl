///|
const TAG_MEMBERSHIP = "tags.membership"

///|
priv struct TagMembershipBinding {
  name : String
  add : Bool
  parents : Map[String, Item]
}

///|
/// Preview adding a literal, case-sensitive name to the specified items.
/// An existing same-name manual or automatic tag is left unchanged.
/// Previewing does not authorize a write. Use the observed personal user ID
/// to bind a personal selection (zero is anonymous).
///
/// ```mbt check
/// test {
///   let tags = @zotctl.Client::new().personal_library().tags()
///   let item = @zotctl.ItemKey::parse("NATE2345")
///   let preview = async fn() { tags.add_items("组会", [item]) }
///   ignore(preview)
/// }
/// ```
pub async fn Tags::add_items(
  self : Tags,
  name : String,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> ItemUpdatePreview {
  self.preview_tag_membership(name, keys, true, personal_user_id)
}

///|
/// Preview removing only direct associations to the given exact name.
/// Other names and tag types are retained; children are never traversed.
///
/// ```mbt check
/// test {
///   let tags = @zotctl.Client::new()
///     .group_library(@zotctl.GroupId::parse("7"))
///     .tags()
///   let key = @zotctl.ItemKey::parse("NATE2345")
///   let remove = async fn() { tags.remove_items("-keep || later", [key]) }
///   ignore(remove)
/// }
/// ```
pub async fn Tags::remove_items(
  self : Tags,
  name : String,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> ItemUpdatePreview {
  self.preview_tag_membership(name, keys, false, personal_user_id)
}

///|
async fn Tags::preview_tag_membership(
  self : Tags,
  name : String,
  keys : Array[ItemKey],
  add : Bool,
  personal_user_id : Int64?,
) -> ItemUpdatePreview {
  let invalid = diagnostic(InputError, operation=TAG_MEMBERSHIP)
  let library = self.library.target_id()
  guard is_item_tag_name(name) &&
    (
      personal_user_id is None ||
      (library is Personal && personal_user_id.unwrap_or(0L) >= 0L)
    ) else {
    raise invalid
  }
  let keys = keys.copy()
  let items = self.library.items()
  let client = self.library.client
  let info = client.attachment_write_server()
  let mut actual_library = personal_user_id
  let seen : Set[String] = Set([])
  let entries = []
  let rows = []
  let parents = Map([])
  for index, key in keys {
    if seen.contains(key.0) {
      continue
    }
    seen.insert(key.0)
    try {
      let item = items.read_bibliography_target(
        key,
        actual_library?,
        operation=TAG_MEMBERSHIP,
        strict_instance=true,
      )
      actual_library = Some(keyed_item_library(item))
      items.validate_tag_replay(item, info)
      let (before, row) = preview_tag_row(item, name, add)
      if tag_parent_key(item) is Some(key) {
        parents[item.key.0] = items.read_tag_parent(
          item.key,
          key,
          actual_library,
        )
      }
      let changes : Json = {
        "tags": { "before": before, "after": row.explicit["tags"] },
      }
      let changes = @json.parse(changes.stringify(), preserve_number_repr=true) catch {
        _ => panic()
      }
      entries.push({ index, key, changes, failure: None, })
      rows.push(Some(row))
    } catch {
      ClientError(f) if f.reason is (InputError | NotFound) ||
        malformed_membership_snapshot(f) => {
        entries.push({
          index,
          key,
          changes: Json::object(Map([])),
          failure: Some(f),
        })
        rows.push(None)
      }
      e => raise e
    }
  }
  {
    entries: ReadOnlyArray::from_array(entries),
    server_id: info.server_id,
    library,
    items,
    actual_library,
    kind: DirectTags({ name, add, parents, }),
    rows,
  }
}

///|
fn preview_tag_row(
  item : Item,
  name : String,
  add : Bool,
) -> (Json, ItemUpdateRow) {
  guard item.raw is { "data": { "tags": Array(before) as old, .. }, .. } else {
    panic()
  }
  fn matches_name(tag : Json) -> Bool {
    tag is { "tag": String(text), .. } && text == name
  }
  let after = if add {
    let after = before.copy()
    if !before.iter().any(matches_name) {
      after.push({ "tag": name })
    }
    after
  } else {
    before.filter(tag => !matches_name(tag))
  }
  let explicit = { "tags": Json::array(after) }
  let changed = if after == before { Map([]) } else { explicit.copy() }
  (old, { item, explicit, changed, rules: None, })
}

///|
/// Whether a literal name can be used for direct tag updates without trimming
/// or NFC normalization. Conservatively accepts printable ASCII and unified
/// Han in the BMP, but not other scalars whose stability is not established.
///
/// ```mbt check
/// test {
///   assert_true(@zotctl.is_item_tag_name("-组会 C++ || later"))
///   assert_false(@zotctl.is_item_tag_name(" trailing "))
/// }
/// ```
pub fn is_item_tag_name(name : String) -> Bool {
  // Use the same provably NFC-stable scalar subset as retained attachment fields.
  !name.is_empty() &&
  name.trim() == name &&
  attachment_field_nfc_stable(name) &&
  !attachment_has_controls(name)
}

///|
fn direct_tag_types(value : Json) -> Map[String, Int32]? {
  guard value is Array(tags) else { return None }
  let types = Map([])
  for tag in tags {
    guard tag is Object(fields) &&
      fields.get("tag") is Some(String(name)) &&
      is_item_tag_name(name) &&
      !types.contains(name) else {
      return None
    }
    let kind = match fields.get("type") {
      None if fields.length() == 1 => 0
      Some(value) if fields.length() == 2 &&
        bibliography_tag_type(value) is Some(kind) => kind
      _ => return None
    }
    types[name] = kind
  }
  Some(types)
}

///|
fn same_direct_tags(expected : Json, actual : Json) -> Bool {
  guard direct_tag_types(expected) is Some(wanted) &&
    direct_tag_types(actual) is Some(received) else {
    return false
  }
  wanted.length() == received.length() &&
  wanted.iter().all(pair => received.get(pair.0) == Some(pair.1))
}

///|
async fn Items::validate_tag_replay(
  self : Items,
  item : Item,
  info : ServerInfo,
) -> Unit {
  fn reject(problem : String) -> ClientError {
    diagnostic(
      InputError,
      operation=TAG_MEMBERSHIP + "." + problem,
      item_key=item.key,
    )
  }
  guard item.version.0 > 0L && item.raw is { "data": Object(fields), .. } else {
    raise reject("invalid_snapshot")
  }
  guard fields.get("deleted") is (None | Some(False)) else {
    raise reject("not_live")
  }
  guard item.data is Bibliography(_) ||
    item.item_type is ("note" | "attachment") else {
    raise reject("unsupported_type")
  }
  if item.item_type == "attachment" &&
    fields.get("linkMode") != Some(Json::string("linked_url")) {
    raise reject("unsafe_attachment")
  }
  guard fields.get("tags").bind(direct_tag_types) is Some(_) else {
    raise reject("invalid_tags")
  }
  if tag_parent_key(item) is Some(_) &&
    !(item.item_type is ("note" | "attachment")) {
    raise reject("unsafe_parent")
  }
  if item.data is Bibliography(_) {
    let schema = self.library.client.schema_at(info)
    validate_tag_bibliography_replay(
      item,
      schema,
      reject("unsafe_bibliography"),
    )
    return
  }
  let problem = if item.item_type == "note" {
    "unsafe_note"
  } else {
    "unsafe_attachment"
  }
  guard membership_note_or_link_replay(item, fields) else {
    raise reject(problem)
  }
  if fields.get("collections") is Some(collections) {
    ignore(bibliography_collections(collections)) catch {
      _ => raise reject("invalid_collections")
    }
  }
}

///|
fn validate_tag_bibliography_replay(
  item : Item,
  schema : Schema,
  invalid : ClientError,
) -> Unit raise ClientError {
  let rules = validate_membership_bibliography(item, schema) catch {
    ClientError(f) if f.reason is InputError => raise invalid
    e => raise e
  }
  guard item.raw is { "data": Object(fields), .. } else { raise invalid }
  // Merging an item also replays and NFC-normalizes unchanged fields.
  guard fields
    .iter()
    .all(pair => {
      match pair {
        (name, String(value)) if rules.fields.contains(name) =>
          attachment_field_nfc_stable(value)
        ("creators", Array(creators)) =>
          creators
          .iter()
          .all(creator => {
            creator is Object(values) &&
            values
            .values()
            .all(value => {
              value is String(text) && attachment_field_nfc_stable(text)
            })
          })
        _ => true
      }
    }) else {
    raise invalid
  }
}

///|
fn tag_parent_key(item : Item) -> ItemKey? raise ClientError {
  if item.raw is { "data": { "parentItem": False, .. }, .. } {
    return None
  }
  item.parent_key(operation=TAG_MEMBERSHIP) catch {
    _ => raise unsafe_tag_parent(item.key)
  }
}

///|
fn unsafe_tag_parent(child : ItemKey, status? : Int32) -> ClientError {
  diagnostic(
    InputError,
    operation=TAG_MEMBERSHIP + ".unsafe_parent",
    status?,
    item_key=child,
  )
}

///|
async fn Items::read_tag_parent(
  self : Items,
  child : ItemKey,
  key : ItemKey,
  actual_library : Int64?,
) -> Item {
  let parent = self.read_bibliography_target(
    key,
    actual_library?,
    operation=TAG_MEMBERSHIP,
    strict_instance=true,
  ) catch {
    ClientError(f) if f.reason is NotFound || malformed_membership_snapshot(f) =>
      raise unsafe_tag_parent(child, status?=f.http_status)
    e => raise e
  }
  guard parent.version.0 > 0L &&
    parent.data is Bibliography(_) &&
    parent.raw is { "data": Object(fields), .. } &&
    fields.get("parentItem") is (None | Some(False)) &&
    fields.get("deleted") is (None | Some(False)) else {
    raise unsafe_tag_parent(child)
  }
  parent
}

///|
async fn ItemUpdateOperation::confirm_tag_parent(
  self : ItemUpdateOperation,
  binding : TagMembershipBinding,
  child : ItemKey,
) -> Unit {
  guard binding.parents.get(child.0) is Some(before) else { return }
  let now = self.plan.items.read_tag_parent(
    child,
    before.key,
    self.plan.actual_library,
  )
  let expected = match self.relationship_receipts.get(before.key.0) {
    Some((original, saved)) if same_tag_parent_snapshot(before, original) =>
      saved
    _ => before
  }
  guard same_tag_parent_snapshot(expected, now) else {
    raise diagnostic(
      VersionConflict,
      operation=TAG_MEMBERSHIP + ".unsafe_parent",
      item_key=child,
    )
  }
}

///|
fn same_tag_parent_snapshot(before : Item, now : Item) -> Bool {
  guard before.version.0 == now.version.0 &&
    before.raw is { "data": Object(original), .. } &&
    now.raw is { "data": Object(current), .. } else {
    return false
  }
  original.length() == current.length() &&
  original
  .iter()
  .all(pair => {
    let (field, value) = pair
    current.get(field) is Some(actual) &&
    (
      same_update_json(value, actual) ||
      (field == "tags" && same_direct_tags(value, actual))
    )
  })
}

///|
/// Identifiers to suppress in a displayed tag-write report after a credential
/// collision. Entry indexes refer to the original selection, not a batch.
/// No credential value is included.
///
/// ```mbt check
/// test {
///   let indexes = (mask : @zotctl.ItemUpdateRedactions) => mask.entry_indices
///   ignore(indexes)
/// }
/// ```
pub struct ItemUpdateRedactions {
  server_id : Bool
  library : Bool
  entry_indices : ReadOnlyArray[Int32]
}

///|
/// Return display markers after a tag grant collision. Use these
/// to omit only the affected identifiers while reporting independent results.
///
/// ```mbt check
/// test {
///   let display_mask = (attempt : @zotctl.ItemUpdateOperation) => {
///     attempt.report_redactions()
///   }
///   ignore(display_mask)
/// }
/// ```
pub fn ItemUpdateOperation::report_redactions(
  self : ItemUpdateOperation,
) -> ItemUpdateRedactions? {
  self.redactions
}

///|
fn ItemUpdateOperation::check_tag_grant(
  self : ItemUpdateOperation,
  binding : TagMembershipBinding,
  pending : Array[(Int32, ItemUpdateRow)],
  path : String,
  grant : Authorization,
) -> Unit raise ClientError {
  let plan = self.plan
  let server_id = plan.server_id.0.contains(grant.key)
  let library_label = match plan.library {
    Personal => "personal"
    Group(id) => "group:\{id.0}"
  }
  let library = library_label.contains(grant.key)
  let entries = plan.entries
    .iter()
    .filter_map(entry => {
      if entry.key.0.contains(grant.key) {
        Some(entry.index)
      } else {
        None
      }
    })
    .to_array()
  guard !server_id &&
    !library &&
    entries.is_empty() &&
    !path.contains(grant.key) &&
    !binding.name.contains(grant.key) &&
    binding.parents.values().all(parent => !parent.key.0.contains(grant.key)) &&
    pending
    .iter()
    .all(pair => {
      guard pair.1.explicit.get("tags") is Some(Array(tags)) else {
        return false
      }
      tags
      .iter()
      .all(tag => {
        tag is { "tag": String(name), .. } && !name.contains(grant.key)
      })
    }) else {
    self.redactions = Some({
      server_id,
      library,
      entry_indices: ReadOnlyArray::from_array(entries),
    })
    raise diagnostic(
      InputError,
      operation=TAG_MEMBERSHIP + ".credential_collision",
    )
  }
}

///|
fn tag_library_conflicts(
  raw : Json,
  key : ItemKey,
  library : LibraryId,
  actual_library : Int64?,
) -> Bool {
  guard raw is { "key": String(outer), "library": Object(identity), .. } &&
    outer == key.0 else {
    return false
  }
  let expected_kind = if library is Personal { "user" } else { "group" }
  if identity.get("type") is Some(String(kind)) &&
    kind is ("user" | "group") &&
    kind != expected_kind {
    return true
  }
  guard identity.get("id") is Some(raw_id) else { return false }
  let id = nonnegative(raw_id) catch { _ => return false }
  match library {
    Personal => actual_library is Some(expected) && id != expected
    Group(group) => id != group.0
  }
}

///|
fn tag_receipt_library_conflicts(
  successful : Map[String, Json],
  pending : Array[(Int32, ItemUpdateRow)],
) -> Set[String] {
  let selected = Map::from_array(
    pending.map(pair => (pair.1.item.key.0, pair.1.item)),
  )
  let conflicts = Set([])
  for raw in successful.values() {
    if raw is { "key": String(key), .. } &&
      selected.get(key) is Some(item) &&
      tag_library_conflicts(
        raw,
        item.key,
        item.library,
        Some(keyed_item_library(item)),
      ) {
      conflicts.insert(key)
    }
  }
  conflicts
}

///|
async fn ItemUpdateOperation::confirm_tag_schema(
  self : ItemUpdateOperation,
  before : ServerInfo,
) -> Unit {
  errdefer self.invalidate_skipped_bibliography_evidence()
  let current = self.plan.items.library.client.attachment_write_server()
  guard current.zotero_schema_version == before.zotero_schema_version else {
    raise diagnostic(VersionConflict, operation=TAG_MEMBERSHIP)
  }
}
