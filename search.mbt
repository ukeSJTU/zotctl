///|
const SEARCH_ITEMS = "items.search"

///|
pub struct LibraryVersion(Int64)

///|
pub struct Page[T] {
  priv identity : PageIdentity?
  priv personal_users : PersonalUsers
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
priv enum PersonalUsers {
  NoPersonalUser
  PersonalUser(Int64)
  ConflictingPersonalUsers
}

///|
fn PersonalUsers::observe(self : PersonalUsers, item : Item) -> PersonalUsers {
  guard item.library is Personal else { return self }
  let id = @string.parse_int64(item.record_library_id(), radix=10) catch {
    _ => panic()
  }
  self.merge(PersonalUser(id))
}

///|
fn PersonalUsers::merge(
  self : PersonalUsers,
  other : PersonalUsers,
) -> PersonalUsers {
  match (self, other) {
    (NoPersonalUser, _) => other
    (_, NoPersonalUser) => self
    (PersonalUser(a), PersonalUser(b)) if a == b => self
    _ => ConflictingPersonalUsers
  }
}

///|
/// The actual personal user ID observed in the item's query, not the route's
/// user ID. Zero denotes anonymous access and does not identify an account.
/// Conflicting source records raise `LibraryMismatch`.
///
/// ```mbt check
/// test {
///   let user = (page : @zotctl.Page[@zotctl.Item]) => page.personal_user_id()
///   ignore(user)
/// }
/// ```
pub fn[T] Page::personal_user_id(self : Page[T]) -> Int64? raise ClientError {
  self.personal_users.selection_user_id("page.personal_user_id")
}

///|
fn PersonalUsers::selection_user_id(
  self : PersonalUsers,
  operation : String,
) -> Int64? raise ClientError {
  match self {
    NoPersonalUser => None
    PersonalUser(id) => Some(id)
    ConflictingPersonalUsers => raise diagnostic(LibraryMismatch, operation~)
  }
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
  bibliographic_year(self.date)
}

///|
/// Extract the first standalone run of four ASCII digits from a raw date.
///
/// ```mbt check
/// test {
///   assert_eq(@zotctl.bibliographic_year("May 2024"), Some("2024"))
/// }
/// ```
pub fn bibliographic_year(date : String) -> String? {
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
fn Item::parent_key(
  self : Item,
  operation~ : String = SEARCH_ITEMS,
) -> ItemKey? raise ClientError {
  guard self.raw is { "data": { "parentItem": link, .. }, .. } else {
    return None
  }
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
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
  observe : (Item) -> Unit,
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
      let item = self.get(parent_key)
      observe(item)
      records[parent] = item
    }
    continue records[parent]
  }
}

///|
/// Search the selected personal or group library. Candidate pages are scanned
/// before missing ancestors are read from that same library and instance.
/// By default, child hits resolve to their owning bibliography. With
/// `include_children`, return the actual hits instead. Author and year filters
/// apply to the owning bibliography before the final result page is sliced.
/// `sources` lists the actual hit keys for each entry on that page.
/// The scan is not a snapshot; `LIBRARY_CHANGED` warns of a version change
/// between candidate pages. A search result cannot revalidate a list page.
///
/// ```mbt check
/// test {
///   let id = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(id).items()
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
  let page = self.scan_pages(query, LibraryItems, None, SEARCH_ITEMS)
  let records = page.records
  let hits : Array[Item] = []
  let sources : Map[String, Array[String]] = Map([])
  let candidates = records.keys().to_array()
  let mut personal_users = page.personal_users
  for key in candidates {
    let target = self.ancestor(records, key, item => {
      personal_users = personal_users.observe(item)
    })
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
    identity: None,
    personal_users,
    entries,
    total,
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
    version: page.version,
    server_id: page.server_id,
    sources: selected,
    warnings: page.warnings,
  }
}
