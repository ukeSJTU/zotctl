///|
/// A rejected import document. The diagnostic never includes source values.
///
/// ```mbt check
/// test {
///   let is_invalid = (error : @import.InputError) => error is InvalidZoteroJson
///   ignore(is_invalid)
/// }
/// ```
pub suberror InputError {
  InvalidZoteroJson
  AmbiguousImportFormat
  InvalidImportTag
}

///|
/// An offline snapshot of a Zotero JSON import document.
///
/// ```mbt check
/// test {
///   let _ : @import.ImportInput = @import.ImportInput::parse_zotero(
///     b"{\"itemType\":\"book\",\"title\":\"Example\"}",
///   )
/// }
/// ```
struct ImportInput {
  text : String
}

///|
/// Read Zotero JSON from supplied bytes without contacting Zotero.
///
/// ```mbt check
/// test {
///   let result = Ok(@import.ImportInput::parse_zotero(b"{")) catch { e => Err(e) }
///   assert_true(result is Err(@import.InvalidZoteroJson))
/// }
/// ```
pub fn ImportInput::parse_zotero(
  input : BytesView,
  explicit_format~ : Bool = false,
) -> ImportInput raise InputError {
  let text = @utf8.decode(input, ignore_bom=true) catch {
    _ => raise InvalidZoteroJson
  }
  let document = @json.parse(text, reject_duplicate_keys=true) catch {
    _ => raise InvalidZoteroJson
  }
  guard document is (Object(_) | Array(_)) else { raise InvalidZoteroJson }
  guard explicit_format || inferred_zotero(document) else {
    raise AmbiguousImportFormat
  }
  { text, }
}

///|
fn inferred_zotero(document : Json) -> Bool {
  fn zotero_object(fields : Map[String, Json]) -> Bool {
    fields.get("itemType") is Some(String(kind)) && !kind.trim().is_empty()
  }
  match document {
    Object(fields) => zotero_object(fields)
    Array(rows) => {
      let mut found = false
      for row in rows {
        if row is Object(fields) {
          guard zotero_object(fields) else { return false }
          found = true
        }
      }
      found
    }
    _ => false
  }
}

///|
/// Independent copies of the original input rows, in source order.
///
/// ```mbt check
/// test {
///   let input = @import.ImportInput::parse_zotero(b"[]", explicit_format=true)
///   assert_true(input.rows().is_empty())
/// }
/// ```
pub fn ImportInput::rows(self : ImportInput) -> Array[Json] {
  // Reparse the immutable validated source rather than sharing mutable JSON.
  let document = @json.parse(self.text, preserve_number_repr=true) catch {
    _ => abort("validated import JSON could not be read")
  }
  match document {
    Array(rows) => rows
    row => [row]
  }
}
