///|
/// A provisional offline conversion. `write` still requires validation against
/// the target schema and duplicate checks before submission.
///
/// ```mbt check
/// test {
///   let mapping : @import.CslMapping = @import.map_csl({ "type": "book" })
///   assert_true(mapping.write is Some({ "itemType": "book", .. }))
/// }
/// ```
pub struct CslMapping {
  write : Json?
  issue : ImportIssue?
  ignored_service_metadata : Bool
}

///|
fn unmapped_csl(
  issue : ImportIssue,
  ignored_service_metadata~ : Bool = false,
) -> CslMapping {
  { write: None, issue: Some(issue), ignored_service_metadata, }
}

///|
/// Convert one CSL JSON row without any network access.
///
/// ```mbt check
/// test {
///   let mapped = @import.map_csl({
///     "type": "chapter",
///     "container-title": "Example",
///   })
///   assert_true(mapped.write is Some({ "bookTitle": "Example", .. }))
/// }
/// ```
pub fn map_csl(row : Json) -> CslMapping {
  guard row is { "type": String(kind), .. } &&
    !kind.trim().is_empty() &&
    !kind.contains("\u0000") else {
    return unmapped_csl(InvalidRow)
  }
  let (item_type, container) = match kind {
    "article-journal" => ("journalArticle", "publicationTitle")
    "book" => ("book", "")
    "chapter" => ("bookSection", "bookTitle")
    "paper-conference" => ("conferencePaper", "proceedingsTitle")
    _ => ("", "")
  }
  let fields = { "itemType": Json::string(item_type) }
  guard row is Object(source) else { abort("validated CSL object") }
  let mut lossy = false
  let mut invalid_doi = false
  let mut ignored_service_metadata = false
  for name, value in source {
    let field = match name {
      "type" | "id" | "key" | "version" | "author" | "issued" => continue
      "DOI" => {
        guard value is String(doi) else {
          return unmapped_csl(InvalidRow, ignored_service_metadata~)
        }
        if doi.contains("\u0000") || @duplicates.normalize_doi(doi) is Invalid {
          invalid_doi = true
        } else if !doi.trim().is_empty() {
          fields[name] = value
        }
        continue
      }
      "title"
      | "volume"
      | "issue"
      | "publisher"
      | "ISBN"
      | "ISSN"
      | "language" => name
      "container-title" => container
      "short-container-title" =>
        if kind == "article-journal" {
          "journalAbbreviation"
        } else {
          ""
        }
      "published" | "published-print" | "published-online" => {
        guard valid_csl_date_shape(value) else {
          return unmapped_csl(InvalidRow, ignored_service_metadata~)
        }
        let issued = source.get("issued").bind(csl_date)
        if issued is Some(_) && issued == csl_date(value) {
          ignored_service_metadata = true
        } else {
          lossy = true
        }
        continue
      }
      "collection-title" => "series"
      "page" => "pages"
      "publisher-place" => "place"
      "URL" => "url"
      "abstract" => "abstractNote"
      "indexed"
      | "created"
      | "deposited"
      | "source"
      | "member"
      | "prefix"
      | "reference-count"
      | "references-count"
      | "is-referenced-by-count"
      | "reference"
      | "link"
      | "license"
      | "resource"
      | "content-domain"
      | "score" => {
        ignored_service_metadata = true
        continue
      }
      _ => {
        lossy = true
        continue
      }
    }
    match value {
      String(text) if text.contains("\u0000") =>
        return unmapped_csl(InvalidRow, ignored_service_metadata~)
      String(text) if text.trim().is_empty() => ()
      String(_) if field.is_empty() => lossy = true
      String(_) => fields[field] = value
      Array([String(text)]) if name == "short-container-title" &&
        !field.is_empty() &&
        !text.trim().is_empty() &&
        !text.contains("\u0000") => fields[field] = Json::string(text)
      Number(_, ..) if name is ("page" | "volume" | "issue") => {
        let digits = value.stringify()
        if digits.iter().all(c => c is ('0'..<='9')) {
          fields[field] = Json::string(digits)
        } else {
          lossy = true
        }
      }
      Array(parts) => {
        guard parts
          .iter()
          .all(part => part is String(text) && !text.contains("\u0000")) else {
          return unmapped_csl(InvalidRow, ignored_service_metadata~)
        }
        lossy = true
      }
      _ => return unmapped_csl(InvalidRow, ignored_service_metadata~)
    }
  }
  if source.get("author") is Some(authors) {
    guard authors is Array(authors) else {
      return unmapped_csl(InvalidRow, ignored_service_metadata~)
    }
    let creators = []
    for author in authors {
      guard author is Object(name) else {
        return unmapped_csl(InvalidRow, ignored_service_metadata~)
      }
      let name = name.copy()
      if name.get("sequence") is Some(String("first" | "additional")) {
        name.remove("sequence")
        ignored_service_metadata = true
      }
      if name.get("affiliation") is Some(Array([])) {
        name.remove("affiliation")
      }
      for part in ["literal", "family", "given"] {
        if name.get(part) is Some(value) {
          guard value is String(text) && !text.contains("\u0000") else {
            return unmapped_csl(InvalidRow, ignored_service_metadata~)
          }
        }
      }
      let creator = { "creatorType": Json::string("author") }
      match (name.get("literal"), name.get("family"), name.get("given")) {
        (Some(String(literal)), None, None) if name.length() == 1 &&
          !literal.trim().is_empty() => creator["name"] = Json::string(literal)
        (None, Some(String(family)), given) if !family.trim().is_empty() &&
          name.length() == (if given is Some(_) { 2 } else { 1 }) => {
          creator["lastName"] = Json::string(family)
          if given is Some(value) {
            guard value is String(given) else {
              return unmapped_csl(InvalidRow, ignored_service_metadata~)
            }
            if !given.trim().is_empty() {
              creator["firstName"] = Json::string(given)
            }
          }
        }
        _ => {
          lossy = true
          continue
        }
      }
      creators.push(Json::object(creator))
    }
    if !creators.is_empty() {
      fields["creators"] = Json::array(creators)
    }
  }
  if source.get("issued") is Some(issued) {
    guard valid_csl_date_shape(issued) else {
      return unmapped_csl(InvalidRow, ignored_service_metadata~)
    }
    if csl_date(issued) is Some(date) {
      fields["date"] = Json::string(date)
    } else {
      lossy = true
    }
  }
  if invalid_doi {
    unmapped_csl(InvalidDoi, ignored_service_metadata~)
  } else if item_type.is_empty() {
    unmapped_csl(UnsupportedType, ignored_service_metadata~)
  } else if lossy {
    unmapped_csl(UnmappedCslField, ignored_service_metadata~)
  } else {
    {
      write: Some(Json::object(fields)),
      issue: None,
      ignored_service_metadata,
    }
  }
}

