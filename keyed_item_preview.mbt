///|
const KEYED_ITEM = "items.keyed_write"

///|
/// Accept that a typed write can create a missing key, even if the item
/// existed when previewed. This is not an authorization grant.
///
/// ```mbt check
/// test {
///   let consent : @zotctl.ItemCreationConsent = AllowItemCreation
///   assert_true(consent is AllowItemCreation)
/// }
/// ```
pub(all) enum ItemCreationConsent {
  AllowItemCreation
}

///|
/// A preview bound to one client's instance, library, and item key.
/// `actual_library` identifies the observed account or group when known.
/// Zero is anonymous personal storage; `None` means the preview has no numeric
/// evidence of a personal account. Editing `changes` does not affect the write.
///
/// ```mbt check
/// test {
///   let target = (plan : @zotctl.KeyedItemPreview) => plan.key
///   ignore(target)
/// }
/// ```
pub struct KeyedItemPreview {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  original_version : ObjectVersion?
  changes : Json
  may_create : Bool
  library_version : LibraryVersion
  priv items : Items
  actual_library : Int64?
  priv original : Item?
  priv collections : Array[Collection]
  priv input : KeyedItemInput
  priv payload : Map[String, Json]
}

///|
/// Preview a partial bibliography change. A missing key needs an explicit
/// bibliography type and enough data to create it. A preview does not acquire
/// a grant.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let patch = @zotctl.ItemPatch::parse("{\"title\":\"New title\"}")
///   let preview = async fn() {
///     items.patch_or_create(key, AllowItemCreation, patch, item_type="book")
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Items::patch_or_create(
  self : Items,
  key : ItemKey,
  consent : ItemCreationConsent,
  patch : ItemPatch,
  item_type? : String,
) -> KeyedItemPreview {
  let AllowItemCreation = consent
  self.preview_keyed_item(key, KeyedPatch(patch, item_type))
}

///|
/// Accept both replacing an existing bibliography (omissions clear data) and
/// creating a missing key, including after the last preflight read.
///
/// ```mbt check
/// test {
///   let consent : @zotctl.ItemReplacementConsent = AllowItemReplacementAndCreation
///   assert_true(consent is AllowItemReplacementAndCreation)
/// }
/// ```
pub(all) enum ItemReplacementConsent {
  AllowItemReplacementAndCreation
}

///|
/// Preview a full bibliography replacement. Omitted editable fields, creators,
/// tags and collections are cleared. Previewing acquires no grant.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let draft = @zotctl.NewItem::book({ "title": "Replacement" })
///   let preview = async fn() {
///     items.put_or_create(key, AllowItemReplacementAndCreation, draft)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Items::put_or_create(
  self : Items,
  key : ItemKey,
  consent : ItemReplacementConsent,
  draft : NewItem,
) -> KeyedItemPreview {
  let AllowItemReplacementAndCreation = consent
  guard draft.is_bibliography() else {
    raise diagnostic(InputError, operation=KEYED_ITEM, item_key=key)
  }
  self.preview_keyed_item(key, KeyedPut(draft))
}

///|
priv enum KeyedItemInput {
  KeyedPatch(ItemPatch, String?)
  KeyedPut(NewItem)
}

///|
async fn Items::preview_keyed_item(
  self : Items,
  key : ItemKey,
  input : KeyedItemInput,
) -> KeyedItemPreview {
  let client = self.library.client
  let info = client.attachment_write_server()
  let item = self.read_keyed_item(key, None)
  let library = self.library.target_id()
  let mut actual_library = match library {
    Group(group) => Some(group.0)
    Personal => item.map(row => keyed_item_library(row))
  }
  let mut absent_version = None
  if item is None {
    let (version, library_id) = self.prove_keyed_absence(key, actual_library)
    absent_version = Some(version)
    actual_library = library_id
  }
  let schema = client.schema_at(info)
  let (changes, payload) = input.plan_keyed_fields(schema, key, item)
  let collections = []
  for collection_key in keyed_collection_changes(changes) {
    let row = self.read_keyed_collection(collection_key, actual_library)
    if library is Personal && actual_library is None && row.library_id > 0L {
      // The old /users/0 read cannot anchor absence to this account.
      actual_library = Some(row.library_id)
      guard self.read_keyed_item(key, actual_library) is None else {
        raise diagnostic(VersionConflict, operation=KEYED_ITEM, item_key=key)
      }
      absent_version = None
    }
    collections.push(row)
  }
  let library_version = match absent_version {
    Some(version) => version
    None =>
      self.keyed_item_versions(
        key,
        actual_library,
        item.map(row => row.version),
      )
  }
  {
    server_id: info.server_id,
    library,
    key,
    original_version: item.map(item => item.version),
    changes: @json.parse(changes.stringify(), preserve_number_repr=true) catch {
      _ => panic()
    },
    may_create: payload.contains("itemType"),
    library_version: LibraryVersion(library_version),
    items: self,
    actual_library,
    original: item,
    collections,
    input,
    payload,
  }
}

