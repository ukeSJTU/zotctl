///|
fn Reply::require_collection_success(
  reply : Reply,
  operation : String,
) -> Unit raise ClientError {
  guard reply.status == 200 else {
    let reason = match reply.status {
      304 => InvalidResponse
      412 => InstanceChanged
      401 => AuthRequired
      501 => UnsupportedVersion
      _ => HttpError
    }
    raise diagnostic(reason, operation~, status=reply.status)
  }
}

///|
priv struct PageIdentity {
  // Keep the normalized, library-relative path separate to check options first.
  query_path : String
  library : LibraryId
  actual_library : Int64?
}

///|
priv enum ItemPageScope {
  LibraryItems
  TopLevelItems
  ItemsByType(String)
  ItemsByKey(Array[ItemKey])
  DirectChildren(ItemKey)
}

///|
fn decode_page(
  query_path : String,
  library : LibraryId,
  reply : Reply,
  id : ServerId,
  offset : Int32,
  size : Int32,
  operation : String,
  scope~ : ItemPageScope = LibraryItems,
) -> Page[Item] raise ClientError {
  reply.require_collection_success(operation)
  let (total, library_version, values) = try {
    guard reply.headers.get("Total-Results") is Some(n) &&
      decimal(n) is Some(total) &&
      reply.headers.get("Last-Modified-Version") is Some(v) &&
      digits(v) &&
      @json.parse(
        @utf8.decode(reply.body),
        preserve_number_repr=true,
        reject_duplicate_keys=true,
      )
      is Array(values) else {
      fail("invalid page")
    }
    guard values.length() <= size &&
      (if values.is_empty() {
        offset >= total
      } else {
        values.length() <= total - offset
      }) else {
      fail("invalid page bounds")
    }
    (
      total,
      @string.parse_int64(v, radix=10),
      values.map(raw => decode_item(raw, id, library~)),
    )
  } catch {
    _ => raise diagnostic(InvalidResponse, operation~, status=200)
  }

  let mut personal_users = NoPersonalUser
  for item in values {
    personal_users = personal_users.observe(item)
    let link = item.parent_key(operation~)
    if scope is ItemsByType(kind) && item.item_type != kind {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
    if scope is DirectChildren(expected) {
      guard link is Some(actual) && actual.0 == expected.0 else {
        raise diagnostic(InvalidResponse, operation~, status=200)
      }
    }
  }
  let next = offset + values.length()
  {
    personal_users,
    identity: if scope is DirectChildren(_) {
      None
    } else {
      Some({ query_path, library, actual_library: None, })
    },
    entries: values,
    total,
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
    start: offset,
    limit: Some(size),
    server_id: id,
    version: LibraryVersion(library_version),
    sources: Map([]),
    warnings: [],
  }
}

///|
fn ItemQuery::page_path(
  self : ItemQuery,
  scope : ItemPageScope,
  start : Int32,
  limit : Int32,
  since : Int64?,
) -> String {
  let route = match scope {
    LibraryItems | ItemsByType(_) | ItemsByKey(_) => "items"
    TopLevelItems => "items/top"
    DirectChildren(key) => "items/\{key.0}/children"
  }
  let direction = self.direction.unwrap_or(
    if self.sort.has_prefix("date") {
      "desc"
    } else {
      "asc"
    },
  )
  let base = "\{route}?start=\{start}&limit=\{limit}&sort=\{self.sort}&direction=\{direction}"
  let base = if since is Some(n) { base + "&since=\{n}" } else { base }
  let base = if self.keyword.is_empty() {
    base
  } else {
    let mode = if self.fulltext { "everything" } else { "titleCreatorYear" }
    base + "&q=\{percent_encode(self.keyword)}&qmode=\{mode}"
  }
  if scope is ItemsByKey(keys) {
    base + "&itemKey=" + keys.map(key => key.0).join(",")
  } else if scope is ItemsByType(kind) {
    base + "&itemType=" + kind
  } else {
    base
  }
}

///|
/// Read a raw item page from the selected personal or group library. `top`
/// switches the route; it does not turn independent attachments into books.
/// `since` filters changed objects, not deletions. `all` traverses without
/// merging child items; it is not a snapshot. Check warnings after traversal.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(id).items()
///   let read : async () -> @zotctl.Page[@zotctl.Item] = () => {
///     items.list(top=true, since=0L, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::list(
  self : Items,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
  top~ : Bool = false,
  keyword~ : String = "",
  sort~ : String = "dateModified",
  direction? : String,
  since? : Int64,
) -> Page[Item] {
  let query = ItemQuery::new(keyword~, sort~, direction?)
  let scope = if top { TopLevelItems } else { LibraryItems }
  self.list_pages(query, scope, start, limit, all, since, "items.list")
}

///|
async fn Items::list_pages(
  self : Items,
  query : ItemQuery,
  scope : ItemPageScope,
  start : Int32?,
  limit : Int32?,
  all : Bool,
  since : Int64?,
  operation : String,
) -> Page[Item] {
  if all && (start is Some(_) || limit is Some(_)) {
    raise diagnostic(InputError, operation~)
  }
  let (start, limit) = (start.unwrap_or(0), limit.unwrap_or(20))
  query.check_bounds(start, limit, since, operation)
  if all {
    return self.scan_pages(query, scope, since, operation).to_page()
  }
  self.fetch_page(query, scope, start, limit, since, operation)
}

