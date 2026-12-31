///|
const ITEM_UPDATE = "items.update"

///|
/// An item and its proposed field changes. Each changed field has `before`
/// and `after` members; an absent previous field is represented by null.
///
/// ```mbt check
/// test {
///   let changes = (entry : @zotctl.ItemUpdateEntry) => entry.changes
///   ignore(changes)
/// }
/// ```
pub struct ItemUpdateEntry {
  index : Int32
  key : ItemKey
  changes : Json
  failure : Failure?
}

///|
/// Preview of a strict update to an existing item. Previewing does not acquire a grant.
///
/// ```mbt check
/// test {
///   let size = (plan : @zotctl.ItemUpdatePreview) => plan.entries.length()
///   ignore(size)
/// }
/// ```
pub struct ItemUpdatePreview {
  entries : ReadOnlyArray[ItemUpdateEntry]
  server_id : ServerId
  library : LibraryId
  priv items : Items
  priv actual_library : Int64?
  priv kind : ItemUpdateKind
  priv rows : Array[ItemUpdateRow?]
}

///|
priv enum ItemUpdateKind {
  BibliographyFields(ItemPatch)
  DirectMembership(MembershipBinding)
  DirectTags(TagMembershipBinding)
  ImportMembership(ImportSnapshot)
}

///|
fn ItemUpdateKind::is_direct_relationship(self : ItemUpdateKind) -> Bool {
  self is (DirectMembership(_) | DirectTags(_) | ImportMembership(_))
}

///|
priv struct ItemUpdateRow {
  item : Item
  explicit : Map[String, Json]
  changed : Map[String, Json]
  rules : BibliographyRules?
}

///|
/// Preview changes to an existing bibliography in the selected library.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let patch = @zotctl.ItemPatch::parse("{\"DOI\":null}")
///   let preview : async () -> @zotctl.ItemUpdatePreview = () => {
///     items.preview_update(key, patch)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Items::preview_update(
  self : Items,
  key : ItemKey,
  patch : ItemPatch,
) -> ItemUpdatePreview {
  self.preview_update_many([key], patch)
}

///|
/// Preview a same-library selection. A repeated key takes its first input index.
/// An observed personal user ID binds the selection to that account; zero
/// only verifies that the service still reports anonymous access.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let patch = @zotctl.ItemPatch::parse("{\"title\":\"Revision\"}")
///   let plan = async fn() {
///     items.preview_update_many([key], patch, personal_user_id=7L)
///   }
///   ignore(plan)
/// }
/// ```
pub async fn Items::preview_update_many(
  self : Items,
  keys : Array[ItemKey],
  patch : ItemPatch,
  personal_user_id? : Int64,
) -> ItemUpdatePreview {
  guard personal_user_id is None ||
    (
      self.library.target_id() is Personal &&
      personal_user_id.unwrap_or(0L) >= 0L
    ) else {
    raise diagnostic(InputError, operation=ITEM_UPDATE)
  }
  let keys = keys.copy()
  let client = self.library.client
  let info = client.attachment_write_server()
  let schema = client.schema_at(info)
  let seen : Set[String] = Set([])
  let entries = []
  let rows = []
  let mut actual_library = personal_user_id
  for index, key in keys {
    if seen.contains(key.0) {
      continue
    }
    seen.insert(key.0)
    try {
      let item = self.read_bibliography_target(
        key,
        actual_library?=personal_user_id,
      )
      let actual = @string.parse_int64(item.record_library_id(), radix=10)
      guard actual_library is None || actual_library == Some(actual) else {
        raise diagnostic(LibraryMismatch, operation=ITEM_UPDATE)
      }
      actual_library = Some(actual)
      let (changes, row) = preview_bibliography_row(item, patch, schema)
      // Public Json containers are mutable; never share their children with a plan.
      let changes = @json.parse(changes.stringify(), preserve_number_repr=true) catch {
        _ => panic()
      }
      entries.push({ index, key, changes, failure: None, })
      rows.push(Some(row))
    } catch {
      ClientError(failure) if failure.reason is (InputError | NotFound) => {
        entries.push({
          index,
          key,
          changes: Json::object(Map([])),
          failure: Some(failure),
        })
        rows.push(None)
      }
      e => raise e
    }
  }
  {
    entries: ReadOnlyArray::from_array(entries),
    server_id: info.server_id,
    library: self.library.target_id(),
    items: self,
    actual_library,
    kind: BibliographyFields(patch),
    rows,
  }
}

///|
async fn ItemUpdatePreview::read_update_target(
  self : ItemUpdatePreview,
  key : ItemKey,
) -> Item {
  let (operation, catalog_version) = match self.kind {
    DirectTags(_) => (TAG_MEMBERSHIP, None)
    ImportMembership(snapshot) =>
      (
        IMPORT_UPDATE,
        snapshot.schema.map(schema => schema.zotero_schema_version),
      )
    _ => (ITEM_UPDATE, None)
  }
  self.items.read_bibliography_target(
    key,
    actual_library?=self.actual_library,
    operation~,
    strict_instance=operation != ITEM_UPDATE,
    catalog_version?,
  )
}

