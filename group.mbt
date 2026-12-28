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
  let (server_id, headers) = self.bound_headers()
  let reply = self.read({
    url: self.url + "users/0/groups?start=\{start}&limit=\{limit}",
    operation: LIST_GROUPS,
    headers,
    require_instance_on_success: false,
  })
  reply.require_collection_success(LIST_GROUPS)
  let invalid = diagnostic(InvalidResponse, operation=LIST_GROUPS, status=200)
  let body = @json.parse(
    @utf8.decode(reply.body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => raise invalid
  }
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
  { entries, total, start, limit, next_start, }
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
