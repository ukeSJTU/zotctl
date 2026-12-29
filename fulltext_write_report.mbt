///|
fn FulltextWritePreview::decode_fulltext_write(
  self : FulltextWritePreview,
  body : Bytes,
  send : Array[Int32],
  outcomes : Array[FulltextWriteOutcome?],
) -> Bool {
  let doc = parse_fulltext_json(body) catch { _ => return false }
  guard doc
    is {
      "successful": Object(successful),
      "unchanged": Object(unchanged),
      "failed": Object(failed),
      ..
    } &&
    doc is Object(fields) else {
    return false
  }
  let has_compatibility = fields.contains("success")
  let compatibility = match fields.get("success") {
    None => Map([])
    Some(Object(entries)) => entries
    _ => return false
  }
  for partition in [successful, unchanged, failed, compatibility] {
    guard has_valid_batch_indices(partition, send.length()) else {
      return false
    }
  }
  for index, original in send {
    let pos = index.to_string()
    let key = self.rows[original].update.key.0
    let compatible = compatibility.get(pos)
    let outcome = match
      (successful.get(pos), unchanged.get(pos), failed.get(pos)) {
      (Some({ "key": String(actual), .. }), None, None) if actual == key &&
        (!has_compatibility || compatible == Some(Json::string(key))) =>
        Some(Written)
      (None, Some(String(actual)), None) if actual == key && compatible is None =>
        Some(Unchanged)
      (None, None, Some(error)) if compatible is None =>
        fulltext_write_item_error(error, key)
      _ => None
    }
    if outcome is Some(_) {
      outcomes[original] = outcome
    }
  }
  true
}

///|
fn fulltext_write_item_error(
  error : Json,
  key : String,
) -> FulltextWriteOutcome? {
  guard error is { "key": String(actual), "code": code, .. } &&
    actual == key &&
    error is Object(fields) &&
    fields.get("message") is (None | Some(String(_))) &&
    decimal(code.stringify()) is Some(status) &&
    status is (400..<600) else {
    return None
  }
  let failure = fulltext_http_failure(status, None)
  Some(
    match status {
      412 => VersionConflict(failure)
      400 | 500..<600 => Unknown(failure)
      _ => Rejected(failure)
    },
  )
}

///|
priv struct FulltextHttpReceipt {
  outcome : FulltextWriteOutcome
  version : LibraryVersion?
  recover : Bool
}

///|
fn Reply::classify_fulltext_write(
  self : Reply,
  id : ServerId,
  batch : Bool,
  delay : BigInt?,
) -> FulltextHttpReceipt {
  let identity = self.headers.get("Zotero-Server-ID")
  let status = self.status
  let matches = identity == Some(id.0)
  let recover = if identity is None { status != 412 } else { matches }
  let outcome : FulltextWriteOutcome = if identity is Some(actual) && !matches {
    let reason = if valid_record_instance(actual) {
      InstanceChanged
    } else {
      InvalidResponse
    }
    let ClientError(failure) = diagnostic(
      reason,
      status~,
      operation=FULLTEXT_WRITE,
    )
    Unknown(failure)
  } else if batch && status == 412 && matches {
    VersionConflict(fulltext_http_failure(status, None))
  } else if status is (400 | 401 | 403 | 404 | 429) ||
    (batch && status is (413 | 428)) {
    Rejected(fulltext_http_failure(status, delay))
  } else if status is (500..<600) {
    Unknown(fulltext_http_failure(status, delay))
  } else {
    let ClientError(failure) = diagnostic(
      InvalidResponse,
      status~,
      delay?,
      operation=FULLTEXT_WRITE,
    )
    Unknown(failure)
  }
  let version = if matches && status == (if batch { 200 } else { 204 }) {
    upload_library_version(self).filter(v => v.0 <= MAX_SAFE_FULLTEXT_INTEGER)
  } else {
    None
  }
  { outcome, version, recover, }
}

///|
fn fulltext_http_failure(status : Int32, delay : BigInt?) -> Failure {
  let reason = match status {
    401 => AuthRequired
    403 => ReadOnly
    404 => NotFound
    _ => HttpError
  }
  let ClientError(failure) = diagnostic(
    reason,
    status~,
    delay?,
    operation=FULLTEXT_WRITE,
  )
  failure
}
