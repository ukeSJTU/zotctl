///|
/// Validated source metadata and an optional draft for an editable type.
///
/// ```mbt check
/// test {
///   let doi = (row : @zotctl.ImportDraft) => row.data.doi
///   ignore(doi)
/// }
/// ```
pub struct ImportDraft {
  data : BibliographicData
  mapped : Bool
  doi_write_stable : Bool
  draft : NewItem?
}

///|
/// Validate an editable Zotero import row without using its source identity.
/// The source may use an unsupported bibliography type, but malformed or
/// protected fields raise an input error.
///
/// ```mbt check
/// test {
///   let inspect : (@zotctl.Schema, Json) -> @zotctl.ImportDraft raise @zotctl.ClientError = (
///     schema,
///     row,
///   ) => schema.prepare_import_draft(row)
///   ignore(inspect)
/// }
/// ```
pub fn Schema::prepare_import_draft(
  self : Schema,
  row : Json,
) -> ImportDraft raise ClientError {
  let invalid = diagnostic(InputError, operation="items.import.fields")
  guard row is Object(input) &&
    input.get("itemType") is Some(String(kind)) &&
    !kind.trim().is_empty() else {
    raise invalid
  }
  let fields = input.copy()
  fields.remove("key")
  fields.remove("version")
  for name, _ in fields {
    guard name is ("itemType" | "collections" | "tags" | "creators") ||
      !reserved_bibliography_field(name) else {
      raise invalid
    }
  }
  let supported = match (classify(kind, Map([])) catch { _ => Unknown }) {
    Attachment | Note | Annotation => raise invalid
    Bibliography(_) => true
    Unknown => false
  }
  let rules = Some(self.bibliography_rules(kind)) catch {
    ClientError(f) if f.operation == "new_bibliography.itemType" => None
    error => raise error
  }
  let data = bibliography(fields) catch { _ => raise invalid }
  let fixed = scan_bibliography_aliases(kind, fields, data) catch {
    _ => raise invalid
  }
  match rules {
    None => {
      validate_unmapped_import_fields(fields, invalid)
      { data: fixed, mapped: false, doi_write_stable: false, draft: None, }
    }
    Some(rules) => {
      let data = import_metadata_aliases(fields, fixed, rules, invalid)
      let data = if zotero_trim(data.title).is_empty() {
        { ..data, title: "", }
      } else {
        data
      }
      fields.remove("itemType")
      let draft = bibliography_draft(
        kind,
        fields,
        rules.fields,
        rules.roles,
        allow_incomplete=true,
      )
      {
        data,
        mapped: supported,
        doi_write_stable: supported && import_doi_write_stable(draft, rules),
        draft: if !supported || data.title.trim().is_empty() {
          None
        } else {
          Some(draft)
        },
      }
    }
  }
}

///|
fn import_doi_write_stable(draft : NewItem, rules : BibliographyRules) -> Bool {
  guard rules.fields.get("DOI") is Some(field) else { return true }
  guard draft.to_json() is Object(fields) else { abort("invalid import draft") }
  // Zotero trims and NFC-normalizes strings before storage. ASCII survives
  // NFC, including the ASCII percent escapes of an original DOI URL.
  match fields.get(field) {
    Some(String(value)) => value.iter().all(c => c <= '\u{007F}')
    None => true
    _ => false
  }
}

///|
fn validate_unmapped_import_fields(
  fields : Map[String, Json],
  invalid : ClientError,
) -> Unit raise ClientError {
  for name, value in fields {
    match name {
      "itemType" => ()
      "collections" => ignore(bibliography_collections(value))
      "tags" => ignore(bibliography_tags(value))
      "creators" => {
        guard value is Array(rows) else { raise invalid }
        let roles : Set[String] = Set([])
        for row in rows {
          guard row is { "creatorType": String(role), .. } &&
            schema_protocol_name(role) else {
            raise invalid
          }
          roles.insert(role)
        }
        ignore(bibliography_creators(value, roles))
      }
      _ => {
        guard value is String(text) &&
          !text.contains("\u0000") &&
          (name is ("title" | "DOI") || !text.trim().is_empty()) else {
          raise invalid
        }
        if name == "accessDate" {
          ignore(bibliography_text(text, "accessDate"))
        }
      }
    }
  }
}
