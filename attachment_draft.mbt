///|
/// Immutable metadata for a new attachment. It does not upload a file.
///
/// ```mbt check
/// test {
///   ignore(
///     @zotctl.AttachmentDraft::linked_url(
///       "Reference", "https://example.invalid/reference",
///     ),
///   )
/// }
/// ```
struct AttachmentDraft {
  title : String
  target : AttachmentTarget
  parent : ItemKey?
  content_type : String?
}

///|
/// Describe an external HTTP(S) attachment without visiting the URL.
///
/// ```mbt check
/// test {
///   ignore(
///     @zotctl.AttachmentDraft::linked_url(
///       "Reference", "https://example.invalid/reference",
///     ),
///   )
/// }
/// ```
pub fn AttachmentDraft::linked_url(
  title : String,
  url : String,
  parent? : ItemKey,
  content_type? : String,
) -> AttachmentDraft raise ClientError {
  {
    title: attachment_title(title),
    target: External(attachment_url(url)),
    parent,
    content_type: attachment_optional_content_type(content_type),
  }
}

///|
/// Describe a storage record to which a file may later be uploaded. This
/// constructor neither accesses a file nor uploads it.
///
/// ```mbt check
/// test {
///   ignore(
///     @zotctl.AttachmentDraft::imported_file(
///       "Example",
///       "example.pdf",
///       content_type="application/pdf",
///     ),
///   )
/// }
/// ```
pub fn AttachmentDraft::imported_file(
  title : String,
  filename : String,
  parent? : ItemKey,
  content_type? : String,
) -> AttachmentDraft raise ClientError {
  {
    title: attachment_title(title),
    target: Storage(attachment_filename(filename)),
    parent,
    content_type: attachment_optional_content_type(content_type),
  }
}

///|
/// Describe a storage record and its HTTP(S) source without fetching or
/// uploading a file.
///
/// ```mbt check
/// test {
///   ignore(
///     @zotctl.AttachmentDraft::imported_url(
///       "Example", "https://example.invalid/file.pdf", "file.pdf",
///     ),
///   )
/// }
/// ```
pub fn AttachmentDraft::imported_url(
  title : String,
  url : String,
  filename : String,
  parent? : ItemKey,
  content_type? : String,
) -> AttachmentDraft raise ClientError {
  {
    title: attachment_title(title),
    target: StorageFromUrl(attachment_url(url), attachment_filename(filename)),
    parent,
    content_type: attachment_optional_content_type(content_type),
  }
}

///|
/// Describe an absolute local path to store in the personal library. The
/// caller is responsible for ensuring that it refers to a readable local
/// regular file. The SDK performs no file operations.
///
/// ```mbt check
/// test {
///   let link = (absolute_path : String) => {
///     @zotctl.AttachmentDraft::linked_file("Example", absolute_path)
///   }
///   ignore(link)
/// }
/// ```
pub fn AttachmentDraft::linked_file(
  title : String,
  path : String,
  parent? : ItemKey,
  content_type? : String,
) -> AttachmentDraft raise ClientError {
  {
    title: attachment_title(title),
    target: Local(attachment_local_path(path)),
    parent,
    content_type: attachment_optional_content_type(content_type),
  }
}

///|
fn attachment_local_path(path : String) -> String raise ClientError {
  let invalid = diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  guard !attachment_has_controls(path) else { raise invalid }
  let windows = @path.sep == '\\'
  let path = if windows { path.replace_all(old="/", new="\\") } else { path }
  let parts = if windows {
    guard path.length() > 3 &&
      path[0] is ('a'..<='z' | 'A'..<='Z') &&
      path[1] == ':' &&
      path[2] == '\\' else {
      raise invalid
    }
    path[3:].split("\\").to_array()
  } else {
    guard path.has_prefix("/") && !path.contains("\\") else { raise invalid }
    path[1:].split("/").to_array()
  }
  guard !parts.is_empty() &&
    parts
    .iter()
    .all(part => {
      !part.is_empty() &&
      part != "." &&
      part != ".." &&
      (!windows || valid_attachment_filename(part))
    }) &&
    !parts[parts.length() - 1].to_lower().has_prefix(".zotero") else {
    raise invalid
  }
  path
}

///|
priv enum AttachmentTarget {
  External(String)
  Storage(String)
  StorageFromUrl(String, String)
  Local(String)
}

///|
fn AttachmentTarget::mode(self : AttachmentTarget) -> String {
  match self {
    External(_) => "linked_url"
    Storage(_) => "imported_file"
    StorageFromUrl(_, _) => "imported_url"
    Local(_) => "linked_file"
  }
}