///|
fn KeyedItemInput::plan_keyed_fields(
  self : KeyedItemInput,
  schema : Schema,
  key : ItemKey,
  item : Item?,
) -> (Json, Map[String, Json]) raise ClientError {
  match self {
    KeyedPatch(patch, item_type) =>
      plan_keyed_patch(schema, key, item, patch, item_type)
    KeyedPut(draft) => plan_keyed_put(schema, key, item, draft)
  }
}

///|
fn plan_keyed_put(
  schema : Schema,
  key : ItemKey,
  item : Item?,
  draft : NewItem,
) -> (Json, Map[String, Json]) raise ClientError {
  let invalid = diagnostic(InputError, operation=KEYED_ITEM, item_key=key)
  let checked = schema.validate_bibliography(draft.to_json())
  guard checked.to_json() is Object(payload) &&
    payload.get("itemType") is Some(String(kind)) else {
    panic()
  }
  let rules = schema.bibliography_rules(kind)
  let before : Map[String, Json] = match item {
    None => Map([])
    Some(item) => {
      guard item.item_type == kind &&
        item.data is Bibliography(_) &&
        item.raw is { "data": Object(data), .. } else {
        raise invalid
      }
      for field, value in data {
        match field {
          "key" | "version" | "itemType" | "dateAdded" | "dateModified" => ()
          "collections" | "creators" | "tags" if value is Array(_) => ()
          "extra" if value is String("") => ()
          "relations" if value is Object(relations) && relations.is_empty() =>
            ()
          "deleted" | "inPublications" if value is False => ()
          _ if !reserved_bibliography_field(field) &&
            rules.fields.get(field) == Some(field) &&
            value is String(_) => ()
          _ => raise invalid
        }
      }
      data
    }
  }
  for field in ["creators", "tags", "collections"] {
    if !payload.contains(field) {
      payload[field] = Json::array([])
    }
  }
  let changes : Map[String, Json] = Map([])
  for field, value in payload {
    if field == "itemType" {
      continue
    }
    add_keyed_put_change(changes, before, field, value)
  }
  for field in before.keys() {
    if !reserved_bibliography_field(field) && !payload.contains(field) {
      add_keyed_put_change(changes, before, field, Json::string(""))
    }
  }
  (
    Json::object(changes),
    if item is Some(_) && changes.is_empty() {
      Map([])
    } else {
      payload
    },
  )
}

///|
fn add_keyed_put_change(
  changes : Map[String, Json],
  before : Map[String, Json],
  field : String,
  value : Json,
) -> Unit {
  let old = before.get(field).unwrap_or(Json::null())
  if !keyed_put_value_matches(field, value, old) {
    changes[field] = { "before": old, "after": value }
  }
}

///|
fn keyed_put_value_matches(
  field : String,
  expected : Json,
  actual : Json,
) -> Bool {
  if field is ("tags" | "collections") && actual is Array(_) {
    equivalent_bibliography_value(field, expected, actual)
  } else {
    update_value_matches(field, expected, actual)
  }
}

///|
fn keyed_item_library(item : Item) -> Int64 {
  @string.parse_int64(item.record_library_id(), radix=10) catch {
    _ => panic()
  }
}

///|
fn plan_keyed_patch(
  schema : Schema,
  key : ItemKey,
  item : Item?,
  patch : ItemPatch,
  item_type : String?,
) -> (Json, Map[String, Json]) raise ClientError {
  let invalid = diagnostic(InputError, operation=KEYED_ITEM, item_key=key)
  match item {
    Some(item) => {
      guard item_type is None || item_type == Some(item.item_type) else {
        raise invalid
      }
      let (changes, row) = preview_bibliography_row(item, patch, schema)
      if item_type is Some(kind) && !row.changed.is_empty() {
        validate_keyed_patch_creation(schema, kind, row.changed)
        row.changed["itemType"] = Json::string(kind)
      }
      (changes, row.changed)
    }
    None => {
      guard item_type is Some(kind) else { raise invalid }
      let fields = @json.parse(patch.text) catch { _ => panic() }
      guard fields is Object(fields) else { panic() }
      let rules = schema.bibliography_rules(kind)
      let creation : Map[String, Json] = { "itemType": Json::string(kind) }
      let seen : Set[String] = Set([])
      for name, value in fields {
        let lookup = if name == "doi" { "DOI" } else { name }
        let field = if lookup == "creators" {
          "creators"
        } else {
          guard rules.fields.get(lookup) is Some(field) &&
            !reserved_bibliography_field(field) else {
            raise invalid
          }
          field
        }
        guard !seen.contains(field) else { raise invalid }
        seen.insert(field)
        if !(value is Null || (field == "creators" && value is Array([]))) {
          creation[field] = value
        }
      }
      let draft = schema.validate_bibliography(Json::object(creation))
      guard draft.to_json() is Object(data) else { panic() }
      let changes : Map[String, Json] = Map([])
      for name, value in data {
        if name != "itemType" {
          changes[name] = { "before": Json::null(), "after": value }
        }
      }
      (Json::object(changes), data)
    }
  }
}

