///|
/// Exact replacement body and explicitly supplied statistics for one attachment.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let update : @zotctl.FulltextUpdate = @zotctl.FulltextUpdate::new(key, "")
///   assert_eq(update.key.0, "ABCD2345")
/// }
/// ```
pub struct FulltextUpdate {
  key : ItemKey
  priv content : String
  priv indexed_chars : Int64?
  priv total_chars : Int64?
  priv indexed_pages : Int64?
  priv total_pages : Int64?
}

///|
const FULLTEXT_WRITE = "fulltext.write"

///|
const MAX_SAFE_FULLTEXT_INTEGER = 9007199254740991L

///|
/// Validate the supplied statistics without contacting Zotero. Omitted
/// statistics are not derived. Content is preserved verbatim, even if empty.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   ignore(@zotctl.FulltextUpdate::new(key, "𝄞\n", indexed_pages=1L))
/// }
/// ```
pub fn FulltextUpdate::new(
  key : ItemKey,
  content : String,
  indexed_chars? : Int64,
  total_chars? : Int64,
  indexed_pages? : Int64,
  total_pages? : Int64,
) -> FulltextUpdate raise ClientError {
  guard valid_fulltext_stat_pair(indexed_chars, total_chars) &&
    valid_fulltext_stat_pair(indexed_pages, total_pages) else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE, item_key=key)
  }
  { key, content, indexed_chars, total_chars, indexed_pages, total_pages, }
}

///|
fn valid_fulltext_stat_pair(indexed : Int64?, total : Int64?) -> Bool {
  let indexed = indexed.unwrap_or(0L)
  let total = total.unwrap_or(MAX_SAFE_FULLTEXT_INTEGER)
  indexed >= 0L && indexed <= total && total <= MAX_SAFE_FULLTEXT_INTEGER
}
