///|
pub struct GroupId(Int64)

///|
/// Parse a canonical positive decimal group ID without contacting Zotero.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("9007199254740993")
///   assert_eq(id.0, 9007199254740993L)
/// }
/// ```
pub fn GroupId::parse(value : String) -> GroupId raise ClientError {
  guard digits(value) && !value.has_prefix("0") else {
    raise diagnostic(InputError, operation="group_id")
  }
  let id = @string.parse_int64(value, radix=10) catch {
    _ => raise diagnostic(InputError, operation="group_id")
  }
  GroupId(id)
}

///|
/// The synced group metadata version, not a library or object version.
pub struct GroupMetadataVersion(Int64)

///|
pub struct Group {
  server_id : ServerId
  id : GroupId
  version : GroupMetadataVersion
  name : String
  raw : Json
}

///|
pub struct GroupList {
  entries : Array[Group]
  total : Int32
  start : Int32
  limit : Int32
  next_start : Int32?
}

///|
const LIST_GROUPS = "groups.list"

///|
/// Read one offset page from the local user's group list on Zotero 10 / API v3.
/// The client keeps its instance binding. A missing response instance header is
/// allowed; entries still carry the bound ID. Group metadata versions are not
/// library versions or write conditions. No conditional read or `since` is used.
/// Offsets are not a snapshot: changes between pages can repeat or skip groups.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let read : async () -> @zotctl.GroupId? = () => {
///     let page = client.list_groups(limit=10)
///     match page.entries {
///       [first, ..] => Some(first.id)
///       [] => None
///     }
///   }
///   ignore(read)
/// }
/// ```
pub async fn Client::list_groups(
  self : Client,
  start~ : Int32 = 0,
  limit~ : Int32 = 20,
) -> GroupList {
  guard start >= 0 && limit > 0 else {
    raise diagnostic(InputError, operation=LIST_GROUPS)
  }
  self.read_group_page(start, limit).1
}

///|
async fn Client::read_group_page(
  self : Client,
  start : Int32,
  limit : Int32,
) -> (ServerId, GroupList) {
  let (server_id, headers) = self.bound_headers()
  let reply = self.read({
    url: self.url + "users/0/groups?start=\{start}&limit=\{limit}",
    operation: LIST_GROUPS,
    headers,
    require_instance_on_success: false,
  })
  reply.require_collection_success(LIST_GROUPS)
  let invalid = diagnostic(InvalidResponse, operation=LIST_GROUPS, status=200)
  let body = parse_group_json(reply.body) catch { _ => raise invalid }
  guard reply.headers.get("Total-Results") is Some(value) &&
    decimal(value) is Some(total) &&
    body is Array(rows) else {
    raise invalid
  }
  let remaining = (total - start).max(0)
  guard rows.length() == limit.min(remaining) else { raise invalid }
  let entries = rows.map(raw => decode_group(raw, server_id)) catch {
    _ => raise invalid
  }
  let seen : Map[Int64, Unit] = Map([])
  for entry in entries {
    guard !seen.contains(entry.id.0) else { raise invalid }
    seen[entry.id.0] = ()
  }
  let next_start = if entries.length() < remaining {
    Some(start + entries.length())
  } else {
    None
  }
  (server_id, { entries, total, start, limit, next_start, })
}

///|
fn parse_group_json(body : Bytes) -> Json raise {
  @json.parse(
    @utf8.decode(body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  )
}

///|
fn decode_group(raw : Json, server_id : ServerId) -> Group raise {
  guard raw
    is {
      "id": outer_id,
      "version": outer_version,
      "data": {
        "id": inner_id,
        "version": inner_version,
        "name": String(name),
        ..
      },
      ..
    } &&
    name.iter().any(c => !c.is_whitespace()) &&
    !name.contains("\u0000") else {
    fail("invalid group")
  }
  let id = GroupId::parse(outer_id.stringify())
  let version = nonnegative(outer_version)
  guard GroupId::parse(inner_id.stringify()).0 == id.0 &&
    nonnegative(inner_version) == version else {
    fail("inconsistent group")
  }
  { server_id, id, version: GroupMetadataVersion(version), name, raw, }
}

///|
const GET_GROUP = "groups.get"

///|
/// Read one local group's metadata by ID on Zotero 10 / API v3.
/// A `GroupId` has no source; use it with the client for the intended instance.
/// The sync version is not a library version or write condition. This read
/// does not establish permissions. HTTP 404 is `HttpError`, not `NotFound`;
/// without a response instance header, 404 proves neither source nor absence.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let id = @zotctl.GroupId::parse("9007199254740993")
///   let read : async () -> @zotctl.Group = () => client.get_group(id)
///   ignore(read)
/// }
/// ```
pub async fn Client::get_group(self : Client, id : GroupId) -> Group {
  self.read_group(id, "users/0/groups/\{id.0}", GET_GROUP)
}

///|
/// Select a group library without connecting or changing the client binding.
/// A `GroupId` has no source; use the client for the intended instance.
/// Deriving `items()` or `notes()` is also offline. Groups support item `get`,
/// `get_if_modified`, `get_many`, `list`, `list_if_modified`, `search`,
/// `export_items`, and `export_keys`; other content operations fail with
/// `InputError`.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let id = @zotctl.GroupId::parse("9007199254740993")
///   let library : @zotctl.Library = client.group_library(id)
///   ignore(library.items())
///   ignore(library.notes())
/// }
/// ```
pub fn Client::group_library(self : Client, id : GroupId) -> Library {
  { client: self, group_id: Some(id), }
}

///|
const GROUP_INFO = "library.group_info"

///|
/// Read one group's metadata via `/api/groups/{id}` on Zotero 10 / API v3.
/// A personal library fails locally with `InputError`. No content route or
/// other detail route is tried. The sync version is not a library version,
/// a write condition, or proof of permissions. HTTP 404 is `HttpError`, not
/// `NotFound`; without an instance header, 404 proves neither source nor absence.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let id = @zotctl.GroupId::parse("7")
///   let read : async () -> @zotctl.Group = () => {
///     client.group_library(id).group_info()
///   }
///   ignore(read)
/// }
/// ```
pub async fn Library::group_info(self : Library) -> Group {
  guard self.group_id is Some(id) else {
    raise diagnostic(InputError, operation=GROUP_INFO)
  }
  self.client.read_group(id, "groups/\{id.0}", GROUP_INFO)
}

///|
async fn Client::read_group(
  self : Client,
  id : GroupId,
  path : String,
  operation : String,
) -> Group {
  let (server_id, headers) = self.bound_headers()
  let reply = self.read({
    url: self.url + path,
    operation,
    headers,
    require_instance_on_success: false,
  })
  reply.require_collection_success(operation)
  try {
    let group = decode_group(parse_group_json(reply.body), server_id)
    guard group.id.0 == id.0 else { fail("group ID mismatch") }
    guard reply.headers.get("Last-Modified-Version") is Some(version) &&
      digits(version) &&
      @string.parse_int64(version, radix=10) == group.version.0 else {
      fail("group version mismatch")
    }
    group
  } catch {
    _ => raise diagnostic(InvalidResponse, operation~, status=200)
  }
}
