///|
#derive(Debug)
pub struct ItemKey(String)

///|
/// Validate an eight-character Zotero object key.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   assert_eq(key.0, "ABCD2345")
/// }
/// ```
pub fn ItemKey::parse(value : String) -> ItemKey raise ClientError {
  guard value.length() == 8 &&
    value
    .iter()
    .all(c => (c >= '2' && c <= '9') || (c >= 'A' && c <= 'Z' && c != 'O')) else {
    raise diagnostic(InputError, operation="item_key")
  }
  ItemKey(value)
}

///|
pub struct ObjectVersion(Int64)

///|
pub enum LibraryId {
  Personal
  Group(GroupId)
}

///|
struct Library {
  client : Client
  group_id : GroupId?
}

///|
struct Items {
  library : Library
}

///|
/// Select the current user's library without connecting.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.Client::new().personal_library())
/// }
/// ```
pub fn Client::personal_library(self : Client) -> Library {
  { client: self, group_id: None, }
}

///|
/// Obtain an item handle without connecting, sharing the client's binding.
/// Group libraries support `get`, `get_if_modified`, `get_many`, `list`,
/// `list_if_modified`, `children`, `search`, `tags`, `list_trash`, `trash_tags`,
/// `export_items`, `export_keys`, and `preview_create`. With explicit authorization, they also support
/// single-note `create`, single-batch `create_batch`, and successive batches
/// with `create_many`. Use `Library::notes` to preview and strictly replace
/// an existing group note with explicit authorization.
///
/// ```mbt check
/// test {
///   ignore(@zotctl.Client::new().personal_library().items())
/// }
/// ```
pub fn Library::items(self : Library) -> Items {
  { library: self, }
}

///|
pub struct Item {
  key : ItemKey
  library : LibraryId
  server_id : ServerId
  version : ObjectVersion
  item_type : String
  data : ItemData
  raw : Json
}

///|
fn Library::target_id(self : Library) -> LibraryId {
  match self.group_id {
    None => Personal
    Some(group) => Group(group)
  }
}

///|
fn LibraryId::same_library(self : LibraryId, other : LibraryId) -> Bool {
  match (self, other) {
    (Personal, Personal) => true
    (Group(target), Group(source)) => target.0 == source.0
    _ => false
  }
}

///|
fn LibraryId::api_path(self : LibraryId) -> String {
  match self {
    Personal => "users/0"
    Group(group) => "groups/\{group.0}"
  }
}

///|
/// Read one item from the selected personal or group library. No other library
/// is queried. A group `NotFound` (404) cannot distinguish a missing group from
/// a missing item; without a response instance header, a 404 does not prove
/// which instance answered. This example prepares a deferred read.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(id).items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let read : async () -> @zotctl.GroupId = () => {
///     let item = items.get(key)
///     guard item.library is Group(group) else { fail("expected a group item") }
///     group
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::get(self : Items, key : ItemKey) -> Item {
  self.get_detail(key, require_instance_on_success=false)
}

///|
async fn Items::get_detail(
  self : Items,
  key : ItemKey,
  require_instance_on_success~ : Bool,
) -> Item {
  match self.read_detail(key, None, GET_ITEM, require_instance_on_success~) {
    Modified(item) => item
    NotModified =>
      raise diagnostic(InvalidResponse, status=304, operation=GET_ITEM)
  }
}

///|
pub enum ConditionalRead[T] {
  Modified(T)
  NotModified
}

///|
/// Revalidate a cached item. A different key or nonpositive object version
/// returns `InputError` first. A different library then returns
/// `LibraryMismatch`; neither error sends a request. Only after those checks
/// does a different instance return `InstanceChanged`. HTTP 304 returns
/// `NotModified` without decoding a body.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(id).items()
///   let check : async (@zotctl.Item) -> @zotctl.Item = cached => {
///     match items.get_if_modified(cached.key, cached) {
///       NotModified => cached
///       Modified(item) => item
///     }
///   }
///   ignore(check)
/// }
/// ```
pub async fn Items::get_if_modified(
  self : Items,
  key : ItemKey,
  cached : Item,
) -> ConditionalRead[Item] {
  guard key.0 == cached.key.0 && cached.version.0 > 0 else {
    raise diagnostic(InputError, operation=CHECK_ITEM)
  }
  guard self.library.target_id().same_library(cached.library) else {
    raise diagnostic(LibraryMismatch, operation=CHECK_ITEM)
  }
  self.read_detail(key, Some(cached), CHECK_ITEM)
}

