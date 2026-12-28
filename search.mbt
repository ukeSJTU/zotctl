///|
const SEARCH_ITEMS = "items.search"

///|
pub struct LibraryVersion(Int64)

///|
pub struct Page[T] {
  start : Int32
  limit : Int32?
  entries : Array[T]
  total : Int32
  next_start : Int32?
  version : LibraryVersion
  server_id : ServerId
  warnings : Array[String]
  sources : Map[String, Array[String]]
}

///|
pub(all) struct ItemQuery {
  author : String?
  year : String?
  keyword : String
  fulltext : Bool
  sort : String
  direction : String?
  include_children : Bool
}

///|
/// Build reusable filters. Year may also be an inclusive YYYY..YYYY range.
///
/// ```mbt check
/// test {
///   let query = @zotctl.ItemQuery::new(author="Smith", year="2024")
///   assert_eq(query.sort, "dateModified")
/// }
/// ```
pub fn ItemQuery::new(
  author? : String,
  year? : String,
  keyword~ : String = "",
  fulltext~ : Bool = false,
  sort~ : String = "dateModified",
  direction? : String,
  include_children~ : Bool = false,
) -> ItemQuery {
  { author, year, keyword, fulltext, sort, direction, include_children, }
}

///|
fn percent_encode(value : String) -> String {
  let hex = b"0123456789ABCDEF"
  let out = StringBuilder()
  for b in @utf8.encode(value) {
    match b {
      b'A'..<=b'Z' | b'a'..<=b'z' | b'0'..<=b'9' | b'-' | b'.' | b'_' | b'~' =>
        out.write_char(b.to_int().unsafe_to_char())
      _ => {
        out.write_char('%')
        out.write_char(hex[b.to_int() / 16].to_int().unsafe_to_char())
        out.write_char(hex[b.to_int() % 16].to_int().unsafe_to_char())
      }
    }
  }
  out.to_string()
}

///|
fn normalize_name(name : String) -> String {
  let out = StringBuilder()
  let mut space = false
  for c in name.trim() {
    if c.is_whitespace() {
      space = true
    } else {
      if space {
        out.write_char(' ')
        space = false
      }
      out.write_char(c)
    }
  }
  out.to_string().to_lower()
}

///|
/// Return the first standalone four-digit year from the raw date.
///
/// ```mbt check
/// test {
///   let read : (@zotctl.BibliographicData) -> String? = b => b.year()
///   ignore(read)
/// }
/// ```
pub fn BibliographicData::year(self : BibliographicData) -> String? {
  let date = self.date
  let mut run = 0
  for i in 0..<date.length() {
    if date[i] >= '0' && date[i] <= '9' {
      run += 1
    } else {
      if run == 4 {
        return Some(date[i - 4:i].to_owned())
      }
      run = 0
    }
  }
  if run == 4 {
    Some(date[date.length() - 4:].to_owned())
  } else {
    None
  }
}

///|
priv struct Filters {
  author : String?
  years : (String, String)?
}

///|
fn Filters::matches(self : Filters, b : BibliographicData) -> Bool {
  if self.years is Some((first, last)) {
    guard b.year() is Some(found) && found >= first && found <= last else {
      return false
    }
  }
  guard self.author is Some(needle) else { return true }
  b.creators
  .iter()
  .any(c => {
    match c {
      Person("author", first, last) =>
        normalize_name(first + " " + last).contains(needle)
      Institution("author", name) => normalize_name(name).contains(needle)
      _ => false
    }
  })
}

///|
fn ItemQuery::filters(self : ItemQuery) -> Filters raise ClientError {
  let invalid = diagnostic(InputError, operation=SEARCH_ITEMS)
  let author = self.author.map(normalize_name)
  if author is Some("") {
    raise invalid
  }
  let years = self.year.map(year => {
    let parts = year.split("..").to_array()
    guard parts.iter().all(s => s.length() == 4 && digits(s)) else {
      raise invalid
    }
    match parts {
      [_] => (year, year)
      [a, b] if a <= b => (a.to_owned(), b.to_owned())
      _ => raise invalid
    }
  })
  { author, years, }
}

///|
fn ItemQuery::valid_sort(self : ItemQuery) -> Bool {
  if self.direction is Some(d) && d != "asc" && d != "desc" {
    return false
  }
  self.sort
  is ("dateAdded"
  | "dateModified"
  | "title"
  | "creator"
  | "itemType"
  | "date"
  | "publisher"
  | "publicationTitle"
  | "journalAbbreviation"
  | "language"
  | "accessDate"
  | "libraryCatalog"
  | "callNumber"
  | "rights"
  | "addedBy"
  | "numItems")
}

