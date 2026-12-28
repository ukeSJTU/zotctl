///|
/// Evidence for a possibly dispatched note. Neither set of keys proves success.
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
fn reportable_key(key : String, grant : Authorization, token : String) -> Bool {
  key != grant.key && key != token
}

///|
fn decode_creation(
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
  guard reply.status == 200 &&
    reply.headers.get("Zotero-Server-ID") == Some(plan.server_id.0) else {
    return uncertain(plan, invalid)
  }
  let doc = @json.parse(
    @utf8.decode(reply.body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    _ => return uncertain(plan, invalid)
  }
  let keys : Array[ItemKey] = []
  fn remember(value : String) -> Unit {
    if !reportable_key(value, grant, token) ||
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
  guard reply.headers.get("Last-Modified-Version") is Some(v) &&
    digits(v) &&
    (@string.parse_int64(v, radix=10) catch { _ => -1L }) >= 0L &&
    doc
    is {
      "successful": Object(objects),
      "success": Object(ids),
      "failed": Object(errors),
      "unchanged": Object(same),
      ..
    } &&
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
    return Failed(n)
  }
  guard errors.is_empty() &&
    objects.length() == 1 &&
    ids.length() == 1 &&
    objects.get("0") is Some(obj) &&
    ids.get("0") is Some(String(key)) &&
    reportable_key(key, grant, token) else {
    return uncertain(plan, invalid, keys~)
  }
  let item = decode_item(obj, plan.server_id) catch {
    _ => return uncertain(plan, invalid, keys~)
  }
  guard item.key.0 == key && matches_note(item, plan.parent) else {
    return uncertain(plan, invalid, keys~)
  }
  Created(item.key, item.version)
}

///|
fn CreateOperation::classify(
  self : CreateOperation,
  plan : CreatePreview,
  grant : Authorization,
  reply : Reply,
) -> Unit raise ClientError {
  let status = reply.status
  let operation = "items.create"
  if reply.headers.get("Zotero-Server-ID") is Some(id) &&
    !id.trim().is_empty() &&
    id != plan.server_id.0 {
    let ClientError(f) = diagnostic(InstanceChanged, status~, operation~)
    self.result = Some(uncertain(plan, f))
    return
  }
  let delay = self.items.0.record_cooldown(reply)
  if status is (400..<500 | 501) && status != 412 {
    let reason : Reason = match status {
      401 => AuthRequired
      403 => ReadOnly
      501 => UnsupportedVersion
      _ => HttpError
    }
    let error = diagnostic(reason, operation~, status~, delay?)
    let ClientError(f) = error
    self.result = Some(Rejected(f))
    raise error
  }
  if status == 200 {
    self.result = Some(decode_creation(plan, grant, self.token, reply))
  } else {
    let reason : Reason = if status is (200..<300) {
      InvalidResponse
    } else {
      HttpError
    }
    let ClientError(f) = diagnostic(reason, operation~, status~, delay?)
    self.result = Some(uncertain(plan, f))
  }
}
