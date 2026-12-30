///|
/// A rejected import document. The diagnostic never includes source values.
///
/// ```mbt check
/// test {
///   let is_missing_membership = (error : @import.InputError) => {
///     error is MissingImportMembership
///   }
///   ignore(is_missing_membership)
/// }
/// ```
pub suberror InputError {
  InvalidZoteroJson
  InvalidDoiList
  InvalidCslJson
  AmbiguousImportFormat
  InvalidImportTag
  MissingImportMembership
}

///|
/// Format selected for an offline import snapshot.
///
/// ```mbt check
/// test {
///   let format : @import.ImportFormat = CslJson
///   assert_true(format is CslJson)
/// }
/// ```
pub(all) enum ImportFormat {
  ZoteroJson
  CslJson
  DoiList
}

///|
/// An offline snapshot of an import document.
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
  format : ImportFormat
}

///|
/// The explicit or inferred format of the input.
///
/// ```mbt check
/// test {
///   let input = @import.ImportInput::parse(b"{\"type\":\"book\"}")
///   assert_true(input.format() is CslJson)
/// }
/// ```
pub fn ImportInput::format(self : ImportInput) -> ImportFormat {
  self.format
}

///|
/// Read a complete offline input, or infer its format when omitted.
///
/// ```mbt check
/// test {
///   let input = @import.ImportInput::parse(b"[]", format=CslJson)
///   assert_true(input.rows().is_empty())
/// }
/// ```
pub fn ImportInput::parse(
  input : BytesView,
  format? : ImportFormat,
) -> ImportInput raise InputError {
  let text = decode_import(input, format)
  let format = match format {
    Some(DoiList) => DoiList
    Some(format) => {
      ignore(read_import_json(text, import_format_error(Some(format))))
      format
    }
    None =>
      if text.trim().has_prefix("{") || text.trim().has_prefix("[") {
        infer_json_format(read_import_json(text, AmbiguousImportFormat))
      } else {
        let rows = doi_rows(text)
        guard !rows.is_empty() &&
          rows.iter().all(row => @duplicates.normalize_doi(row) is Valid(_)) else {
          raise AmbiguousImportFormat
        }
        DoiList
      }
  }
  { text, format, }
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
  let text = decode_import(input, Some(ZoteroJson))
  let document = read_import_json(text, InvalidZoteroJson)
  if !explicit_format {
    guard infer_json_format(document) is ZoteroJson else {
      raise AmbiguousImportFormat
    }
  }
  { text, format: ZoteroJson, }
}

///|
fn import_format_error(format : ImportFormat?) -> InputError {
  match format {
    Some(ZoteroJson) => InvalidZoteroJson
    Some(CslJson) => InvalidCslJson
    Some(DoiList) => InvalidDoiList
    None => AmbiguousImportFormat
  }
}

///|
fn decode_import(
  input : BytesView,
  format : ImportFormat?,
) -> String raise InputError {
  @utf8.decode(input, ignore_bom=true) catch {
    _ => raise import_format_error(format)
  }
}

///|
fn read_import_json(
  text : String,
  invalid : InputError,
) -> Json raise InputError {
  let document = @json.parse(text, reject_duplicate_keys=true) catch {
    _ => raise invalid
  }
  guard document is (Object(_) | Array(_)) else { raise invalid }
  document
}

///|
fn infer_json_format(document : Json) -> ImportFormat raise InputError {
  let rows = match document {
    Array(rows) => rows
    row => [row]
  }
  let mut zotero = false
  let mut csl = false
  for row in rows {
    guard row is Object(fields) else { continue }
    if fields.get("itemType") is Some(String(kind)) && !kind.trim().is_empty() {
      zotero = true
    } else if !fields.contains("itemType") &&
      fields.get("type") is Some(String(kind)) &&
      !kind.trim().is_empty() {
      csl = true
    } else {
      raise AmbiguousImportFormat
    }
  }
  match (zotero, csl) {
    (true, false) => ZoteroJson
    (false, true) => CslJson
    _ => raise AmbiguousImportFormat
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
  if self.format is DoiList {
    return doi_rows(self.text).map(Json::string)
  }
  // Reparse the immutable validated source rather than sharing mutable JSON.
  let document = @json.parse(self.text, preserve_number_repr=true) catch {
    _ => abort("validated import JSON could not be read")
  }
  match document {
    Array(rows) => rows
    row => [row]
  }
}

///|
fn doi_rows(text : String) -> Array[String] {
  let rows = []
  for rest = text[:]; !rest.is_empty(); {
    guard rest.split_once("\n") is Some((line, tail)) else {
      rows.push(rest.to_owned())
      break
    }
    rows.push(line.strip_suffix("\r").unwrap_or(line).to_owned())
    continue tail
  }
  rows
}