///|
fn ItemQuery::check_bounds(
  query : ItemQuery,
  start : Int32,
  limit : Int32,
  since : Int64?,
  operation : String,
) -> Unit raise ClientError {
  guard query.valid_sort() &&
    start >= 0 &&
    limit > 0 &&
    since.unwrap_or(0L) >= 0L else {
    raise diagnostic(InputError, operation~)
  }
}

///|
priv struct Scan {
  personal_users : PersonalUsers
  records : Map[String, Item]
  server_id : ServerId
  version : LibraryVersion
  warnings : Array[String]
}

///|
fn Scan::to_page(self : Scan) -> Page[Item] {
  let entries = self.records.values().to_array()
  {
    identity: None,
    personal_users: self.personal_users,
    entries,
    total: entries.length(),
    start: 0,
    limit: None,
    next_start: None,
    server_id: self.server_id,
    version: self.version,
    warnings: self.warnings,
    sources: Map([]),
  }
}

///|
async fn Items::scan_pages(
  self : Items,
  query : ItemQuery,
  scope : ItemPageScope,
  since : Int64?,
  operation : String,
) -> Scan {
  let records : Map[String, Item] = Map([])
  let mut version = 0L
  let mut changed = false
  let mut personal_users = NoPersonalUser
  // Follow offsets, never URLs supplied in Link. Shrink the initial bound
  // after deletions and do not chase concurrent additions indefinitely.
  for offset = 0, size = 100, bound = 2147483647 {
    let page = self.fetch_page(query, scope, offset, size, since, operation)
    let (values, total, library_version) = (
      page.entries,
      page.total,
      page.version.0,
    )
    if offset > 0 && version != library_version {
      changed = true
    }
    version = library_version
    for item in values {
      personal_users = personal_users.observe(item)
      if !records.contains(item.key.0) {
        records[item.key.0] = item
      }
    }
    let next = offset + values.length()
    let end = if total < bound { total } else { bound }
    if next >= end {
      break
    }
    continue next, if end - next < 100 { end - next } else { 100 }, end
  }

  {
    records,
    personal_users,
    server_id: self.library.client.instance.unwrap(),
    version: LibraryVersion(version),
    warnings: if changed {
      ["LIBRARY_CHANGED"]
    } else {
      []
    },
  }
}

///|
async fn Items::fetch_page(
  self : Items,
  query : ItemQuery,
  scope : ItemPageScope,
  start : Int32,
  limit : Int32,
  since : Int64?,
  operation : String,
) -> Page[Item] {
  match self.read_page(query, scope, start, limit, since, None, operation) {
    Modified(p) => p
    NotModified => raise diagnostic(InvalidResponse, operation~, status=304)
  }
}

///|
/// Revalidate a single raw list page, including an empty one. Invalid options,
/// a different query, a non-list or `all` page, or a nonpositive library version
/// produce `InputError` before checking the library (`LibraryMismatch`). These
/// checks are offline. Instance identity is checked last (`InstanceChanged`),
/// discovering the instance first if needed. Editing entries does not change
/// the cache identity. A 200 page can be empty; only 304 returns `NotModified`.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(id).items()
///   let check : async (@zotctl.Page[@zotctl.Item]) -> @zotctl.ConditionalRead[
///     @zotctl.Page[@zotctl.Item],
///   ] = cached => items.list_if_modified(cached, top=true, since=0L, limit=10)
///   ignore(check)
/// }
/// ```
pub async fn Items::list_if_modified(
  self : Items,
  cached : Page[Item],
  start~ : Int32 = 0,
  limit~ : Int32 = 20,
  top~ : Bool = false,
  keyword~ : String = "",
  sort~ : String = "dateModified",
  direction? : String,
  since? : Int64,
) -> ConditionalRead[Page[Item]] {
  let query = ItemQuery::new(keyword~, sort~, direction?)
  query.check_bounds(start, limit, since, "items.list_if_modified")
  let scope = if top { TopLevelItems } else { LibraryItems }
  self.read_page(
    query,
    scope,
    start,
    limit,
    since,
    Some(cached),
    "items.list_if_modified",
  )
}

///|
async fn Items::read_page(
  self : Items,
  query : ItemQuery,
  scope : ItemPageScope,
  start : Int32,
  limit : Int32,
  since : Int64?,
  cached : Page[Item]?,
  operation : String,
) -> ConditionalRead[Page[Item]] {
  let query_path = query.page_path(scope, start, limit, since)
  let library = self.library.target_id()
  if cached is Some(p) {
    guard p.identity is Some(origin) &&
      origin.query_path == query_path &&
      p.version.0 > 0L else {
      raise diagnostic(InputError, operation~)
    }
    guard library.same_library(origin.library) else {
      raise diagnostic(LibraryMismatch, operation~)
    }
  }
  let client = self.library.client
  let (id, headers) = client.bound_headers(
    strict_instance=is_reading_record_operation(operation),
  )
  if cached is Some(p) {
    guard id.0 == p.server_id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    headers["If-Modified-Since-Version"] = p.version.0.to_string()
  }
  let reply = client.read({
    url: client.url + library.api_path() + "/" + query_path,
    operation,
    headers,
    require_instance_on_success: false,
  })
  if reply.status == 304 && cached is Some(_) {
    return NotModified
  }
  Modified(
    decode_page(query_path, library, reply, id, start, limit, operation, scope~),
  )
}
