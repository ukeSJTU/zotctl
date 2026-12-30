///|
const LIST_TAGS = "tags.list"

///|
const GET_TAG = "tags.get"

///|
/// A handle for reading tags, planning whole-library tag deletions and
/// changing direct item tags in one library.
///
/// ```mbt check
/// test {
///   let tags : @zotctl.Tags = @zotctl.Client::new().personal_library().tags()
///   ignore(tags)
/// }
/// ```
struct Tags {
  library : Library
}

///|
/// A tag and its type (0 manual, 1 automatic). `num_items` is reported
/// by the service for the library; it is not a count of matching items.
///
/// ```mbt check
/// test {
///   let name : (@zotctl.Tag) -> String = tag => tag.tag
///   ignore(name)
/// }
/// ```
pub struct Tag {
  tag : String
  tag_type : Int64
  num_items : Int64
  server_id : ServerId
  version : LibraryVersion
  raw : Json
}

///|
/// Select the library's tags without opening a connection.
///
/// ```mbt check
/// test {
///   let group = @zotctl.Client::new().group_library(@zotctl.GroupId::parse("7"))
///   ignore(group.tags())
/// }
/// ```
pub fn Library::tags(self : Library) -> Tags {
  { library: self, }
}

///|
/// Read the complete directory, including tags attached only to trashed items.
/// Apply a case-sensitive name filter, then sort by exact name and type and
/// take a local page (default 20). With `active_only`, also read active items
/// and their annotations to verify direct membership, without changing counts.
/// Tags normally have no library identity field; the route and response
/// headers establish the scope without using links to infer an account.
/// If omitted item tags leave candidates unresolved, `active_only` raises
/// `InvalidResponse` with operation `tags.membership_unavailable`. This page
/// cannot revalidate another read.
///
/// ```mbt check
/// test {
///   let tags = @zotctl.Client::new().personal_library().tags()
///   let read : async () -> @zotctl.Page[@zotctl.Tag] = () => {
///     tags.list(query="C++", starts_with=true, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Tags::list(
  self : Tags,
  query? : String,
  starts_with~ : Bool = false,
  active_only~ : Bool = false,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[Tag] {
  let (offset, size) = record_page_bounds(start, limit, all, LIST_TAGS)
  validate_tag_query(query, starts_with, LIST_TAGS)
  let (scan, rows) = self.library.scan_tags("tags", LIST_TAGS)
  let matches = filter_tag_names(rows, query, starts_with)
  if active_only && !matches.is_empty() {
    let active = self.library.read_active_tag_items(scan, LIST_TAGS)
    active.page(
      verify_direct_tags(matches, active.entries, LIST_TAGS),
      offset,
      size,
      all,
    )
  } else {
    scan.page(matches, offset, size, all)
  }
}

///|
/// Read one literal name from the selected library. The service may report an
/// aggregate count across types here and default the type to 0; this is not
/// a manual-only count. A zero count is `NotFound`, as is a 404 from the
/// bound instance (which may indicate a missing group). An empty 500 remains
/// `HttpError`. The SDK never follows links in the response.
///
/// ```mbt check
/// test {
///   let tags = @zotctl.Client::new().personal_library().tags()
///   let read : async () -> @zotctl.Tag = () => tags.get("C++")
///   ignore(read)
/// }
/// ```
pub async fn Tags::get(self : Tags, name : String) -> Tag {
  let operation = GET_TAG
  guard !name.trim().is_empty() &&
    !(name is ("." | "..")) &&
    !name.iter().any(unsafe_tag_input) else {
    raise diagnostic(InputError, operation~)
  }
  let (server_id, reply) = self.library.read_tag_resource(
    "tags/" + percent_encode(name),
    operation,
  )
  let version = LibraryVersion(collection_version(reply, operation))
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard complete_tag_rows(reply, operation) is [raw] else { raise invalid }
  ignore(self.library.tag_library_user(raw, operation))
  let tag = decode_tag(raw, server_id, version, operation)
  guard tag.tag == name else { raise invalid }
  if tag.num_items == 0L {
    raise diagnostic(NotFound, operation~, status=200)
  }
  tag
}

///|
fn filter_tag_names(
  rows : Array[Tag],
  query : String?,
  starts_with : Bool,
) -> Array[Tag] {
  guard query is Some(q) else { return rows }
  rows.filter(row => {
    if starts_with {
      row.tag.has_prefix(q)
    } else {
      row.tag.contains(q)
    }
  })
}