///|
async fn Items::read_keyed_item(
  self : Items,
  key : ItemKey,
  actual : Int64?,
) -> Item? {
  let item = self.read_bibliography_target(
    key,
    actual_library?=actual,
    operation=KEYED_ITEM,
    strict_instance=true,
  ) catch {
    ClientError(f) if f.reason is NotFound => return None
    e => raise e
  }
  guard item.version.0 > 0L else {
    raise diagnostic(
      InvalidResponse,
      operation=KEYED_ITEM,
      status=200,
      item_key=key,
    )
  }
  Some(item)
}

///|
async fn Items::prove_keyed_absence(
  self : Items,
  key : ItemKey,
  actual : Int64?,
  grant? : Authorization,
) -> (Int64, Int64?) {
  let (version, witness) = self.keyed_item_version_table(key, actual, None)
  guard self.library.target_id() is Personal && actual.unwrap_or(0L) == 0L else {
    return (version, actual)
  }
  guard witness is Some((witness_key, witness_version)) else {
    return (version, None)
  }
  if grant is Some(grant) && witness_key.0.contains(grant.key) {
    raise diagnostic(InputError, operation=KEYED_ITEM)
  }
  guard self.read_keyed_item(witness_key, None) is Some(item) &&
    item.version.0 == witness_version else {
    raise diagnostic(VersionConflict, operation=KEYED_ITEM, item_key=key)
  }
  let user = keyed_item_library(item)
  if user == 0L {
    return (version, Some(0L))
  }
  guard actual is None else {
    raise diagnostic(VersionConflict, operation=KEYED_ITEM, item_key=key)
  }
  if grant is Some(grant) && user.to_string().contains(grant.key) {
    raise diagnostic(InputError, operation=KEYED_ITEM)
  }
  let anchored = Some(user)
  guard self.read_keyed_item(key, anchored) is None else {
    raise diagnostic(VersionConflict, operation=KEYED_ITEM, item_key=key)
  }
  (self.keyed_item_versions(key, anchored, None), anchored)
}

///|
async fn Items::keyed_item_versions(
  self : Items,
  key : ItemKey,
  actual : Int64?,
  expected : ObjectVersion?,
) -> Int64 {
  self.keyed_item_version_table(key, actual, expected).0
}

///|
async fn Items::keyed_item_version_table(
  self : Items,
  key : ItemKey,
  actual : Int64?,
  expected : ObjectVersion?,
) -> (Int64, (ItemKey, Int64)?) {
  let (version, versions) = self.read_write_item_versions(
    actual,
    KEYED_ITEM,
    item_key=key,
  )
  guard versions.get(key.0) == expected.map(v => v.0) else {
    raise diagnostic(
      VersionConflict,
      operation=KEYED_ITEM,
      status=200,
      item_key=key,
    )
  }
  let witness = for name, version in versions {
    if name != key.0 {
      break Some((ItemKey(name), version))
    }
  } nobreak {
    None
  }
  (version, witness)
}

///|
async fn Items::read_write_item_versions(
  self : Items,
  actual : Int64?,
  operation : String,
  item_key? : ItemKey,
  catalog_version? : Int32,
  hide_delay? : (BigInt) -> Bool,
) -> (Int64, Map[String, Int64]) {
  let client = self.library.client
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let path = self.library.target_id().collection_api_path(actual)
  let reply = client.read(
    {
      url: client.url + path + "/items?includeTrashed=1&format=versions",
      headers,
      operation,
      require_instance_on_success: true,
    },
    strict_instance=true,
    catalog_version?,
    hide_delay?,
  )
  let status = reply.status
  let invalid = diagnostic(InvalidResponse, operation~, status~, item_key?)
  guard reply.headers.get("Zotero-Server-ID") == Some(server_id.0) else {
    raise invalid
  }
  guard status == 200 else {
    let reason : Reason = match status {
      400 if operation is (TRASH_WRITE | TRASH_DELETE) &&
        self.library.target_id() is Personal &&
        actual.unwrap_or(0L) > 0L => LibraryMismatch
      401 => AuthRequired
      403 => ReadOnly
      404 => NotFound
      _ => HttpError
    }
    raise diagnostic(reason, operation~, status~, item_key?)
  }
  let version = collection_version(reply, operation)
  let body = parse_creation_report(reply.body) catch { _ => raise invalid }
  guard body is Object(versions) &&
    reply.headers.get("Total-Results") is Some(total) &&
    decimal(total) == Some(versions.length()) else {
    raise invalid
  }
  let parsed : Map[String, Int64] = Map([])
  for name, value in versions {
    ignore(ItemKey::parse(name)) catch {
      _ => raise invalid
    }
    let row_version = nonnegative(value) catch { _ => raise invalid }
    guard row_version > 0L && row_version <= version else { raise invalid }
    parsed[name] = row_version
  }
  (version, parsed)
}

///|
fn validate_keyed_patch_creation(
  schema : Schema,
  kind : String,
  changed : Map[String, Json],
) -> Unit raise ClientError {
  let creation : Map[String, Json] = { "itemType": Json::string(kind) }
  for field, value in changed {
    if !(value is String("")) {
      creation[field] = value
    }
  }
  ignore(schema.validate_bibliography(Json::object(creation)))
}
