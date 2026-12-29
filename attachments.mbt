///|
struct Attachments {
  library : Library
}

///|
/// An opaque file URL and the instance, library and key from the request.
/// The URL is sensitive: do not log it. It is not proof that a file exists,
/// belongs to the selected library, or is safe to open.
pub struct AttachmentLocation {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  url : String
}

///|
/// Obtain an attachment handle without connecting, sharing the client's binding.
pub fn Library::attachments(self : Library) -> Attachments {
  { library: self, }
}

///|
const FILE_LOCATION = "attachments.file_location"

///|
const VIEW_LOCATION = "attachments.view_location"

///|
const FILE_URL = "attachments.file_url"

///|
priv enum AttachmentReadMode {
  FileLocation
  ViewLocation
  FileUrl
}

///|
priv enum AttachmentLocationSource {
  LocationHeader
  PlainTextBody
}

///|
fn AttachmentReadMode::route(self : AttachmentReadMode) -> (String, String) {
  match self {
    FileLocation => (FILE_LOCATION, "/file")
    ViewLocation => (VIEW_LOCATION, "/file/view")
    FileUrl => (FILE_URL, "/file/view/url")
  }
}

///|
fn AttachmentReadMode::source(
  self : AttachmentReadMode,
) -> AttachmentLocationSource {
  match self {
    FileLocation | ViewLocation => LocationHeader
    FileUrl => PlainTextBody
  }
}

///|
fn AttachmentLocationSource::status(self : AttachmentLocationSource) -> Int32 {
  match self {
    LocationHeader => 302
    PlainTextBody => 200
  }
}

///|
fn Request::attachment_read_mode(self : Request) -> AttachmentReadMode? {
  match self.operation {
    FILE_LOCATION => Some(FileLocation)
    VIEW_LOCATION => Some(ViewLocation)
    FILE_URL => Some(FileUrl)
    _ => None
  }
}

///|
/// Read the 302 `Location` from `/items/{key}/file` in the selected library.
/// The response must identify the bound instance. Only unambiguous absolute
/// local `file:///` URLs are accepted; the encoding is preserved. No redirect
/// is followed and no file is inspected or opened. A 400 or 404 is `HttpError`
/// unless the response explicitly identifies a different instance, in which
/// case `InstanceChanged` takes precedence. A 404 does not distinguish a
/// missing item from a missing group.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let attachments = @zotctl.Client::new().personal_library().attachments()
///   let read : async () -> @zotctl.AttachmentLocation = () => {
///     attachments.file_location(key)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Attachments::file_location(
  self : Attachments,
  key : ItemKey,
) -> AttachmentLocation {
  self.read_location(key, FileLocation)
}

///|
/// Read the 302 `Location` from `/items/{key}/file/view` under the same
/// constraints as `file_location`. This does not display or open the file.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let group = @zotctl.GroupId::parse("7")
///   let attachments = @zotctl.Client::new().group_library(group).attachments()
///   let read : async () -> @zotctl.AttachmentLocation = () => {
///     attachments.view_location(key)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Attachments::view_location(
  self : Attachments,
  key : ItemKey,
) -> AttachmentLocation {
  self.read_location(key, ViewLocation)
}

///|
/// Read the 200 `text/plain` URL from `/items/{key}/file/view/url` in the
/// selected library. A matching, unambiguous instance is required. The
/// UTF-8 body must be exactly one encoded local `file:///` URL; it is not
/// trimmed. No redirect is followed and no file is inspected or opened.
/// Do not log the returned URL or treat it as proof of file availability.
///
/// ```mbt check
/// test {
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let group = @zotctl.GroupId::parse("7")
///   let attachments = @zotctl.Client::new().group_library(group).attachments()
///   let read : async () -> @zotctl.AttachmentLocation = () => {
///     attachments.file_url(key)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Attachments::file_url(
  self : Attachments,
  key : ItemKey,
) -> AttachmentLocation {
  self.read_location(key, FileUrl)
}

///|
async fn Attachments::read_location(
  self : Attachments,
  key : ItemKey,
  mode : AttachmentReadMode,
) -> AttachmentLocation {
  let (operation, suffix) = mode.route()
  let source = mode.source()
  let client = self.library.client
  let (server_id, headers) = client.bound_headers()
  let library = self.library.target_id()
  let reply = client.read({
    url: client.url + library.api_path() + "/items/" + key.0 + suffix,
    operation,
    headers,
    require_instance_on_success: false,
  })
  guard reply.status == source.status() else {
    let reason = match reply.status {
      200..<=399 => InvalidResponse
      401 => AuthRequired
      412 => InstanceChanged
      501 => UnsupportedVersion
      _ => HttpError
    }
    raise diagnostic(reason, operation~, status=reply.status)
  }
  let invalid = diagnostic(InvalidResponse, operation~, status=reply.status)
  let url = match source {
    PlainTextBody => @utf8.decode(reply.body) catch { _ => raise invalid }
    LocationHeader => {
      guard reply.headers.get("Location") is Some(url) else { raise invalid }
      url
    }
  }
  guard is_attachment_file_url(url) else { raise invalid }
  { server_id, library, key, url, }
}

///|
fn is_attachment_url_media_type(raw : String) -> Bool {
  let media = raw[:].to_lower().trim(chars=" \t")
  match media.split_once(";") {
    None => media == "text/plain"
    Some((name, parameter)) => {
      guard name.trim(chars=" \t") == "text/plain" &&
        parameter.split_once("=") is Some((key, value)) &&
        key.trim(chars=" \t") == "charset" else {
        return false
      }
      let value = value.trim(chars=" \t")
      value == "utf-8" || value == "\"utf-8\""
    }
  }
}

///|
fn is_attachment_file_url(url : String) -> Bool {
  guard url.strip_prefix("file:///") is Some(path) &&
    !path.is_empty() &&
    !path.has_prefix("/") else {
    return false
  }
  let chars = path.iter()
  while chars.next() is Some(c) {
    if c == '%' {
      guard chars.next() is Some(high) &&
        chars.next() is Some(low) &&
        is_attachment_hex(high) &&
        is_attachment_hex(low) &&
        !(high == '0' && low == '0') else {
        return false
      }
    } else if !(c
      is ('a'..<='z'
      | 'A'..<='Z'
      | '0'..<='9'
      | '-'
      | '.'
      | '_'
      | '~'
      | '!'
      | '$'
      | '&'
      | '\''
      | '('
      | ')'
      | '*'
      | '+'
      | ';'
      | '='
      | ':'
      | '@'
      | '/')) {
      // The HTTP parser joins duplicate headers with a raw comma.
      return false
    }
  }
  true
}

///|
fn is_attachment_hex(c : Char) -> Bool {
  c is ('0'..<='9' | 'A'..<='F' | 'a'..<='f')
}
