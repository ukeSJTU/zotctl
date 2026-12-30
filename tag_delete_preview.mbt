///|
const TAG_DELETE = "tags.delete"

///|
// ECMAScript String.trim whitespace. Zotero splits after URL decoding.
const TAG_DELETE_TRIM = "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"

///|
fn tag_delete_names(names : Array[String]) -> Array[String] raise ClientError {
  let invalid = diagnostic(InputError, operation=TAG_DELETE)
  guard names.length() >= 1 && names.length() <= 50 else { raise invalid }
  let unique = []
  let seen : Set[String] = Set([])
  for name in names {
    guard !name.is_empty() &&
      name.trim(chars=TAG_DELETE_TRIM) == name[:] &&
      !name.iter().any(unsafe_tag_input) &&
      !name.contains("||") else {
      raise invalid
    }
    if !seen.contains(name) {
      seen.insert(name)
      unique.push(name)
    }
  }
  let decoded = unique
    .join("||")
    .split("||")
    .map(part => part.trim(chars=TAG_DELETE_TRIM))
    .filter(part => !part.is_empty())
    .map(part => part.to_owned())
    .to_array()
  guard decoded == unique else { raise invalid }
  unique
}

///|
/// A service-reported tag statistic. Type 0 can report an aggregate across
/// types; counts should not be presented as totals of distinct items.
///
/// ```mbt check
/// test {
///   let count = (stat : @zotctl.TagDeleteStatistic) => stat.num_items
///   ignore(count)
/// }
/// ```
pub struct TagDeleteStatistic {
  tag_type : Int64
  num_items : Int64
}

///|
fn tag_delete_statistics(
  rows : Array[Tag],
) -> ReadOnlyArray[TagDeleteStatistic] {
  ReadOnlyArray::from_iter(
    rows
    .iter()
    .map(row => { tag_type: row.tag_type, num_items: row.num_items, }),
  )
}

///|
/// Original input and service-reported statistics for a library tag.
///
/// ```mbt check
/// test {
///   let name = (entry : @zotctl.TagDeleteEntry) => entry.name
///   ignore(name)
/// }
/// ```
pub struct TagDeleteEntry {
  name : String
  duplicate_of : Int32?
  statistics : ReadOnlyArray[TagDeleteStatistic]
}

///|
/// An immutable preview of a whole-library tag deletion.
///
/// ```mbt check
/// test {
///   let entries = (preview : @zotctl.TagDeletePreview) => preview.entries
///   ignore(entries)
/// }
/// ```
pub struct TagDeletePreview {
  priv tags : Tags
  library : LibraryId
  personal_user_id : Int64?
  server_id : ServerId
  library_version : LibraryVersion
  entries : ReadOnlyArray[TagDeleteEntry]
}

///|
/// Preview deletion of one to fifty literal names from the entire selected
/// library, including trashed items. No permission is requested during preview.
/// If any name is absent, `NotFound` identifies the first missing input by its
/// zero-based `Failure::input_index`; there is no partial preview or submit.
///
/// ```mbt check
/// test {
///   let tags = @zotctl.Client::new().personal_library().tags()
///   let preview = async fn() { tags.delete(["Research", "C++"]) }
///   ignore(preview)
/// }
/// ```
pub async fn Tags::delete(
  self : Tags,
  names : Array[String],
) -> TagDeletePreview {
  let names = names.copy()
  ignore(tag_delete_names(names))
  let (scan, user, rows) = self.library.read_tag_delete_catalog()
  let statistics : Map[String, ReadOnlyArray[TagDeleteStatistic]] = Map([])
  let seen : Map[String, Int32] = Map([])
  let entries = []
  for index, name in names {
    let duplicate_of = seen.get(name)
    if duplicate_of is None {
      seen[name] = index
      let matches = rows.filter(row => row.tag == name)
      guard !matches.is_empty() else {
        raise diagnostic(NotFound, operation=TAG_DELETE, input_index=index)
      }
      statistics[name] = tag_delete_statistics(matches)
    }
    entries.push({ name, duplicate_of, statistics: statistics[name], })
  }
  {
    tags: self,
    library: self.library.target_id(),
    personal_user_id: user,
    server_id: scan.server_id,
    library_version: scan.version,
    entries: ReadOnlyArray::from_array(entries),
  }
}
