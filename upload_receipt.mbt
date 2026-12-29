///|
fn UploadSession::application_receipt(
  self : UploadSession,
  reply : Reply,
  grant : Authorization,
) -> String? {
  if self.receipt_failure(reply, Prepared, 200) {
    return None
  }
  let doc = parse_creation_report(reply.body) catch { _ => Json::null() }
  if doc is Object(fields) &&
    fields.length() == 1 &&
    fields.get("exists") is Some(Number(_, ..) as flag) &&
    flag.stringify() == "1" {
    ignore(self.mark(ApplicationConfirmed, Exists))
    return None
  }
  if doc is Object(fields) &&
    fields.length() == 5 &&
    doc
    is {
      "url": String(url),
      "uploadKey": String(key),
      "contentType": String(content_type),
      "prefix": "",
      "suffix": "",
      ..
    } &&
    key.length() == 32 &&
    valid_grant_key(key) &&
    key != grant.key &&
    url == self.upload_url(key) &&
    (Some(attachment_content_type(content_type)) catch { _ => None }) is Some(_) {
    return Some(key)
  }
  ignore(
    self.mark(
      Prepared,
      Unknown(upload_failure(InvalidResponse, status=200), NotChecked),
    ),
  )
  None
}

///|
fn UploadSession::receipt_failure(
  self : UploadSession,
  reply : Reply,
  phase : UploadPhase,
  success : Int32,
) -> Bool {
  let instance = reply.headers.get("Zotero-Server-ID")
  let status = reply.status
  if status == success && instance == Some(self.server_id.0) {
    return false
  }
  let unverified_transfer = phase is ApplicationConfirmed &&
    instance != Some(self.server_id.0)
  let reason = match instance {
    Some(id) if valid_record_instance(id) && id != self.server_id.0 =>
      InstanceChanged
    _ if unverified_transfer => InvalidResponse
    _ =>
      match status {
        401 => AuthRequired
        400..<600 => HttpError
        _ => InvalidResponse
      }
  }
  let delay = if unverified_transfer {
    None
  } else {
    self.target.client.record_cooldown(reply)
  }
  let failure = upload_failure(reason, status~, delay?)
  ignore(
    self.mark(
      phase,
      if status is (400..<500) && !unverified_transfer {
        Rejected(failure)
      } else {
        Unknown(failure, NotChecked)
      },
    ),
  )
  true
}

///|
fn upload_library_version(reply : Reply) -> LibraryVersion? {
  guard reply.headers.get("Last-Modified-Version") is Some(value) &&
    digits(value) else {
    return None
  }
  Some(LibraryVersion(@string.parse_int64(value, radix=10))) catch {
    _ => None
  }
}