///|
async fn Client::bound_headers(
  client : Client,
  strict_instance~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
) -> (ServerId, Map[@http.CaseInsensitiveString, String]) {
  let id = match client.instance {
    Some(id) => id
    None => client.discover_server(strict_instance~, hide_delay?).server_id
  }
  guard !strict_instance || valid_record_instance(id.0) else {
    raise diagnostic(InvalidResponse, operation="server_info")
  }
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Zotero-Server-ID": id.0,
    "Zotero-API-Version": "3",
  }
  (id, headers)
}

///|
const GET_ITEM = "items.get"

///|
const CHECK_ITEM = "items.get_if_modified"

///|
async fn Items::read_detail(
  self : Items,
  key : ItemKey,
  cached : Item?,
  operation : String,
  require_instance_on_success~ : Bool = false,
  require_instance_on_not_found~ : Bool = false,
) -> ConditionalRead[Item] {
  let client = self.library.client
  let (id, headers) = client.bound_headers(
    strict_instance=is_reading_record_operation(operation) ||
      operation == FULLTEXT_ATTACHMENT,
  )
  if cached is Some(item) {
    guard item.server_id.0 == id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    headers["If-Modified-Since-Version"] = item.version.0.to_string()
  }
  let library = self.library.target_id()
  let reply = client.read({
    url: client.url + library.api_path() + "/items/" + key.0,
    operation,
    headers,
    require_instance_on_success,
  }) catch {
    ClientError(f) if f.reason is HttpError =>
      raise ClientError({ ..f, item_key: Some(key), })
    e => raise e
  }
  if require_instance_on_not_found &&
    reply.status == 404 &&
    reply.headers.get("Zotero-Server-ID") != Some(id.0) {
    raise diagnostic(InvalidResponse, operation~, status=404)
  }
  if reply.status == 304 {
    return NotModified
  }
  guard reply.status == 200 else {
    let reason = match reply.status {
      404 => Reason::NotFound
      401 => AuthRequired
      501 => UnsupportedVersion
      // Upload preflight needs a unique, different instance header to
      // establish replacement; the transport already handles that case.
      412 if operation == ATTACHMENT_UPLOAD => InvalidResponse
      412 => InstanceChanged
      _ => HttpError
    }
    raise diagnostic(reason, operation~, status=reply.status, item_key=key)
  }
  try {
    guard reply.headers.get("Last-Modified-Version") is Some(v) && digits(v) else {
      fail("missing version")
    }
    let version = @string.parse_int64(v, radix=10)
    let item = decode_item(
      @json.parse(
        @utf8.decode(reply.body),
        reject_duplicate_keys=true,
        preserve_number_repr=true,
      ),
      id,
      library~,
    )
    guard item.key.0 == key.0 && item.version.0 == version else {
      fail("inconsistent identity")
    }
    Modified(item)
  } catch {
    _ => raise diagnostic(InvalidResponse, status=200, operation~)
  }
}

///|
fn nonnegative(value : Json) -> Int64 raise {
  let s = value.stringify()
  guard digits(s) else { fail("expected unsigned integer") }
  @string.parse_int64(s, radix=10)
}

///|
fn decode_item(
  raw : Json,
  id : ServerId,
  library~ : LibraryId = Personal,
) -> Item raise {
  guard raw
    is {
      "key": String(k),
      "version": v,
      "library": { "type": String(kind), "id": library_id, .. },
      "data": Object(fields),
      ..
    } else {
    fail("invalid item")
  }
  match library {
    Personal if kind == "user" => ignore(nonnegative(library_id))
    Group(group) if kind == "group" && nonnegative(library_id) == group.0 => ()
    _ => fail("invalid item library")
  }
  let version = nonnegative(v)
  let key = ItemKey::parse(k)
  if fields.get("key") is Some(nested) && nested != Json::string(k) {
    fail("key mismatch")
  }
  if fields.get("version") is Some(nested) && nonnegative(nested) != version {
    fail("version mismatch")
  }
  guard fields.get("itemType") is Some(String(item_type)) &&
    !item_type.trim().is_empty() else {
    fail("missing type")
  }
  {
    key,
    item_type,
    data: classify(item_type, fields),
    library,
    server_id: id,
    version: ObjectVersion(version),
    raw,
  }
}
