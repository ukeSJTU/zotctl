///|
fn trash_attachment_mode(
  item : Item,
  fields : Map[String, Json],
  invalid : ClientError,
) -> String raise ClientError {
  guard fields.get("linkMode") is Some(String(mode)) else { raise invalid }
  match mode {
    "imported_file" | "imported_url" => {
      guard fields.get("filename") is Some(String(name)) &&
        !fields.contains("path") else {
        raise invalid
      }
      ignore(attachment_filename(name)) catch {
        _ => raise invalid
      }
    }
    "linked_url" => {
      guard fields.get("url") is Some(String(url)) &&
        !fields.contains("path") &&
        !fields.contains("filename") else {
        raise invalid
      }
      ignore(attachment_url(url)) catch {
        _ => raise invalid
      }
    }
    "linked_file" => {
      guard item.library is Personal &&
        fields.get("path") is Some(String(path)) &&
        valid_trash_link_path(path) &&
        !fields.contains("filename") else {
        raise invalid
      }
    }
    _ => raise invalid
  }
  mode
}

///|
fn validate_trash_attachment(
  item : Item,
  fields : Map[String, Json],
  mode : String,
  invalid : ClientError,
) -> Unit raise ClientError {
  guard fields.get("contentType") is Some(String(_)) &&
    fields.get("charset") is Some(String(_)) else {
    raise invalid
  }
  for field, value in fields {
    let safe = match (field, value) {
      (
        "key"
        | "version"
        | "itemType"
        | "parentItem"
        | "deleted"
        | "linkMode"
        | "filename"
        | "path"
        | "tags"
        | "collections"
        | "relations",
        _,
      ) => true
      ("note", String(body)) => membership_note_stable(body)
      ("dateAdded" | "dateModified" | "accessDate", String(date)) =>
        valid_bibliography_date(date[:])
      ("inPublications", True | False) => item.library is Personal
      ("extra", String("")) => true
      ("url" | "title", String(text)) =>
        attachment_field_nfc_stable(text) &&
        safe_retained_bibliography_field(field, value)
      ("contentType", String(text)) =>
        text.is_empty() ||
        (Some(attachment_content_type(text)) catch { _ => None }) is Some(_)
      ("charset", String(text)) => text.is_empty() || text == "UTF-8"
      ("lastRead", _) =>
        item.library is Personal &&
        trash_attachment_timestamp(value, minimum=1L)
      ("mtime" | "md5", Null) => mode is ("imported_file" | "imported_url")
      ("mtime", _) =>
        mode is ("imported_file" | "imported_url") &&
        trash_attachment_timestamp(value, minimum=0L)
      ("md5", String(text)) =>
        mode is ("imported_file" | "imported_url") &&
        text.length() == 32 &&
        text.iter().all(c => c is ('0'..<='9' | 'a'..<='f'))
      _ => false
    }
    guard safe else { raise invalid }
  }
}

///|
fn trash_attachment_timestamp(value : Json, minimum~ : Int64) -> Bool {
  let n = nonnegative(value) catch { _ => return false }
  n >= minimum && n <= 9007199254740991L
}

///|
fn valid_trash_link_path(path : String) -> Bool {
  if path.strip_prefix("attachments:") is Some(relative) {
    let segments = relative.split("/").to_array()
    !segments.is_empty() &&
    segments.iter().all(valid_attachment_filename) &&
    !segments[segments.length() - 1].to_lower().has_prefix(".zotero")
  } else {
    (Some(attachment_local_path(path)) catch { _ => None }) is Some(_)
  }
}