///|
async fn Items::scan(
  self : Items,
  query : ItemQuery,
) -> (Map[String, Item], ServerId, Int64, Bool) {
  let client = self.0
  let id = match client.instance {
    Some(v) => v
    None => client.server_info().server_id
  }
  let records : Map[String, Item] = Map([])
  let direction = query.direction.unwrap_or(
    if query.sort.has_prefix("date") {
      "desc"
    } else {
      "asc"
    },
  )
  let keyword = if query.keyword.is_empty() {
    ""
  } else {
    let mode = if query.fulltext { "everything" } else { "titleCreatorYear" }
    "&q=\{percent_encode(query.keyword)}&qmode=\{mode}"
  }
  let mut version = 0L
  let mut changed = false
  // Follow offsets, never URLs supplied in Link. Shrink the initial bound
  // after deletions and do not chase concurrent additions indefinitely.
  for offset = 0, size = 100, bound = 2147483647 {
    let reply = client.read({
      url: client.url +
      "users/0/items?start=\{offset}&limit=\{size}&sort=\{query.sort}&direction=\{direction}\{keyword}",
      operation: SEARCH_ITEMS,
      headers: { "Zotero-Server-ID": id.0, "Zotero-API-Version": "3" },
    })
    guard reply.status == 200 else {
      let reason = match reply.status {
        304 => InvalidResponse
        412 => InstanceChanged
        401 => AuthRequired
        501 => UnsupportedVersion
        _ => HttpError
      }
      raise diagnostic(reason, operation=SEARCH_ITEMS, status=reply.status)
    }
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
        values.map(raw => decode_item(raw, id)),
      )
    } catch {
      _ => raise diagnostic(InvalidResponse, operation=SEARCH_ITEMS, status=200)
    }
    if offset > 0 && version != library_version {
      changed = true
    }
    version = library_version
    for item in values {
      ignore(item.parent_key())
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

  (records, id, version, changed)
}

///|
fn Item::parent_key(self : Item) -> ItemKey? raise ClientError {
  guard self.raw is { "data": { "parentItem": link, .. }, .. } else {
    return None
  }
  let invalid = diagnostic(InvalidResponse, operation=SEARCH_ITEMS, status=200)
  guard link is String(parent) && parent != self.key.0 else { raise invalid }
  Some(ItemKey::parse(parent)) catch {
    _ => raise invalid
  }
}

///|
async fn Items::ancestor(
  self : Items,
  records : Map[String, Item],
  key : String,
) -> Item {
  let seen : Map[String, Bool] = Map([])
  for current = records[key] {
    guard current.parent_key() is Some(parent_key) else { break current }
    let parent = parent_key.0
    guard !seen.contains(parent) else {
      raise diagnostic(InvalidResponse, operation=SEARCH_ITEMS, status=200)
    }
    seen[parent] = true
    if !records.contains(parent) {
      records[parent] = self.get(parent_key)
    }
    continue records[parent]
  }
}

///|
/// Search all candidate pages before applying the final page boundaries.
/// Inspect warnings for changes to the library during the scan.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let q = @zotctl.ItemQuery::new(year="2024")
///   let read : async () -> @zotctl.Page[@zotctl.Item] = () => {
///     items.search(q, limit=1)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::search(
  self : Items,
  query : ItemQuery,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[Item] {
  let filters = query.filters()
  let offset = start.unwrap_or(0)
  let size = limit.unwrap_or(20)
  guard query.valid_sort() &&
    offset >= 0 &&
    size > 0 &&
    (!all || (start is None && limit is None)) else {
    raise diagnostic(InputError, operation=SEARCH_ITEMS)
  }
  let (records, id, version, changed) = self.scan(query)
  let hits : Array[Item] = []
  let sources : Map[String, Array[String]] = Map([])
  let candidates = records.keys().to_array()
  for key in candidates {
    let target = self.ancestor(records, key)
    if !query.include_children ||
      query.author is Some(_) ||
      query.year is Some(_) {
      guard target.data is Bibliography(b) && filters.matches(b) else {
        continue
      }
    }
    let target = if query.include_children { records[key] } else { target }
    if !sources.contains(target.key.0) {
      hits.push(target)
      sources[target.key.0] = []
    }
    sources[target.key.0].push(key)
  }
  let total = hits.length()
  let start = offset
  let limit = if all { None } else { Some(size) }
  let entries = if all {
    hits
  } else {
    hits.iter().drop(start).take(size).to_array()
  }
  let next = start + entries.length()
  let selected = Map([])
  for item in entries {
    selected[item.key.0] = sources[item.key.0]
  }
  {
    start,
    limit,
    entries,
    total,
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
    version: LibraryVersion(version),
    server_id: id,
    sources: selected,
    warnings: if changed {
      ["LIBRARY_CHANGED"]
    } else {
      []
    },
  }
}
