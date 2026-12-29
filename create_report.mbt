///|
/// Evidence for a possibly dispatched item, tied to the requested library.
/// Response keys are hints, even if a receipt identified another library.
/// Candidates come from a read-only check of the requested library only.
/// Neither set of keys proves success.
pub struct UnconfirmedCreate {
  server_id : ServerId
  library : LibraryId
  index : Int32
  parent : ItemKey?
  parent_version : ObjectVersion?
  failure : Failure
  response_keys : Array[ItemKey]
  candidates : Array[ItemKey]
  checked_complete : Bool
}

///|
fn uncertain(
  plan : CreatePreview,
  failure : Failure,
  keys~ : Array[ItemKey] = [],
) -> CreateOutcome {
  Unknown({
    server_id: plan.server_id,
    library: plan.library,
    index: 0,
    parent: plan.parent,
    parent_version: plan.parent_version,
    failure,
    response_keys: keys,
    candidates: [],
    checked_complete: false,
  })
}

///|
fn matches_note(item : Item, parent : ItemKey?) -> Bool {
  guard item.data is Note &&
    item.raw is { "data": Object(fields), .. } &&
    fields.get("note") is Some(String(_)) &&
    fields.get("deleted") is (None | Some(False)) else {
    return false
  }
  match parent {
    None => !fields.contains("parentItem")
    Some(key) =>
      item.key.0 != key.0 &&
      fields.get("parentItem") == Some(Json::string(key.0))
  }
}

///|
fn is_not_write_secret(
  value : String,
  grant : Authorization,
  token : String,
) -> Bool {
  value != grant.key && value != token
}

///|
fn parse_creation_report(body : Bytes) -> Json raise {
  @json.parse(
    @utf8.decode(body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  )
}

///|
priv struct CreationReportMaps {
  successful : Map[String, Json]
  success : Map[String, Json]
  failed : Map[String, Json]
  unchanged : Map[String, Json]
}

///|
fn creation_report_maps(doc : Json, reply : Reply) -> CreationReportMaps? {
  guard reply.headers.get("Last-Modified-Version") is Some(v) &&
    digits(v) &&
    (@string.parse_int64(v, radix=10) catch { _ => -1L }) >= 0L &&
    doc
    is {
      "successful": Object(successful),
      "success": Object(success),
      "failed": Object(failed),
      "unchanged": Object(unchanged),
      ..
    } else {
    return None
  }
  Some({ successful, success, failed, unchanged, })
}

///|
fn NewItem::matches_creation_receipt(
  self : NewItem,
  item : Item,
  submitted : Json,
) -> Bool {
  if self.is_bibliography() {
    matches_bibliography(item, submitted)
  } else {
    matches_note(item, self.parent)
  }
}

///|
fn decode_creation(
  draft : NewItem,
  plan : CreatePreview,
  grant : Authorization,
  token : String,
  reply : Reply,
) -> CreateOutcome {
  let ClientError(invalid) = diagnostic(
    InvalidResponse,
    operation="items.create",
    status=reply.status,
  )
  let doc = parse_creation_report(reply.body) catch {
    _ => return uncertain(plan, invalid)
  }
  let keys : Array[ItemKey] = []
  fn remember(value : String) -> Unit {
    if !is_not_write_secret(value, grant, token) ||
      keys.iter().any(k => k.0 == value) {
      return
    }
    let key = ItemKey::parse(value) catch { _ => return }
    keys.push(key)
  }
  if doc is { "successful": { "0": { "key": String(k), .. }, .. }, .. } {
    remember(k)
  }
  if doc is { "success": { "0": String(k), .. }, .. } {
    remember(k)
  }
  guard creation_report_maps(doc, reply)
    is Some(
      { successful: objects, success: ids, failed: errors, unchanged: same, },
    ) &&
    same.is_empty() else {
    return uncertain(plan, invalid, keys~)
  }
  if objects.is_empty() &&
    ids.is_empty() &&
    errors.length() == 1 &&
    errors.get("0")
    is Some({ "key": "", "message": String(_), "code": code, .. }) &&
    decimal(code.stringify()) is Some(n) &&
    n >= 400 &&
    n < 600 {
    return if !draft.is_bibliography() || !bibliography_failure_is_uncertain(n) {
      Failed(n)
    } else {
      uncertain(plan, invalid, keys~)
    }
  }
  guard errors.is_empty() &&
    objects.length() == 1 &&
    ids.length() == 1 &&
    objects.get("0") is Some(obj) &&
    ids.get("0") is Some(String(key)) &&
    is_not_write_secret(key, grant, token) else {
    return uncertain(plan, invalid, keys~)
  }
  let item = decode_item(obj, plan.server_id, library=plan.library) catch {
    _ => return uncertain(plan, invalid, keys~)
  }
  guard item.key.0 == key &&
    item.matches_create_source(plan.actual_library_id) &&
    draft.matches_creation_receipt(item, plan.after) else {
    return uncertain(plan, invalid, keys~)
  }
  Created(item.key, item.version)
}

///|
fn bibliography_failure_is_uncertain(code : Int32) -> Bool {
  code is (400 | 412 | 500..<600)
}

///|
priv enum CreationReplyStatus {
  CreationReport
  RejectedRequest(Failure)
  UnconfirmedRequest(Failure)
}

///|
fn Reply::has_creation_report(self : Reply, id : ServerId) -> Bool {
  self.status == 200 && self.headers.get("Zotero-Server-ID") == Some(id.0)
}

///|
fn Client::classify_creation_reply(
  self : Client,
  id : ServerId,
  reply : Reply,
  operation : String,
) -> CreationReplyStatus {
  let status = reply.status
  if reply.headers.get("Zotero-Server-ID") is Some(actual) &&
    !actual.trim().is_empty() &&
    actual != id.0 {
    let ClientError(f) = diagnostic(InstanceChanged, status~, operation~)
    return UnconfirmedRequest(f)
  }
  let delay = self.record_cooldown(reply)
  if status is (400..<500 | 501) && status != 412 {
    let reason = match status {
      401 => AuthRequired
      403 => ReadOnly
      501 => UnsupportedVersion
      _ => HttpError
    }
    let ClientError(f) = diagnostic(reason, operation~, status~, delay?)
    return RejectedRequest(f)
  }
  if reply.has_creation_report(id) {
    return CreationReport
  }
  let reason = if status is (200..<300) { InvalidResponse } else { HttpError }
  let ClientError(f) = diagnostic(reason, operation~, status~, delay?)
  UnconfirmedRequest(f)
}

///|
fn CreateOperation::classify(
  self : CreateOperation,
  plan : CreatePreview,
  grant : Authorization,
  reply : Reply,
) -> Unit raise ClientError {
  match
    self.items.library.client.classify_creation_reply(
      plan.server_id,
      reply,
      "items.create",
    ) {
    CreationReport =>
      self.result = Some(
        decode_creation(self.draft, plan, grant, self.token, reply),
      )
    UnconfirmedRequest(f) => self.result = Some(uncertain(plan, f))
    RejectedRequest(f) => {
      self.result = Some(Rejected(f))
      raise ClientError(f)
    }
  }
}
