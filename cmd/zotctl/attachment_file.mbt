///|
priv enum AttachmentFileReason {
  ExternalLink
  UnsupportedAttachment
  InvalidFileUrl
  FileMissing
  FileNotRegular
  FileDenied
  UnsafePath
  FileIoError
  NotPdf
  OpenFailed
}

///|
priv suberror AttachmentFileError {
  AttachmentFileError(AttachmentFileReason)
}

///|
fn attachment_file_label(
  error : AttachmentFileReason,
) -> (String, String, Int32) {
  match error {
    ExternalLink => ("EXTERNAL_LINK", "Attachment is an external link", 2)
    UnsupportedAttachment =>
      ("UNSUPPORTED_ATTACHMENT", "Attachment mode is not supported", 2)
    InvalidFileUrl =>
      ("INVALID_RESPONSE", "Invalid Zotero file URL response", 1)
    FileMissing => ("FILE_NOT_FOUND", "Attachment file is missing", 1)
    FileNotRegular =>
      ("NOT_REGULAR_FILE", "Attachment is not a regular file", 1)
    FileDenied => ("ACCESS_DENIED", "Attachment file access denied", 3)
    UnsafePath => ("UNSAFE_PATH", "Attachment path is unsafe", 2)
    NotPdf => ("NOT_PDF", "Attachment is not a PDF", 2)
    OpenFailed =>
      ("OPEN_FAILED", "Could not open attachment with the system reader", 1)
    FileIoError => ("IO_ERROR", "Could not inspect attachment file", 1)
  }
}

///|
async fn[T] report_attachment_file(
  json : Bool,
  error : AttachmentFileReason,
  item : @sdk.Item,
  library : String,
) -> T {
  let (code, message, exit) = attachment_file_label(error)
  let status = if error is InvalidFileUrl { Some(200) } else { None }
  report(
    json,
    code,
    if json {
      message
    } else {
      "\{code}: \{message}"
    },
    exit,
    status?,
    details={ "key": item.key.0, "library": library },
  )
}

///|
fn hex_digit(byte : Byte) -> Int32? {
  match byte {
    b'0'..<=b'9' => Some(byte.to_int() - b'0'.to_int())
    b'a'..<=b'f' => Some(byte.to_int() - b'a'.to_int() + 10)
    b'A'..<=b'F' => Some(byte.to_int() - b'A'.to_int() + 10)
    _ => None
  }
}

///|
fn path_has_controls(path : String) -> Bool {
  path
  .iter()
  .any(c => c.to_int() < 32 || (c.to_int() >= 127 && c.to_int() <= 159))
}

///|
fn decode_attachment_path(url : String) -> String raise AttachmentFileError {
  guard url.strip_prefix("file://") is Some(encoded) else {
    raise AttachmentFileError(InvalidFileUrl)
  }
  let bytes = @utf8.encode(encoded.to_owned())
  let decoded : Array[Byte] = []
  for i = 0; i < bytes.length(); {
    if bytes[i] == b'%' {
      guard bytes.get(i + 1) is Some(high) &&
        bytes.get(i + 2) is Some(low) &&
        hex_digit(high) is Some(high) &&
        hex_digit(low) is Some(low) else {
        raise AttachmentFileError(InvalidFileUrl)
      }
      let byte = (high * 16 + low).to_byte()
      guard byte != b'/' && byte != b'\\' else {
        raise AttachmentFileError(InvalidFileUrl)
      }
      decoded.push(byte)
      continue i + 3
    }
    decoded.push(bytes[i])
    continue i + 1
  }
  let path = @utf8.decode(Bytes::from_array(decoded[:])) catch {
    _ => raise AttachmentFileError(InvalidFileUrl)
  }
  guard path.has_prefix("/") &&
    !path.has_prefix("//") &&
    !path_has_controls(path) &&
    !path[:].split("/").any(part => part == "." || part == "..") else {
    raise AttachmentFileError(InvalidFileUrl)
  }
  if @directories.platform() is Windows {
    windows_attachment_path(path)
  } else {
    path
  }
}

