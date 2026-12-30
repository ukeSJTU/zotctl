///|
/// An eight-character Zotero collection key, distinct from an item key.
///
/// ```mbt check
/// test {
///   let key : @zotctl.CollectionKey = @zotctl.CollectionKey::parse("ABCD2345")
///   assert_eq(key.0, "ABCD2345")
/// }
/// ```
pub struct CollectionKey(String)

///|
/// Validate a collection key before using it in a request path.
///
/// ```mbt check
/// test {
///   assert_eq(@zotctl.CollectionKey::parse("TREE2345").0, "TREE2345")
/// }
/// ```
pub fn CollectionKey::parse(value : String) -> CollectionKey raise ClientError {
  guard value.length() == 8 &&
    value.iter().all(c => c is ('2'..<='9' | 'A'..<='N' | 'P'..<='Z')) else {
    raise diagnostic(InputError, operation="collection_key")
  }
  CollectionKey(value)
}

///|
/// Browse and prepare collection writes in the selected library.
///
/// ```mbt check
/// test {
///   let collections : @zotctl.Collections = @zotctl.Client::new()
///     .personal_library()
///     .collections()
///   ignore(collections)
/// }
/// ```
struct Collections {
  library : Library
}

///|
/// Select collections without connecting or loading credentials.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   ignore(@zotctl.Client::new().group_library(group).collections())
/// }
/// ```
pub fn Library::collections(self : Library) -> Collections {
  { library: self, }
}

///|
/// A collection's identity, name, parent and unmodified response object.
///
/// ```mbt check
/// test {
///   let name : (@zotctl.Collection) -> String = collection => collection.name
///   ignore(name)
/// }
/// ```
pub struct Collection {
  key : CollectionKey
  name : String
  parent : CollectionKey?
  version : ObjectVersion
  library : LibraryId
  server_id : ServerId
  priv library_id : Int64
  raw : Json
}

///|
/// Read one live collection in the selected library.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("ABCD2345")
///   let read : async () -> @zotctl.Collection = () => collections.get(key)
///   ignore(read)
/// }
/// ```
pub async fn Collections::get(
  self : Collections,
  key : CollectionKey,
) -> Collection {
  match self.read_collection_detail(key, None, "collections.get") {
    Modified(collection) => collection
    NotModified =>
      raise diagnostic(InvalidResponse, operation="collections.get", status=304)
  }
}

///|
/// Revalidate a cached collection using its positive object version, never a
/// page version. A positive personal user ID is pinned to its numeric route.
/// An anonymous personal collection is fetched again without a condition and
/// returns `Modified` only after its body is verified.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let check : async (@zotctl.Collection) -> @zotctl.ConditionalRead[
///     @zotctl.Collection,
///   ] = cached => collections.get_if_modified(cached.key, cached)
///   ignore(check)
/// }
/// ```
pub async fn Collections::get_if_modified(
  self : Collections,
  key : CollectionKey,
  cached : Collection,
) -> ConditionalRead[Collection] {
  let operation = "collections.get_if_modified"
  guard cached.key.0 == key.0 && cached.version.0 > 0L else {
    raise diagnostic(InputError, operation~)
  }
  guard cached.library.same_library(self.library.target_id()) else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  self.read_collection_detail(key, Some(cached), operation)
}

///|
async fn Collections::read_collection_detail(
  self : Collections,
  key : CollectionKey,
  cached : Collection?,
  operation : String,
  write_library? : Int64,
  strict_instance~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
) -> ConditionalRead[Collection] {
  let actual_library = match write_library {
    Some(_) => write_library
    None => cached.map(c => c.library_id)
  }
  let (id, reply) = self.collection_read(
    "collections/\{key.0}",
    operation,
    conditional=cached.map(c => (c.server_id, c.version.0)),
    actual_library?,
    strict_instance~,
    hide_delay?,
  )
  if reply.status == 304 && cached is Some(previous) {
    validate_collection_not_modified(reply, previous.version.0, operation)
    return NotModified
  }
  let invalid = diagnostic(InvalidResponse, operation~, status=reply.status)
  match reply.status {
    200 => ()
    404 => {
      guard reply.headers.get("Zotero-Server-ID") == Some(id.0) else {
        raise invalid
      }
      raise diagnostic(NotFound, operation~, status=404)
    }
    _ => reply.require_collection_success(operation)
  }
  let collection = self.decode_collection(
    collection_json(reply, operation),
    id,
    operation,
  )
  guard collection.key.0 == key.0 &&
    collection_version(reply, operation) == collection.version.0 else {
    raise invalid
  }
  if actual_library is Some(id) && id != collection.library_id {
    raise diagnostic(LibraryMismatch, operation~, status=200)
  }
  Modified(collection)
}