///|
// The library identity can contradict the route even if the item key is untrusted.
fn item_write_library_conflicts(
  raw : Json,
  library : LibraryId,
  actual_library : Int64?,
) -> Bool {
  guard raw is { "library": Object(identity), .. } else { return false }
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
async fn Items::read_bibliography_target(
  self : Items,
  key : ItemKey,
  actual_library? : Int64,
  operation~ : String = ITEM_UPDATE,
  strict_instance~ : Bool = false,
  catalog_version? : Int32,
  check_bound_anonymous_identity~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
) -> Item {
  let client = self.library.client
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let library = self.library.target_id()
  let path = library.collection_api_path(actual_library)
  // Read the same-instance body on a bound anonymous route so a bad Schema
  // header cannot hide an account conflict and permit another anonymous GET.
  let transport_schema = if check_bound_anonymous_identity {
    None
  } else {
    catalog_version
  }
  let reply = client.read(
    {
      url: client.url + path + "/items/" + key.0,
      headers,
      operation,
      require_instance_on_success: true,
    },
    strict_instance~,
    catalog_version?=transport_schema,
    hide_delay?,
  )
  let status = reply.status
  let invalid = diagnostic(InvalidResponse, operation~, status~)
  match status {
    200 => {
      guard !strict_instance ||
        reply.headers.get("Zotero-Server-ID") == Some(server_id.0) else {
        raise invalid
      }
    }
    404 => {
      guard reply.headers.get("Zotero-Server-ID") == Some(server_id.0) else {
        raise invalid
      }
      raise diagnostic(NotFound, operation~, status~, item_key=key)
    }
    400 if library is Personal && actual_library.unwrap_or(0L) > 0L =>
      raise diagnostic(LibraryMismatch, operation~, status~)
    412 if strict_instance => raise invalid
    412 => raise diagnostic(InstanceChanged, operation~, status~)
    401 => raise diagnostic(AuthRequired, operation~, status~)
    403 => raise diagnostic(ReadOnly, operation~, status~)
    200..<300 | 304 => raise invalid
    _ => raise diagnostic(HttpError, operation~, status~)
  }
  let parsed = Some(parse_creation_report(reply.body)) catch { _ => None }
  if check_bound_anonymous_identity {
    if parsed is Some(raw) &&
      item_write_library_conflicts(raw, library, actual_library) {
      raise diagnostic(LibraryMismatch, operation~, status~)
    }
    if catalog_version is Some(expected) {
      guard schema_response_version(reply.headers) is Some(observed) else {
        raise invalid
      }
      guard observed == expected else {
        raise diagnostic(VersionConflict, operation~, status~)
      }
    }
  }
  guard parsed is Some(raw) else { raise invalid }
  if operation == TAG_MEMBERSHIP &&
    raw is { "key": String(outer), .. } &&
    outer == key.0 &&
    item_write_library_conflicts(raw, library, actual_library) {
    raise diagnostic(LibraryMismatch, operation~, status~)
  }
  guard raw
    is {
      "key": String(name),
      "library": { "type": String(kind), "id": raw_id, .. },
      "data": Object(data),
      ..
    } &&
    name == key.0 &&
    data.get("itemType") is Some(String(item_type)) &&
    !item_type.trim().is_empty() else {
    raise invalid
  }
  if data.get("key") is Some(nested) && nested != Json::string(name) {
    raise invalid
  }
  let id = nonnegative(raw_id) catch { _ => raise invalid }
  let expected_kind = if library is Personal { "user" } else { "group" }
  guard kind == expected_kind &&
    (match library {
      Personal => true
      Group(group) => group.0 == id
    }) &&
    (actual_library is None || actual_library == Some(id)) else {
    raise diagnostic(LibraryMismatch, operation~, status~)
  }
  let header_version = reply.headers
    .get("Last-Modified-Version")
    .bind(value => {
      if !digits(value) {
        return None
      }
      Some(@string.parse_int64(value, radix=10)) catch {
        _ => None
      }
    })
  guard raw is Object(fields) else { raise invalid }
  let object_version = fields
    .get("version")
    .bind(value => Some(nonnegative(value)) catch { _ => None })
  if data.get("version") is Some(value) {
    let nested = nonnegative(value) catch { _ => raise invalid }
    guard (object_version is None || object_version == Some(nested)) &&
      (header_version is None || header_version == Some(nested)) else {
      raise invalid
    }
  }
  let version = match (header_version, object_version) {
    (Some(header), Some(body)) if header == body => ObjectVersion(body)
    (Some(_), Some(_)) => raise invalid
    _ => ObjectVersion(0L)
  }
  // Keep proven identity even when an individual record cannot be patched.
  let data = classify(item_type, data) catch { _ => Unknown }
  { key, library, server_id, version, item_type, data, raw, }
}

///|
fn preview_bibliography_row(
  item : Item,
  patch : ItemPatch,
  schema : Schema,
) -> (Json, ItemUpdateRow) raise ClientError {
  plan_bibliography_fields(item, patch, schema) catch {
    ClientError(f) => {
      let operation = match f.operation.strip_prefix("new_bibliography.") {
        Some(field) => ITEM_UPDATE + "." + field.to_owned()
        None => f.operation
      }
      raise ClientError({ ..f, operation, item_key: Some(item.key), })
    }
  }
}

///|
fn plan_bibliography_fields(
  item : Item,
  patch : ItemPatch,
  schema : Schema,
) -> (Json, ItemUpdateRow) raise ClientError {
  let key = item.key
  let invalid = diagnostic(InputError, operation=ITEM_UPDATE, item_key=key)
  guard item.version.0 > 0L &&
    item.data is Bibliography(_) &&
    item.raw is { "data": Object(data), .. } &&
    !data.contains("parentItem") &&
    data.get("deleted") is (None | Some(False)) else {
    raise invalid
  }
  let rules = schema.bibliography_rules(item.item_type)
  let requested = @json.parse(patch.text) catch { _ => panic() }
  guard requested is Object(requested) else { panic() }
  let changes : Map[String, Json] = Map([])
  let explicit : Map[String, Json] = Map([])
  let changed : Map[String, Json] = Map([])
  for name, value in requested {
    let lookup = if name == "doi" { "DOI" } else { name }
    let field = if lookup == "creators" {
      "creators"
    } else {
      guard rules.fields.get(lookup) is Some(field) else { raise invalid }
      field
    }
    guard !explicit.contains(field) &&
      (field == "creators" || !reserved_bibliography_field(field)) else {
      raise invalid
    }
    let before = data.get(field).unwrap_or(Json::null())
    let after = match (field, value) {
      ("creators", Null) => Json::array([])
      ("creators", Array(creators)) =>
        Json::array(normalize_update_creators(creators, rules.roles))
      ("creators", _) => raise invalid
      (_, Null) => Json::string("")
      (_, String(text)) => Json::string(bibliography_text(text, field))
      _ => raise invalid
    }
    explicit[field] = after
    if !update_value_matches(field, after, before) {
      changed[field] = after
      changes[field] = { "before": before, "after": after }
    }
  }
  if !changes.is_empty() {
    validate_bibliography_replay(data, changed, schema, rules, key)
  }
  (Json::object(changes), { item, explicit, changed, rules: Some(rules), })
}

///|
fn validate_bibliography_replay(
  data : Map[String, Json],
  changed : Map[String, Json],
  schema : Schema,
  rules : BibliographyRules,
  key : ItemKey,
) -> Unit raise ClientError {
  if !(data.get("extra") is (None | Some(String("")))) {
    raise diagnostic(
      InputError,
      operation="items.update.unsafe_extra",
      item_key=key,
    )
  }
  for field, value in data {
    if changed.contains(field) || reserved_bibliography_field(field) {
      continue
    }
    if rules.fields.get(field) == Some("ISBN") && value != Json::string("") {
      // Zotero re-hyphenates ISBNs when replaying old data. The schema
      // cannot establish that a nonempty ISBN is already stable.
      raise diagnostic(
        InputError,
        operation="items.update.unsafe_isbn",
        item_key=key,
      )
    }
    if rules.fields.get(field) is Some(canonical) {
      guard canonical == field && safe_retained_bibliography_field(field, value) else {
        raise diagnostic(
          InputError,
          operation="items.update.unsafe_field",
          item_key=key,
        )
      }
    } else if schema.knows_bibliography_field(field) {
      raise diagnostic(
        InputError,
        operation="items.update.unsafe_field",
        item_key=key,
      )
    }
  }
  if data.get("collections") is Some(collections) {
    // Zotero replays retained memberships and deduplicates them when saving.
    ignore(bibliography_collections(collections)) catch {
      _ =>
        raise diagnostic(
          InputError,
          operation="items.update.unsafe_collections",
          item_key=key,
        )
    }
  }
  if !changed.contains("creators") &&
    data.get("creators") is Some(Array(creators)) {
    let normalized = normalize_update_creators(creators, rules.roles) catch {
      _ =>
        raise diagnostic(
          InputError,
          operation="items.update.unsafe_creators",
          item_key=key,
        )
    }
    guard equivalent_bibliography_value(
      "creators",
      Json::array(normalized),
      Json::array(creators),
    ) else {
      raise diagnostic(
        InputError,
        operation="items.update.unsafe_creators",
        item_key=key,
      )
    }
  }
}
