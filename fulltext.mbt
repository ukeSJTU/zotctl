///|
/// Read or prepare replacements for indexed attachment text in the selected local library.
/// ```mbt check
/// test {
///   let text : @zotctl.Fulltext = @zotctl.Client::new()
///     .personal_library()
///     .fulltext()
///   ignore(text)
/// }
/// ```
struct Fulltext {
  library : Library
}

///|
/// A fulltext cache version, independent of object and library versions.
/// ```mbt check
/// test {
///   let number : (@zotctl.FulltextVersion) -> Int64 = version => version.0
///   ignore(number)
/// }
/// ```
pub struct FulltextVersion(Int64)

///|
/// Library-bound fulltext cache versions indexed by validated attachment keys.
/// ```mbt check
/// test {
///   let find = (changes : @zotctl.FulltextChanges) => {
///     changes.versions.get("ABCD2345")
///   }
///   ignore(find)
/// }
/// ```
pub struct FulltextChanges {
  server_id : ServerId
  library : LibraryId
  versions : Map[String, FulltextVersion]
}

///|
/// Select the library's fulltext operations without contacting Zotero.
/// Reads and previews need no grant; executing a write requires explicit authorization.
/// ```mbt check
/// test {
///   let library = @zotctl.Client::new().group_library(@zotctl.GroupId::parse("7"))
///   ignore(library.fulltext())
/// }
/// ```
pub fn Library::fulltext(self : Library) -> Fulltext {
  { library: self, }
}

///|
const FULLTEXT_CHANGES = "fulltext.changes"

///|
/// Discover fulltext cache changes in this library. `since=0` includes version
/// zero; a positive `since` only returns greater versions and must not exceed
/// 2^53 − 1. No library version is returned. The largest observed version is
/// not a reliable sync cursor, and subsequent reads are not a snapshot.
/// ```mbt check
/// test {
///   let fulltext = @zotctl.Client::new().personal_library().fulltext()
///   let read : async () -> @zotctl.FulltextChanges = () => fulltext.changes(0)
///   ignore(read)
/// }
/// ```
pub async fn Fulltext::changes(
  self : Fulltext,
  since : Int64,
) -> FulltextChanges {
  let operation = FULLTEXT_CHANGES
  guard since >= 0L && since <= 9007199254740991L else {
    raise diagnostic(InputError, operation~)
  }

  let client = self.library.client
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let library = self.library.target_id()
  let reply = client.read({
    url: client.url + library.api_path() + "/fulltext?since=\{since}",
    operation,
    headers,
    require_instance_on_success: true,
  })
  require_fulltext_ok(reply, operation)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let versions = try {
    guard parse_fulltext_json(reply.body) is Object(entries) else {
      raise invalid
    }
    entries.map((key, value) => {
      ignore(ItemKey::parse(key))
      let version = nonnegative(value)
      guard since == 0L || version > since else { raise invalid }
      FulltextVersion(version)
    })
  } catch {
    _ => raise invalid
  }
  { server_id, library, versions, }
}

///|
fn parse_fulltext_json(body : Bytes) -> Json raise {
  @json.parse(
    @utf8.decode(body),
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  )
}

///|
fn require_fulltext_ok(
  reply : Reply,
  operation : String,
) -> Unit raise ClientError {
  guard reply.status == 200 else {
    let reason = match reply.status {
      401 => AuthRequired
      412 => InstanceChanged
      501 => UnsupportedVersion
      _ => HttpError
    }
    raise diagnostic(reason, operation~, status=reply.status)
  }
}

///|
/// Indexed text with its original index statistics and independent versions.
/// ```mbt check
/// test {
///   let text = (read : @zotctl.FulltextContent) => read.content
///   ignore(text)
/// }
/// ```
pub struct FulltextContent {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  object_version : ObjectVersion
  fulltext_version : FulltextVersion
  content : String
  indexed_pages : Int64?
  total_pages : Int64?
  indexed_chars : Int64?
  total_chars : Int64?
  total_scalars : Int32
  offset : Int32
  length : Int32
  next_offset : Int32?
}

///|
/// The result of a fulltext read; empty content is still a successful read.
/// ```mbt check
/// test {
///   let fragment = (result : @zotctl.FulltextResult) => {
///     match result {
///       Read(text) => Some(text.content)
///       Unavailable(_) => None
///     }
///   }
///   ignore(fragment)
/// }
/// ```
pub enum FulltextResult {
  Read(FulltextContent)
  Unavailable(FulltextUnavailable)
}

///|
/// A classification based on metadata read before the cache request. It is
/// not proof of why the cache was unavailable: the attachment may have changed.
/// ```mbt check
/// test {
///   let looks_cacheable = (reason : @zotctl.FulltextUnavailableReason) => {
///     reason is CacheMiss
///   }
///   ignore(looks_cacheable)
/// }
/// ```
pub enum FulltextUnavailableReason {
  CacheMiss
  NotApplicable
  Unavailable
}

///|
/// A cache HTTP 404 confirmed to come from the selected instance, not an item
/// `NotFound`. The object version is from the earlier attachment detail.
/// ```mbt check
/// test {
///   let status = (missing : @zotctl.FulltextUnavailable) => missing.http_status
///   ignore(status)
/// }
/// ```
pub struct FulltextUnavailable {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  object_version : ObjectVersion
  http_status : Int32
  reason : FulltextUnavailableReason
}