///|
async fn Collections::collection_read(
  self : Collections,
  path : String,
  operation : String,
  conditional~ : (ServerId, Int64)? = None,
  actual_library? : Int64,
  strict_instance~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
  catalog_version? : Int32,
) -> (ServerId, Reply) {
  let client = self.library.client
  let (id, headers) = client.bound_headers(strict_instance=true)
  let library = self.library.target_id()
  let library_path = library.collection_api_path(actual_library)
  // `/users/0` follows the current account; an empty 304 cannot prove it.
  let anchored = library is Group(_) ||
    (actual_library is Some(user) && user > 0L)
  if conditional is Some((cached_id, version)) {
    guard cached_id.0 == id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    if anchored {
      headers["If-Modified-Since-Version"] = version.to_string()
    }
  }
  let reply = client.read(
    {
      url: client.url + library_path + "/" + path,
      headers,
      operation,
      require_instance_on_success: true,
    },
    strict_instance~,
    hide_delay?,
    catalog_version?,
  )
  if reply.status == 304 && (!anchored || conditional is None) {
    raise diagnostic(InvalidResponse, operation~, status=304)
  }
  if (reply.status == 200 || reply.status == 304) &&
    reply.headers.get("Zotero-Server-ID") != Some(id.0) {
    raise diagnostic(InvalidResponse, operation~, status=reply.status)
  }
  (id, reply)
}

///|
fn LibraryId::collection_api_path(
  self : LibraryId,
  actual_library : Int64?,
) -> String {
  match (self, actual_library) {
    (Personal, Some(user)) if user > 0L => "users/\{user}"
    _ => self.api_path()
  }
}

///|
fn validate_collection_not_modified(
  reply : Reply,
  requested : Int64,
  operation : String,
) -> Unit raise ClientError {
  guard requested > 0L && collection_version(reply, operation) <= requested else {
    raise diagnostic(InvalidResponse, operation~, status=304)
  }
}

///|
fn collection_json(reply : Reply, operation : String) -> Json raise ClientError {
  @json.parse(
    @utf8.decode(reply.body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise diagnostic(InvalidResponse, operation~, status=reply.status)
  }
}

///|
fn collection_version(
  reply : Reply,
  operation : String,
) -> Int64 raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=reply.status)
  guard reply.headers.get("Last-Modified-Version") is Some(value) &&
    digits(value) else {
    raise invalid
  }
  @string.parse_int64(value, radix=10) catch {
    _ => raise invalid
  }
}

///|
fn Collections::decode_collection(
  self : Collections,
  raw : Json,
  server_id : ServerId,
  operation : String,
) -> Collection raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard raw
    is {
      "key": String(value),
      "version": ver,
      "library": { "type": String(kind), "id": lib, .. },
      "data": Object(data),
      ..
    } &&
    data.get("name") is Some(String(name)) &&
    !name.trim().is_empty() else {
    raise invalid
  }
  let key = CollectionKey::parse(value) catch { _ => raise invalid }
  let version = nonnegative(ver) catch { _ => raise invalid }
  let library_id = nonnegative(lib) catch { _ => raise invalid }
  let library = self.library.target_id()
  let belongs = match library {
    Personal => kind == "user"
    Group(group) => kind == "group" && library_id == group.0
  }
  guard belongs else {
    raise diagnostic(LibraryMismatch, operation~, status=200)
  }
  let parent = match data.get("parentCollection") {
    Some(False) => None
    Some(String(value)) if value != key.0 =>
      Some(CollectionKey::parse(value) catch { _ => raise invalid })
    _ => raise invalid
  }
  if data.get("key") is Some(nested) && nested != Json::string(key.0) {
    raise invalid
  }
  if data.get("version") is Some(nested) &&
    (nonnegative(nested) catch { _ => raise invalid }) != version {
    raise invalid
  }
  guard data.get("deleted") is (None | Some(False)) else { raise invalid }
  {
    key,
    name,
    parent,
    version: ObjectVersion(version),
    library,
    server_id,
    library_id,
    raw,
  }
}

///|
/// Browse a page of live collections. `top` selects roots only; `since`
/// returns objects changed after a library version, not deletion records.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let page : async () -> @zotctl.Page[@zotctl.Collection] = () => {
///     collections.list(top=true, limit=10, since=0L)
///   }
///   ignore(page)
/// }
/// ```
pub async fn Collections::list(
  self : Collections,
  start? : Int32,
  limit? : Int32,
  top~ : Bool = false,
  all~ : Bool = false,
  since? : Int64,
) -> Page[Collection] {
  let operation = "collections.list"
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  if !all {
    return self.collection_list_page(offset, size, top, since)
  }
  let mut library_id = None
  scan_live_collection_pages(
    (start, limit) => {
      let page = self.collection_list_page(start, limit, top, since)
      if !page.entries.is_empty() {
        let actual = page.entries[0].library_id
        if library_id is Some(previous) && actual != previous {
          raise diagnostic(LibraryMismatch, operation~, status=200)
        }
        library_id = Some(actual)
      }
      page
    },
    row => row.key.0,
  )
}

