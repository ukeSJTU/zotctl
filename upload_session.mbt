///|
const ATTACHMENT_UPLOAD = "attachments.upload"

///|
/// A condition on Zotero's saved synced hash, not on the file on disk.
/// `New` can overwrite a file with no saved synced hash. `Replace` must
/// provide the old 32-character lowercase MD5.
///
/// ```mbt check
/// test {
///   let condition : @zotctl.UploadCondition = New
///   assert_true(condition is New)
/// }
/// ```
pub(all) enum UploadCondition {
  New
  Replace(String)
}

///|
/// A process-local upload intent. The supplied immutable byte snapshot is
/// held in memory; single `Bytes` and available memory on Native limit file
/// size in addition to the protocol's strict limit of less than 4 GiB.
///
/// ```mbt check
/// test {
///   let key = (session : @zotctl.UploadSession) => session.key
///   ignore(key)
/// }
/// ```
pub struct UploadSession {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  priv target : Library
  priv library_record_id : String
  priv mode : String
  priv bytes : Bytes
  priv md5 : String
  priv filename : String
  priv mtime : Int64
  priv condition : UploadCondition
  priv progress : UploadProgress
}

///|
/// Prepare an upload for the original client, library and attachment. No write
/// is made and the SDK does not read the local file system.
///
/// ```mbt check
/// test {
///   let prepare : async () -> @zotctl.UploadSession = () => {
///     let attachments = @zotctl.Client::new().personal_library().attachments()
///     attachments.upload(
///       @zotctl.ItemKey::parse("ABCD2345"),
///       b"example",
///       "example.txt",
///       0L,
///       New,
///     )
///   }
///   ignore(prepare)
/// }
/// ```
pub async fn Attachments::upload(
  self : Attachments,
  key : ItemKey,
  bytes : Bytes,
  filename : String,
  mtime : Int64,
  condition : UploadCondition,
) -> UploadSession {
  guard (Some(attachment_filename(filename)) catch { _ => None }) is Some(_) else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPLOAD)
  }
  guard mtime == 0L || mtime is (10_000_000_000L..<=9_007_199_254_740_991L) else {
    raise diagnostic(InputError, operation=ATTACHMENT_UPLOAD)
  }
  if condition is Replace(hash) && !valid_upload_md5(hash) {
    raise diagnostic(InputError, operation=ATTACHMENT_UPLOAD)
  }
  let info = self.library.client.attachment_write_server()
  let (item, mode) = self.library.upload_record(key)
  {
    server_id: info.server_id,
    library: self.library.target_id(),
    key,
    target: self.library,
    library_record_id: item.record_library_id(),
    mode,
    bytes,
    md5: @hex.encode(@md5.sum(bytes[:])[:]),
    filename,
    mtime,
    condition,
    progress: {
      running: false,
      latest: None,
      pending_key: None,
      application_started: None,
    },
  }
}

///|
fn valid_upload_md5(hash : String) -> Bool {
  hash.length() == 32 && hash.iter().all(c => c is ('0'..<='9' | 'a'..<='f'))
}

///|
async fn Library::upload_record(
  self : Library,
  key : ItemKey,
) -> (Item, String) {
  let operation = ATTACHMENT_UPLOAD
  guard self
    .items()
    .read_detail(
      key,
      None,
      operation,
      require_instance_on_success=true,
      require_instance_on_not_found=true,
    )
    is Modified(item) else {
    raise diagnostic(InvalidResponse, operation~, status=304)
  }
  guard item.data is Attachment else {
    raise diagnostic(InputError, operation~, status=200)
  }
  guard item.raw is { "data": Object(fields), .. } &&
    fields.get("deleted") is (None | Some(False | True)) &&
    fields.get("linkMode") is Some(String(mode)) else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  guard fields.get("deleted") is (None | Some(False)) &&
    mode is ("imported_file" | "imported_url") else {
    raise diagnostic(InputError, operation~, status=200)
  }
  (item, mode)
}