///|
fn windows_attachment_path(path : String) -> String raise AttachmentFileError {
  guard path.length() > 4 &&
    path[1] is ('a'..<='z' | 'A'..<='Z') &&
    path[2] == ':' &&
    path[3] == '/' else {
    raise AttachmentFileError(InvalidFileUrl)
  }
  for part in path[4:].split("/") {
    guard !part.is_empty() &&
      !part.has_suffix(".") &&
      !part.has_suffix(" ") &&
      !part
      .iter()
      .any(c => c is (':' | '\\' | '<' | '>' | '"' | '|' | '?' | '*')) else {
      raise AttachmentFileError(InvalidFileUrl)
    }
    let base = part.split(".").next().unwrap().trim_end(chars=" ").to_upper()
    guard !(base
      is ("CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$" | "CLOCK$")) &&
      !((base.has_prefix("COM") || base.has_prefix("LPT")) &&
      base.length() == 4 &&
      base[3] is ('0'..<='9' | '¹' | '²' | '³')) else {
      raise AttachmentFileError(InvalidFileUrl)
    }
  }
  path[1:].to_owned().replace_all(old="/", new="\\")
}

///|
#borrow(path)
extern "c" fn probe_attachment(path : Bytes, pdf : Bool) -> Bytes = "zotctl_probe_attachment"

///|
async fn readable_attachment(
  item : @sdk.Item,
  attachments : @sdk.Attachments,
  pdf~ : Bool = false,
) -> String {
  match attachment_mode(item) {
    LinkedUrl => raise AttachmentFileError(ExternalLink)
    ImportedFile | ImportedUrl | LinkedFile => ()
    Unsupported => raise AttachmentFileError(UnsupportedAttachment)
  }
  if pdf &&
    !(item.raw is { "data": { "contentType": "application/pdf", .. }, .. }) {
    raise AttachmentFileError(NotPdf)
  }
  let location = attachments.file_url(item.key)
  let decoded = decode_attachment_path(location.url)
  if pdf && !decoded[:].to_lower().has_suffix(".pdf") {
    raise AttachmentFileError(NotPdf)
  }
  vetted_attachment_path(decoded, pdf~)
}

///|
fn vetted_attachment_path(
  path : String,
  pdf~ : Bool = false,
) -> String raise AttachmentFileError {
  let packet = probe_attachment(@utf8.encode(path), pdf)
  match packet.get(0) {
    Some(b'\x00') => {
      let path = @utf8.decode(packet[1:].to_owned()) catch {
        _ => raise AttachmentFileError(UnsafePath)
      }
      guard !path.is_empty() && !path_has_controls(path) else {
        raise AttachmentFileError(UnsafePath)
      }
      path
    }
    Some(b'\x01') => raise AttachmentFileError(FileMissing)
    Some(b'\x02') => raise AttachmentFileError(FileNotRegular)
    Some(b'\x03') => raise AttachmentFileError(FileDenied)
    Some(b'\x04') => raise AttachmentFileError(UnsafePath)
    Some(b'\x06') => raise AttachmentFileError(NotPdf)
    _ => raise AttachmentFileError(FileIoError)
  }
}

///|
async fn run_attachment_path(
  item : @sdk.Item,
  attachments : @sdk.Attachments,
  library : String,
  json : Bool,
) -> Unit {
  let path = readable_attachment(item, attachments) catch {
    @sdk.ClientError(f) => return report_failure(json, f, library~)
    AttachmentFileError(error) =>
      return report_attachment_file(json, error, item, library)
    e => raise e
  }
  if !json {
    return @stdio.stdout.text.write(path + "\n")
  }
  let version = item.version.0
  let doc : Json = {
    "data": {
      "key": item.key.0,
      "library": library,
      "version": Json::number(version.to_double(), repr=version.to_string()),
      "path": path,
    },
    "meta": {
      "schema_version": 1,
      "library": library,
      "server_id": item.server_id.0,
    },
  }
  @stdio.stdout.text.write(doc.stringify() + "\n")
}