///|
async fn Collections::collection_list_page(
  self : Collections,
  start : Int32,
  limit : Int32,
  top : Bool,
  since : Int64?,
) -> Page[Collection] {
  match
    self.read_collection_list(
      start,
      limit,
      top,
      since,
      None,
      "collections.list",
    ) {
    Modified(page) => page
    NotModified =>
      raise diagnostic(
        InvalidResponse,
        operation="collections.list",
        status=304,
      )
  }
}

///|
/// Revalidate one cached page with the same bounds, top scope and since filter.
/// A personal page without a previously proven positive user ID is refetched
/// without a condition. An empty page cannot establish a user ID on its own.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let check : async (@zotctl.Page[@zotctl.Collection]) -> @zotctl.ConditionalRead[
///     @zotctl.Page[@zotctl.Collection],
///   ] = cached => collections.list_if_modified(cached, top=true, limit=10)
///   ignore(check)
/// }
/// ```
pub async fn Collections::list_if_modified(
  self : Collections,
  cached : Page[Collection],
  start~ : Int32 = 0,
  limit~ : Int32 = 20,
  top~ : Bool = false,
  since? : Int64,
) -> ConditionalRead[Page[Collection]] {
  self.read_collection_list(
    start,
    limit,
    top,
    since,
    Some(cached),
    "collections.list_if_modified",
  )
}

