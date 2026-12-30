///|
fn fixed_bibliography(
  item_type : String,
  fields : Json,
  mappings : String,
  roles : String,
) -> NewItem raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography")
  guard fields is Object(fields) else { raise invalid }
  let names : Map[String, String] = Map([])
  for mapping in mappings.split(",") {
    let names_in_mapping = mapping.split(":").iter().collect()
    let canonical = names_in_mapping[0].to_owned()
    for name in names_in_mapping {
      names[name.to_owned()] = canonical
    }
  }
  let allowed_roles : Set[String] = Set(
    roles.split(",").iter().map(role => role.to_owned()).collect(),
  )
  bibliography_draft(item_type, fields, names, allowed_roles)
}

///|
fn bibliography_draft(
  item_type : String,
  fields : Map[String, Json],
  names : Map[String, String],
  roles : Set[String],
  allow_incomplete~ : Bool = false,
) -> NewItem raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography.fields")
  let data : Map[String, Json] = { "itemType": Json::string(item_type) }
  let mut has_content = false
  for key, value in fields {
    if key == "collections" {
      data[key] = Json::array(
        bibliography_collections(value).map(k => Json::string(k.0)),
      )
      continue
    }
    if key == "tags" {
      data[key] = Json::array(bibliography_tags(value))
      continue
    }
    if key == "creators" {
      let creators = bibliography_creators(value, roles)
      has_content = has_content || !creators.is_empty()
      data[key] = Json::array(creators)
      continue
    }
    if key == "extra" {
      raise diagnostic(InputError, operation="new_bibliography.extra")
    }
    guard !reserved_bibliography_field(key) &&
      names.get(key) is Some(canonical) &&
      !reserved_bibliography_field(canonical) else {
      raise invalid
    }
    guard value is String(text) && !data.contains(canonical) else {
      raise diagnostic(InputError, operation="new_bibliography." + canonical)
    }
    let allows_blank = names.get("title") == Some(canonical) ||
      names.get("DOI") == Some(canonical)
    data[canonical] = if allow_incomplete &&
      allows_blank &&
      text.trim().is_empty() {
      Json::string(text)
    } else {
      Json::string(bibliography_text(text, canonical))
    }
    has_content = true
  }
  guard has_content || allow_incomplete else { raise invalid }
  if allow_incomplete &&
    names.get("DOI") is Some(field) &&
    data.get(field) is Some(String(value)) &&
    value.trim().is_empty() {
    data.remove(field)
  }
  { content: BibliographyDraft(Json::object(data).stringify()), parent: None, }
}

///|
fn reserved_bibliography_field(name : String) -> Bool {
  name
  is ("itemType"
  | "extra"
  | "key"
  | "version"
  | "parentItem"
  | "deleted"
  | "relations"
  | "data"
  | "library"
  | "meta"
  | "links"
  | "dateAdded"
  | "dateModified"
  | "inPublications"
  | "md5"
  | "mtime"
  | "lastRead"
  | "linkMode"
  | "filename"
  | "contentType"
  | "charset"
  | "path"
  | "annotationType"
  | "annotationAuthorName"
  | "annotationText"
  | "annotationComment"
  | "annotationColor"
  | "annotationPageLabel"
  | "annotationSortIndex"
  | "annotationPosition"
  | "creators"
  | "tags"
  | "collections"
  | "note")
}

///|
fn bibliography_collections(value : Json) -> Array[ItemKey] raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography.collections")
  guard value is Array(keys) else { raise invalid }
  let seen : Set[String] = Set([])
  keys.map(key => {
    guard key is String(key) && !seen.contains(key) else { raise invalid }
    seen.insert(key)
    ItemKey::parse(key) catch {
      _ => raise invalid
    }
  })
}

///|
fn bibliography_tags(value : Json) -> Array[Json] raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography.tags")
  guard value is Array(tags) else { raise invalid }
  let seen : Set[String] = Set([])
  tags.map(row => {
    guard row is Object(fields) && fields.get("tag") is Some(String(text)) else {
      raise invalid
    }
    let text = bibliography_text(text, "tags.tag")
    guard !seen.contains(text) else { raise invalid }
    seen.insert(text)
    let result : Map[String, Json] = { "tag": Json::string(text) }
    match fields.get("type") {
      None if fields.length() == 1 => ()
      Some(value) if fields.length() == 2 &&
        bibliography_tag_type(value) is Some(n) =>
        result["type"] = Json::number(n.to_double())
      _ => raise invalid
    }
    Json::object(result)
  })
}