///|
fn validate_tag_query(
  query : String?,
  starts_with : Bool,
  operation : String,
) -> Unit raise ClientError {
  if (starts_with && query is None) ||
    (query is Some(q) && (q.is_empty() || q.iter().any(unsafe_tag_input))) {
    raise diagnostic(InputError, operation~)
  }
}

///|
fn unsafe_tag_input(c : Char) -> Bool {
  c
  is ('\u{0000}'..<='\u{001F}'
  | '\u{007F}'..<='\u{009F}'
  | '\u{061C}'
  | '\u{200E}'
  | '\u{200F}'
  | '\u{2028}'..<='\u{202E}'
  | '\u{2066}'..<='\u{2069}')
}

///|
async fn Library::read_tag_resource(
  self : Library,
  path : String,
  operation : String,
) -> (ServerId, Reply) {
  let client = self.client
  let (id, headers) = client.bound_headers(strict_instance=true)
  let reply = client.read(
    {
      url: client.url + self.target_id().api_path() + "/" + path,
      operation,
      headers,
      require_instance_on_success: true,
    },
    strict_instance=true,
  )
  if reply.status == 404 {
    let reason = if reply.headers.get("Zotero-Server-ID") == Some(id.0) {
      Reason::NotFound
    } else {
      InvalidResponse
    }
    raise diagnostic(reason, operation~, status=404)
  }
  reply.require_collection_success(operation)
  (id, reply)
}

///|
fn decode_tag(
  raw : Json,
  server_id : ServerId,
  version : LibraryVersion,
  operation : String,
) -> Tag raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard raw
    is {
      "tag": String(tag),
      "meta": { "type": kind, "numItems": count, .. },
      ..
    } &&
    !tag.trim().is_empty() &&
    !tag.contains("\u{0000}") else {
    raise invalid
  }
  let tag_type = nonnegative(kind) catch { _ => raise invalid }
  let num_items = nonnegative(count) catch { _ => raise invalid }
  guard tag_type == 0L || tag_type == 1L else { raise invalid }
  { tag, tag_type, num_items, server_id, version, raw, }
}

///|
fn complete_tag_rows(
  reply : Reply,
  operation : String,
) -> Array[Json] raise ClientError {
  guard reply.headers.get("Total-Results") is Some(value) &&
    decimal(value) is Some(total) &&
    collection_json(reply, operation) is Array(rows) &&
    rows.length() == total else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  rows
}

///|
fn Library::tag_library_user(
  self : Library,
  raw : Json,
  operation : String,
) -> PersonalUsers raise ClientError {
  guard raw is { "library": library, .. } else { return NoPersonalUser }
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard library is { "type": String(kind), "id": id, .. } else { raise invalid }
  let id = nonnegative(id) catch { _ => raise invalid }
  match self.target_id() {
    Personal if kind == "user" => PersonalUser(id)
    Group(group) if kind == "group" && id == group.0 => NoPersonalUser
    _ => raise diagnostic(LibraryMismatch, operation~, status=200)
  }
}

///|
async fn Library::scan_tags(
  self : Library,
  path : String,
  operation : String,
) -> (RecordScan, Array[Tag]) {
  let (server_id, reply) = self.read_tag_resource(path, operation)
  self.decode_tag_catalog(server_id, reply, operation)
}

///|
fn Library::decode_tag_catalog(
  self : Library,
  server_id : ServerId,
  reply : Reply,
  operation : String,
) -> (RecordScan, Array[Tag]) raise ClientError {
  let version = LibraryVersion(collection_version(reply, operation))
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let rows = complete_tag_rows(reply, operation)
  let seen : Map[(String, Int64), Tag] = Map([])
  let mut personal_users = NoPersonalUser
  for raw in rows {
    personal_users = personal_users.merge(self.tag_library_user(raw, operation))
    guard !(personal_users is ConflictingPersonalUsers) else {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    let row = decode_tag(raw, server_id, version, operation)
    let key = (row.tag, row.tag_type)
    if seen.get(key) is Some(previous) {
      guard previous.raw.stringify() == raw.stringify() else { raise invalid }
    } else {
      seen[key] = row
    }
  }
  let tags = seen.values().to_array()
  tags.sort_by((a, b) => {
    let by_name = a.tag.lexical_compare(b.tag)
    if by_name == 0 {
      a.tag_type.compare(b.tag_type)
    } else {
      by_name
    }
  })
  ({ personal_users, entries: [], server_id, version, }, tags)
}