///|
async fn Collections::read_collection_list(
  self : Collections,
  start : Int32,
  limit : Int32,
  top : Bool,
  since : Int64?,
  cached : Page[Collection]?,
  operation : String,
  write_library? : Int64,
  hide_delay? : (BigInt) -> Bool,
  catalog_version? : Int32,
) -> ConditionalRead[Page[Collection]] {
  let route = if top { "collections/top" } else { "collections" }
  let query_path = collection_page_path(route, start, limit, since, operation)
  let library = self.library.target_id()
  let actual_library = if cached is Some(page) {
    guard page.identity is Some(origin) &&
      origin.query_path == query_path &&
      page.version.0 > 0L else {
      raise diagnostic(InputError, operation~)
    }
    guard library.same_library(origin.library) else {
      raise diagnostic(LibraryMismatch, operation~)
    }
    origin.actual_library
  } else {
    write_library
  }
  let (id, reply) = self.collection_read(
    query_path,
    operation,
    conditional=cached.map(p => (p.server_id, p.version.0)),
    actual_library?,
    strict_instance=catalog_version is Some(_),
    hide_delay?,
    catalog_version?,
  )
  if reply.status == 304 && cached is Some(previous) {
    validate_collection_not_modified(reply, previous.version.0, operation)
    guard reply.headers.get("Total-Results") is Some(value) &&
      decimal(value) == Some(previous.total) else {
      raise diagnostic(InvalidResponse, operation~, status=304)
    }
    return NotModified
  }
  let page = self.decode_collection_page(
    reply, id, start, limit, top, operation,
  )
  let actual_library = if page.entries is [first, ..] {
    if actual_library is Some(expected) && first.library_id != expected {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    Some(first.library_id)
  } else {
    actual_library
  }
  Modified({ ..page, identity: Some({ query_path, library, actual_library, }), })
}

///|
fn collection_page_path(
  route : String,
  start : Int32,
  limit : Int32,
  since : Int64?,
  operation : String,
) -> String raise ClientError {
  guard start >= 0 && limit > 0 && since.unwrap_or(0L) >= 0L else {
    raise diagnostic(InputError, operation~)
  }
  let base = "\{route}?start=\{start}&limit=\{limit}"
  if since is Some(version) {
    base + "&since=\{version}"
  } else {
    base
  }
}

///|
fn Collections::decode_collection_page(
  self : Collections,
  reply : Reply,
  id : ServerId,
  start : Int32,
  limit : Int32,
  top : Bool,
  operation : String,
) -> Page[Collection] raise ClientError {
  let mut library_id = None
  decode_collection_page(reply, id, start, limit, operation, raw => {
    let collection = self.decode_collection(raw, id, operation)
    guard !top || collection.parent is None else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    if library_id is Some(actual) && actual != collection.library_id {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    library_id = Some(collection.library_id)
    collection
  })
}

///|
fn[T] decode_collection_page(
  reply : Reply,
  server_id : ServerId,
  start : Int32,
  limit : Int32,
  operation : String,
  decode : (Json) -> T raise ClientError,
) -> Page[T] raise ClientError {
  reply.require_collection_success(operation)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let version = LibraryVersion(collection_version(reply, operation))
  guard reply.headers.get("Total-Results") is Some(value) &&
    decimal(value) is Some(total) &&
    collection_json(reply, operation) is Array(rows) &&
    rows.length() <= limit &&
    (if rows.is_empty() {
      start >= total
    } else {
      rows.length() <= total - start
    }) else {
    raise invalid
  }
  let entries = rows.map(decode)
  let next = start + entries.length()
  {
    identity: None,
    personal_users: NoPersonalUser,
    start,
    limit: Some(limit),
    entries,
    total,
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
    version,
    server_id,
    warnings: [],
    sources: Map([]),
  }
}

///|
/// Select by validated key, literal name or complete path of literal names.
///
/// ```mbt check
/// test {
///   let selector : @zotctl.CollectionSelector = Key(
///     @zotctl.CollectionKey::parse("ABCD2345"),
///   )
///   assert_true(selector is Key(_))
/// }
/// ```
pub(all) enum CollectionSelector {
  Key(CollectionKey)
  Name(String)
  Path(Array[String])
}

///|
/// Page through the live direct children of a collection. The parent is checked
/// before and after the request; the page is not an atomic server snapshot.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("ABCD2345")
///   let read : async () -> @zotctl.Page[@zotctl.Collection] = () => {
///     collections.children(Key(key), limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Collections::children(
  self : Collections,
  selector : CollectionSelector,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[Collection] {
  let operation = "collections.children"
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  let (parent, ancestors) = self.collection_selection(selector, operation)
  if all {
    return scan_live_collection_pages(
      (start, limit) => {
        if start != 0 {
          self.confirm_selection(parent, ancestors, operation)
        }
        self.collection_children_page(
          parent, ancestors, start, limit, operation,
        )
      },
      row => row.key.0,
    )
  }
  self.collection_children_page(parent, ancestors, offset, size, operation)
}

///|
async fn Collections::collection_children_page(
  self : Collections,
  parent : Collection,
  ancestors : Array[Collection],
  start : Int32,
  limit : Int32,
  operation : String,
) -> Page[Collection] {
  let path = collection_page_path(
    "collections/\{parent.key.0}/collections",
    start,
    limit,
    None,
    operation,
  )
  let (id, reply) = self.collection_read(path, operation)
  self.confirm_selection(parent, ancestors, operation)
  decode_collection_page(reply, id, start, limit, operation, raw => {
    let child = self.decode_collection(raw, id, operation)
    guard child.library_id == parent.library_id else {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    guard child.parent is Some(actual) && actual.0 == parent.key.0 else {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    child
  })
}

///|
async fn Collections::confirm_collection(
  self : Collections,
  expected : Collection,
  operation : String,
) -> Unit {
  let current = self.get(expected.key) catch {
    ClientError(f) if f.reason is NotFound =>
      raise diagnostic(VersionConflict, operation~, status=404)
    e => raise e
  }
  guard current.library_id == expected.library_id else {
    raise diagnostic(LibraryMismatch, operation~, status=200)
  }
  guard current.server_id.0 == expected.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~, status=200)
  }
  guard current.version.0 == expected.version.0 &&
    current.name == expected.name &&
    current.parent.map(key => key.0) == expected.parent.map(key => key.0) else {
    raise diagnostic(VersionConflict, operation~, status=200)
  }
}

///|
async fn[T] scan_live_collection_pages(
  read : async (Int32, Int32) -> Page[T],
  key : (T) -> String,
) -> Page[T] {
  let seen : Map[String, T] = Map([])
  let mut changed = false
  let mut personal_users = NoPersonalUser
  for page = read(0, 100), bound = 2147483647, previous = None {
    personal_users = personal_users.merge(page.personal_users)
    if previous is Some(version) && page.version.0 != version {
      changed = true
    }
    for row in page.entries {
      let id = key(row)
      if !seen.contains(id) {
        seen[id] = row
      }
    }
    let next = page.start + page.entries.length()
    let end = bound.min(page.total)
    if next >= end {
      let entries = seen.values().to_array()
      break {
        ..page,
        identity: None,
        personal_users,
        start: 0,
        limit: None,
        entries,
        total: entries.length(),
        next_start: None,
        warnings: if changed {
          ["LIBRARY_CHANGED"]
        } else {
          []
        },
      }
    }
    continue read(next, (end - next).min(100)), end, Some(page.version.0)
  }
}