///|
const FULLTEXT_GET = "fulltext.get"

///|
const FULLTEXT_ATTACHMENT = "fulltext.attachment"

///|
/// Verify the item's identity and attachment type, then fetch the entire cache
/// from the same instance and library. Slice locally by Unicode scalar values
/// (not bytes, UTF-16 units or graphemes). Offset defaults to zero and length
/// to the remainder. Zero length and offsets past the end return empty text
/// without a continuation. Original index statistics are not slice lengths.
/// A confirmed cache 404 returns `Unavailable`; detail 404 is `NotFound`.
/// Reads are not a snapshot. Compare `fulltext_version` before joining slices
/// and restart from the beginning if it changes.
/// ```mbt check
/// test {
///   let fulltext = @zotctl.Client::new().personal_library().fulltext()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let read : async () -> @zotctl.FulltextResult = () => {
///     fulltext.get(key, offset=0, length=100)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Fulltext::get(
  self : Fulltext,
  key : ItemKey,
  offset~ : Int32 = 0,
  length? : Int32,
) -> FulltextResult {
  let operation = FULLTEXT_GET
  guard offset >= 0 && length.unwrap_or(0) >= 0 else {
    raise diagnostic(InputError, operation~, item_key=key)
  }

  let item = self.library.items().read_record(key, FULLTEXT_ATTACHMENT)
  guard item.data is Attachment else {
    raise diagnostic(InputError, operation~, status=200, item_key=key)
  }
  self.library.read_attachment_fulltext(item, offset, length)
}

///|
async fn Library::read_attachment_fulltext(
  self : Library,
  item : Item,
  offset : Int32,
  length : Int32?,
) -> FulltextResult {
  let operation = FULLTEXT_GET
  let key = item.key
  let client = self.client
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let library = self.target_id()
  let reply = client.read({
    url: client.url + library.api_path() + "/items/" + key.0 + "/fulltext",
    operation,
    headers,
    require_instance_on_success: true,
  })
  if reply.status == 404 {
    return Unavailable({
      server_id,
      library,
      key,
      object_version: item.version,
      http_status: reply.status,
      reason: unavailable_fulltext_reason(item),
    })
  }
  require_fulltext_ok(reply, operation)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  try {
    guard reply.headers.get("Last-Modified-Version") is Some(version) &&
      digits(version) &&
      parse_fulltext_json(reply.body) is Object(fields) &&
      fields.get("content") is Some(String(content)) else {
      raise invalid
    }
    let (content, total_scalars, length) = slice_fulltext(
      content, offset, length,
    )
    Read({
      server_id,
      library,
      key,
      object_version: item.version,
      fulltext_version: FulltextVersion(@string.parse_int64(version, radix=10)),
      content,
      indexed_pages: fields.get("indexedPages").map(nonnegative),
      total_pages: fields.get("totalPages").map(nonnegative),
      indexed_chars: fields.get("indexedChars").map(nonnegative),
      total_chars: fields.get("totalChars").map(nonnegative),
      total_scalars,
      offset,
      length,
      next_offset: if length > 0 && offset + length < total_scalars {
        Some(offset + length)
      } else {
        None
      },
    })
  } catch {
    _ => raise invalid
  }
}

///|
fn slice_fulltext(
  content : String,
  offset : Int32,
  length : Int32?,
) -> (String, Int32, Int32) {
  if offset == 0 && length is None {
    let total = content.iter().count()
    return (content, total, total)
  }
  let span = length.unwrap_or(2147483647)
  let builder = StringBuilder()
  let mut total = 0
  let mut count = 0
  for char in content.iter() {
    if total >= offset && count < span {
      builder.write_char(char)
      count += 1
    }
    total += 1
  }
  (builder.to_string(), total, count)
}

///|
fn unavailable_fulltext_reason(item : Item) -> FulltextUnavailableReason {
  guard item.raw is { "data": Object(fields), .. } else { return Unavailable }
  match fields.get("linkMode") {
    Some(String("linked_url")) => NotApplicable
    Some(String("imported_file" | "imported_url" | "linked_file")) =>
      match fields.get("contentType") {
        Some(String("application/pdf" | "text/html" | "application/epub+zip")) =>
          CacheMiss
        Some(String(mime)) if is_bare_attachment_mime(mime) => NotApplicable
        _ => Unavailable
      }
    _ => Unavailable
  }
}

///|
fn is_bare_attachment_mime(mime : String) -> Bool {
  // The attachment field is a bare media type, not an HTTP header or range.
  match mime[:].split_once("/") {
    Some((kind, subtype)) => is_mime_name(kind) && is_mime_name(subtype)
    None => false
  }
}

///|
fn is_mime_name(name : StringView) -> Bool {
  let chars = name.iter()
  guard name.length() <= 127 &&
    chars.next() is Some('A'..<='Z' | 'a'..<='z' | '0'..<='9') else {
    return false
  }
  chars.all(c => {
    c
    is ('A'..<='Z'
    | 'a'..<='z'
    | '0'..<='9'
    | '!'
    | '#'
    | '$'
    | '&'
    | '-'
    | '^'
    | '_'
    | '.'
    | '+')
  })
}