///|
// Compare the decimal coefficient and exponent without rounding or expanding it.
fn bibliography_tag_type(value : Json) -> Int32? {
  guard value is Number(_, ..) else { return None }
  let text = value.stringify()
  let (mantissa, exponent) = match text[:].split_once("e") {
    Some(parts) => parts
    None => text[:].split_once("E").unwrap_or((text[:], "0"[:]))
  }
  let unsigned = mantissa.strip_prefix("-").unwrap_or(mantissa)
  let (whole, fraction) = unsigned.split_once(".").unwrap_or((unsigned, ""[:]))
  let exponent_digits = if exponent.strip_prefix("-") is Some(rest) {
    rest
  } else {
    exponent.strip_prefix("+").unwrap_or(exponent)
  }
  guard digits(whole) &&
    (whole.length() == 1 || !whole.has_prefix("0")) &&
    (unsigned == whole || digits(fraction)) &&
    digits(exponent_digits) else {
    return None
  }
  let coefficient = whole.to_owned() + fraction.to_owned()
  let significant = coefficient.trim_start(chars="0")
  if significant.is_empty() {
    return Some(0)
  }
  let core = significant.trim_end(chars="0")
  guard unsigned == mantissa && core == "1" else { return None }
  let required = fraction.length() - (significant.length() - core.length())
  let magnitude = exponent_digits.trim_start(chars="0")
  if magnitude.is_empty() {
    return if required == 0 { Some(1) } else { None }
  }
  let signed = if exponent.has_prefix("-") {
    "-" + magnitude.to_owned()
  } else {
    magnitude.to_owned()
  }
  if signed == required.to_string() {
    Some(1)
  } else {
    None
  }
}

///|
fn bibliography_creators(
  value : Json,
  roles : Set[String],
) -> Array[Json] raise ClientError {
  let invalid = diagnostic(InputError, operation="new_bibliography.creators")
  guard value is Array(creators) else { raise invalid }
  creators.map(row => {
    guard row is Object(fields) &&
      fields.get("creatorType") is Some(String(role)) &&
      roles.contains(role) else {
      raise invalid
    }
    let result : Map[String, Json] = { "creatorType": Json::string(role) }
    if fields.get("name") is Some(String(name)) && fields.length() == 2 {
      result["name"] = Json::string(bibliography_text(name, "creators.name"))
    } else {
      guard fields.get("lastName") is Some(String(last)) &&
        !fields.contains("name") &&
        fields.length() == (if fields.contains("firstName") { 3 } else { 2 }) else {
        raise invalid
      }
      result["lastName"] = Json::string(
        bibliography_text(last, "creators.lastName"),
      )
      if fields.get("firstName") is Some(first) {
        guard first is String(first) else { raise invalid }
        result["firstName"] = Json::string(
          bibliography_text(first, "creators.firstName"),
        )
      }
    }
    Json::object(result)
  })
}

///|
/// Trim the whitespace Zotero removes from both ends before storing text.
///
/// ```mbt check
/// test {
///   assert_eq(@zotctl.import_trim_text("\u{00A0}Reading").to_owned(), "Reading")
/// }
/// ```
pub fn import_trim_text(text : String) -> StringView {
  zotero_trim(text)
}

///|
fn zotero_trim(text : String) -> StringView {
  text.trim(chars=TAG_DELETE_TRIM)
}

///|
fn bibliography_text(text : String, field : String) -> String raise ClientError {
  let trimmed = text.trim()
  guard !trimmed.is_empty() && !text.contains("\u0000") else {
    raise diagnostic(InputError, operation="new_bibliography." + field)
  }
  if field == "accessDate" && !valid_bibliography_date(trimmed) {
    raise diagnostic(InputError, operation="new_bibliography.accessDate")
  }
  if field == "abstractNote" {
    return trimmed.to_owned()
  }
  let out = StringBuilder()
  let mut line_break = false
  for c in trimmed {
    if c is ('\r' | '\n') {
      if !line_break {
        out.write_char(' ')
      }
      line_break = true
    } else {
      out.write_char(c)
      line_break = false
    }
  }
  out.to_string()
}

///|
fn valid_bibliography_date(date : StringView) -> Bool {
  let length = date.length()
  guard length is (10 | 20) &&
    date[4] == '-' &&
    date[7] == '-' &&
    decimal(date[:4]) is Some(year) &&
    year > 0 &&
    decimal(date[5:7]) is Some(month) &&
    month is (1..<=12) &&
    decimal(date[8:10]) is Some(day) &&
    day > 0 &&
    day <= @httpdate.month_lengths(year)[month - 1] else {
    return false
  }
  length == 10 ||
  (
    date[10] == 'T' &&
    date[13] == ':' &&
    date[16] == ':' &&
    date[19] == 'Z' &&
    decimal(date[11:13]) is Some(hour) &&
    hour < 24 &&
    decimal(date[14:16]) is Some(minute) &&
    minute < 60 &&
    decimal(date[17:19]) is Some(second) &&
    second < 60
  )
}