///|
priv struct CslImportPreparation {
  metadata : @duplicates.MatchInput
  draft : @sdk.ImportDraft?
  issue : ImportIssue?
  ignored_service_metadata : Bool
}

///|
fn prepare_csl_import(
  schema : @sdk.Schema,
  row : Json,
  doi? : String,
) -> CslImportPreparation raise @sdk.ClientError {
  let mapped = map_csl(row)
  let pending : CslImportPreparation = {
    metadata: if mapped.issue is Some(InvalidRow) {
      @duplicates.MatchInput::new()
    } else {
      csl_match_input(row, doi?)
    },
    draft: None,
    issue: mapped.issue,
    ignored_service_metadata: mapped.ignored_service_metadata,
  }
  guard mapped.write is Some(Object(fields)) else { return pending }
  if doi is Some(doi) {
    fields["DOI"] = Json::string(doi)
  }
  let prepared = schema.prepare_import_draft(Json::object(fields)) catch {
    @sdk.ClientError(failure) if failure.reason is InputError =>
      return { ..pending, issue: Some(UnmappedCslField), }
    error => raise error
  }
  { ..pending, draft: Some(prepared), }
}

///|
fn csl_match_input(row : Json, doi? : String) -> @duplicates.MatchInput {
  guard row is Object(fields) else { return @duplicates.MatchInput::new() }
  fn text(name : String) -> String {
    match fields.get(name) {
      Some(String(value)) => value
      _ => ""
    }
  }
  let author = match fields.get("author") {
    Some(
      Array(
        [{ "literal": String(name), "family"? : None, "given"? : None, .. }, ..],
      ),
    ) => name
    Some(Array([{ "family": String(name), "literal"? : None, .. }, ..])) => name
    _ => ""
  }
  @duplicates.MatchInput::new(
    doi=doi.unwrap_or(text("DOI")),
    title=match fields.get("title") {
      Some(String(title) | Array([String(title)])) => title
      _ => ""
    },
    first_author=author,
    date=fields.get("issued").bind(csl_match_year).unwrap_or(""),
  )
}

///|
fn valid_csl_date_shape(value : Json) -> Bool {
  guard value is Object(fields) else { return false }
  if fields.get("literal") is Some(literal) {
    guard literal is String(text) && !text.contains("\u0000") else {
      return false
    }
  }
  match fields.get("date-parts") {
    None => true
    Some(Array(parts)) =>
      parts
      .iter()
      .all(part => {
        part is Array(numbers) &&
        numbers.iter().all(value => value is Number(_, ..))
      })
    _ => false
  }
}

///|
fn csl_match_year(value : Json) -> String? {
  // Use year positions only. Extra date details may block a write, but do
  // not erase the first usable year from the match evidence.
  if value is { "date-parts": Array(parts), .. } {
    for part in parts {
      if part is Array([first, ..]) &&
        csl_date_part(first) is Some(year) &&
        year >= 1 &&
        year <= 9999 {
        return Some(year.to_string().pad_start(4, '0'))
      }
    }
  }
  if value is { "literal": String(text), .. } {
    @sdk.bibliographic_year(text)
  } else {
    None
  }
}

///|
fn csl_date_part(value : Json) -> Int32? {
  guard value is Number(_, ..) else { return None }
  Some(@string.parse_int(value.stringify(), radix=10)) catch {
    _ => None
  }
}

///|
fn csl_date(value : Json) -> String? {
  guard value is Object(fields) &&
    fields.length() == 1 &&
    fields.get("date-parts") is Some(Array([Array(parts)])) &&
    parts is [_, ..] &&
    parts.length() <= 3 else {
    return None
  }
  let numbers = []
  for part in parts {
    guard csl_date_part(part) is Some(number) else { return None }
    numbers.push(number)
  }
  let year = numbers[0]
  guard year >= 1 && year <= 9999 else { return None }
  let date = year.to_string().pad_start(4, '0')
  guard numbers.get(1) is Some(month) else { return Some(date) }
  guard month >= 1 && month <= 12 else { return None }
  let date = date + "-" + month.to_string().pad_start(2, '0')
  guard numbers.get(2) is Some(day) else { return Some(date) }
  let max_day = match month {
    2 =>
      if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) {
        29
      } else {
        28
      }
    4 | 6 | 9 | 11 => 30
    _ => 31
  }
  guard day >= 1 && day <= max_day else { return None }
  Some(date + "-" + day.to_string().pad_start(2, '0'))
}