///|
fn AttachmentDraft::creation_payload(
  self : AttachmentDraft,
) -> Map[String, Json] {
  let fields : Map[String, Json] = {
    "itemType": "attachment",
    "linkMode": self.target.mode(),
    "title": self.title,
  }
  if self.parent is Some(key) {
    fields["parentItem"] = Json::string(key.0)
  }
  match self.target {
    External(url) => fields["url"] = Json::string(url)
    Storage(filename) => fields["filename"] = Json::string(filename)
    Local(path) => fields["path"] = Json::string(path)
    StorageFromUrl(url, filename) => {
      fields["url"] = Json::string(url)
      fields["filename"] = Json::string(filename)
    }
  }
  if self.content_type is Some(content_type) {
    fields["contentType"] = Json::string(content_type)
  }
  fields
}

///|
fn attachment_filename(name : String) -> String raise ClientError {
  guard valid_attachment_filename(name[:]) &&
    !name[:].to_lower().has_prefix(".zotero") else {
    raise diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  }
  name
}

///|
fn valid_attachment_filename(name : StringView) -> Bool {
  if name.is_empty() ||
    name.has_suffix(".") ||
    name.has_suffix(" ") ||
    name
    .iter()
    .any(c => {
      c is ('/' | '\\' | ':' | '<' | '>' | '"' | '|' | '?' | '*') ||
      attachment_control(c)
    }) {
    return false
  }
  let stem = name.split(".").next().unwrap().trim_end(chars=" ").to_upper()
  !(stem is ("CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$" | "CLOCK$")) &&
  !((stem.has_prefix("COM") || stem.has_prefix("LPT")) &&
  stem.length() == 4 &&
  stem[3] is ('0'..<='9' | '¹' | '²' | '³'))
}

///|
fn attachment_content_type(value : String) -> String raise ClientError {
  let parts = value[:].split("/").to_array()
  guard parts is [kind, subtype] &&
    [kind, subtype]
    .iter()
    .all(part => {
      !part.is_empty() &&
      part
      .iter()
      .all(c => {
        c
        is ('a'..<='z'
        | 'A'..<='Z'
        | '0'..<='9'
        | '!'
        | '#'
        | '$'
        | '%'
        | '&'
        | '\''
        | '+'
        | '-'
        | '.'
        | '^'
        | '_'
        | '`'
        | '|'
        | '~')
      })
    }) else {
    raise diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  }
  value
}

///|
const ATTACHMENT_DRAFT = "attachments.draft"

///|
fn attachment_has_controls(value : String) -> Bool {
  value.iter().any(attachment_control)
}

///|
fn attachment_control(c : Char) -> Bool {
  c.to_int() < 32 || (c.to_int() >= 127 && c.to_int() <= 159)
}

///|
fn attachment_title(title : String) -> String raise ClientError {
  let normalized = title.trim().to_owned()
  guard !attachment_has_controls(title) && !normalized.is_empty() else {
    raise diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  }
  normalized
}

///|
fn attachment_url(value : String) -> String raise ClientError {
  let url = @url.parse(value) catch {
    _ => raise diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  }
  guard url.scheme is Some("http" | "https") &&
    url.userinfo is None &&
    url.host is Some(host) &&
    valid_attachment_url_host(host) &&
    !attachment_has_controls(value) &&
    !value.iter().any(c => c.is_whitespace()) else {
    raise diagnostic(InputError, operation=ATTACHMENT_DRAFT)
  }
  value
}

///|
fn valid_attachment_url_host(host : String) -> Bool {
  // The URI parser already validated bracketed IPv6 literals.
  if host.has_prefix("[") {
    return true
  }
  let name = host.strip_suffix(".").unwrap_or(host[:])
  let labels = name.split(".").to_array()
  if name.length() > 253 ||
    !labels
    .iter()
    .all(label => {
      !label.is_empty() &&
      label.length() <= 63 &&
      !label.has_prefix("-") &&
      !label.has_suffix("-") &&
      label.iter().all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '-'))
    }) {
    return false
  }
  if labels.length() > 1 && labels.iter().all(label => digits(label.to_owned())) {
    return labels.length() == 4 &&
      labels
      .iter()
      .all(label => {
        label.length() <= 3 &&
        (label.length() == 1 || !label.has_prefix("0")) &&
        decimal(label.to_owned()) is Some(value) &&
        value <= 255
      })
  }
  true
}

///|
fn attachment_optional_content_type(
  value : String?,
) -> String? raise ClientError {
  match value {
    None => None
    Some(value) => Some(attachment_content_type(value))
  }
}
