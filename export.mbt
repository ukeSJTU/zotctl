///|
pub(all) enum ExportFormat {
  BibTeX
}

///|
const EXPORT_ITEMS = "items.export_items"

///|
/// Return one native BibTeX document for a nonempty selection.
/// Validation finishes before any text is returned.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let run : async () -> String = () => {
///     items.export_items([@zotctl.ItemKey::parse("ABCD2345")], BibTeX)
///   }
///   ignore(run)
/// }
/// ```
pub async fn Items::export_items(
  self : Items,
  keys : Array[ItemKey],
  format : ExportFormat,
) -> String {
  self.library.require_personal(EXPORT_ITEMS)
  self.export_keys(keys.map(k => k.0), format)
}

///|
pub enum ExportInputReason {
  InvalidKey
  Missing
  NotBibliography
}

///|
pub struct ExportIssue {
  index : Int32
  key : String
  reason : ExportInputReason
}

///|
pub suberror ExportInputError {
  ExportInputError(String, Array[ExportIssue])
}

///|
/// Validate raw keys together, including malformed inputs. ExportInputError
/// reports each distinct invalid selection at its first zero-based index.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let run : async () -> String = () => {
///     items.export_keys(["ABCD2345", "EFGH5678"], BibTeX)
///   }
///   ignore(run)
/// }
/// ```
pub async fn Items::export_keys(
  self : Items,
  keys : Array[String],
  format : ExportFormat,
) -> String {
  self.library.require_personal(EXPORT_ITEMS)
  if keys.is_empty() {
    raise ExportInputError(EXPORT_ITEMS, [])
  }
  let report = self.get_many(keys) catch {
    ClientError(f) => raise ClientError({ ..f, operation: EXPORT_ITEMS, })
    e => raise e
  }
  let errors : Array[ExportIssue] = []
  for entry in report.entries {
    let reason : ExportInputReason = match entry.result {
      InvalidKey => InvalidKey
      Missing => Missing
      Found(item) if item.data is Bibliography(_) &&
        item.parent_key(operation=EXPORT_ITEMS) is None => continue
      Found(_) => NotBibliography
    }
    errors.push({ index: entry.index, key: entry.key, reason, })
  }
  if !errors.is_empty() {
    raise ExportInputError(EXPORT_ITEMS, errors)
  }
  let selection = report.entries.map(e => e.key).join(",")
  let (_, headers) = self.library.client.bound_headers()
  let name = match format {
    BibTeX => "bibtex"
  }
  let reply = self.library.client.read({
    url: self.library.client.url +
    "users/0/items/top?itemKey=\{selection}&format=\{name}",
    headers,
    operation: EXPORT_ITEMS,
    require_instance_on_success: false,
  })
  reply.require_collection_success(EXPORT_ITEMS)
  guard reply.headers.get("Content-Type") is Some(media) &&
    media.split(";").to_array()[0].trim().to_owned().to_lower() == "text/plain" else {
    raise ExportValidationError(EXPORT_ITEMS, 200, MediaType)
  }
  let text = @utf8.decode(reply.body) catch {
    _ => raise ExportValidationError(EXPORT_ITEMS, 200, Encoding)
  }
  validate_bibtex(text, report.entries.length())
  text
}

///|
fn validate_bibtex(
  text : String,
  expected : Int32,
) -> Unit raise ExportValidationError {
  let seen : Map[String, Bool] = Map([])
  let bad = ExportValidationError(EXPORT_ITEMS, 200, Syntax)
  let chars = text.iter().to_array()
  let mut i = 0
  while i < chars.length() {
    if chars[i] is (' ' | '\r' | '\t' | '\n') {
      i += 1
      continue
    }
    guard chars[i] == '@' else { raise bad }
    i += 1
    let kind = StringBuilder()
    while i < chars.length() && chars[i] != '{' {
      let c = chars[i]
      guard (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') else { raise bad }
      kind.write_char(c)
      i += 1
    }
    if kind.to_string().to_lower() is ("" | "comment" | "string" | "preamble") {
      raise bad
    }
    i += 1
    let key = StringBuilder()
    while i < chars.length() && chars[i] != ',' {
      let c = chars[i]
      if c <= ' ' || c is ('{' | '}' | '#' | '%' | '"') {
        raise bad
      }
      key.write_char(c)
      i += 1
    }
    let name = key.to_string().to_lower()
    guard !name.is_empty() && i < chars.length() else { raise bad }
    if seen.contains(name) {
      raise ExportValidationError(EXPORT_ITEMS, 200, DuplicateKey)
    }
    seen[name] = true
    i += 1
    let mut depth = 1
    while i < chars.length() && depth > 0 {
      if chars[i] == '\\' {
        i += 2
        continue
      }
      if chars[i] == '{' {
        depth += 1
      } else if chars[i] == '}' {
        depth -= 1
      }
      i += 1
    }
    guard depth == 0 else { raise bad }
  }
  if seen.length() != expected {
    raise ExportValidationError(EXPORT_ITEMS, 200, CountMismatch)
  }
}

///|
pub enum ExportValidationReason {
  DuplicateKey
  Syntax
  CountMismatch
  MediaType
  Encoding
}

///|
pub suberror ExportValidationError {
  ExportValidationError(String, Int32, ExportValidationReason)
}
