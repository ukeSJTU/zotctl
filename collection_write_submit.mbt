///|
/// Result of one collection write. An unknown result does not prove the write
/// failed. The version is an object version, when supplied by the receipt.
///
/// ```mbt check
/// test {
///   let written = (outcome : @zotctl.CollectionWriteOutcome) => {
///     outcome is CollectionSaved(_, _)
///   }
///   ignore(written)
/// }
/// ```
pub enum CollectionWriteOutcome {
  CollectionSaved(CollectionKey, ObjectVersion?)
  NoCollectionChange
  CollectionRejected(Failure)
  CollectionConflict(Failure)
  Unknown(Failure)
}

///|
/// The safe outcome corresponding to one preview entry.
///
/// ```mbt check
/// test {
///   let outcome = (row : @zotctl.CollectionWriteResult) => row.outcome
///   ignore(outcome)
/// }
/// ```
pub struct CollectionWriteResult {
  outcome : CollectionWriteOutcome
  check : CollectionWriteCheck
}

///|
/// A safe receipt in original input order.
///
/// ```mbt check
/// test {
///   let version = (report : @zotctl.CollectionWriteReport) => {
///     report.library_version
///   }
///   ignore(version)
/// }
/// ```
pub struct CollectionWriteReport {
  library_version : LibraryVersion?
  entries : ReadOnlyArray[CollectionWriteResult]
}

///|
/// A bound attempt to execute a prepared collection write. Retain it to query
/// the result if the caller is cancelled after dispatch.
///
/// ```mbt check
/// test {
///   let snapshot = (op : @zotctl.CollectionWriteOperation) => op.report()
///   ignore(snapshot)
/// }
/// ```
struct CollectionWriteOperation {
  plan : CollectionWritePreview
  token : String
  mut running : Bool
  mut result : CollectionWriteReport?
  mut receipt_library : Int64?
}

///|
/// Bind a write attempt to this preview without dispatching anything.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.CollectionWritePreview) => plan.operation()
///   ignore(bind)
/// }
/// ```
pub fn CollectionWritePreview::operation(
  self : CollectionWritePreview,
) -> CollectionWriteOperation {
  {
    plan: self,
    token: creation_token(),
    running: false,
    result: None,
    receipt_library: None,
  }
}

///|
/// Return the latest safe snapshot. `None` means no dispatch or completed
/// result has been observed.
///
/// ```mbt check
/// test {
///   let pending = (op : @zotctl.CollectionWriteOperation) => op.report() is None
///   ignore(pending)
/// }
/// ```
pub fn CollectionWriteOperation::report(
  self : CollectionWriteOperation,
) -> CollectionWriteReport? {
  self.result
}

///|
/// Revalidate and dispatch at most once. The final read and the server save
/// are not atomic. Cancellation does not automatically resend the write.
///
/// ```mbt check
/// test {
///   let send : async (@zotctl.CollectionWriteOperation, @zotctl.Authorization) -> @zotctl.CollectionWriteReport = (
///     op,
///     grant,
///   ) => op.submit(grant~)
///   ignore(send)
/// }
/// ```
pub async fn CollectionWriteOperation::submit(
  self : CollectionWriteOperation,
  grant? : Authorization,
) -> CollectionWriteReport {
  let plan = self.plan
  let client = plan.collections.library.client
  let id = plan.server_id
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation=COLLECTION_WRITE)
  }
  self.running = true
  defer {
    self.running = false
  }
  if !plan.needs_write() {
    ignore(plan.revalidate_collection_write())
    let report = plan.collection_write_report(None, _ => NoCollectionChange)
    self.result = Some(report)
    return report
  }
  guard grant is Some(grant) else {
    raise diagnostic(AuthRequired, operation=COLLECTION_WRITE)
  }
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation=COLLECTION_WRITE)
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation=COLLECTION_WRITE)
  }
  let body = match plan.kind {
    CollectionPost =>
      Json::array(
        plan.entries
        .iter()
        .filter(change => change.collection_change_needed())
        .map(change => change.collection_payload())
        .to_array(),
      )
    CollectionPut(_, _) => plan.entries[0].collection_replacement_payload()
    CollectionPatch(_, explicit_parent) => {
      let row = plan.entries[0]
      if row.before is None && !explicit_parent {
        { "name": row.name }
      } else {
        row.collection_patch_payload()
      }
    }
  }
  let bytes = @utf8.encode(body.stringify())
  self.dispatch_collection_write(grant, bytes)
}

///|
fn CollectionWriteChange::collection_payload(
  collection : CollectionWriteChange,
) -> Json {
  match collection.before {
    None =>
      {
        "name": collection.name,
        "parentCollection": collection_parent_json(collection.parent),
      }
    Some(before) => {
      guard! collection.collection_patch_payload() is Object(data)
      data["key"] = Json::string(before.key.0)
      Json::object(data)
    }
  }
}

///|
async fn CollectionWriteOperation::dispatch_collection_write(
  self : CollectionWriteOperation,
  grant : Authorization,
  bytes : Bytes,
) -> CollectionWriteReport {
  let plan = self.plan
  let client = plan.collections.library.client
  let id = plan.server_id
  let library_path = plan.library.collection_api_path(plan.actual_library)
  let (route, verb) = match plan.kind {
    CollectionPost => ("collections", @http.Post)
    CollectionPut(key, _) => ("collections/\{key.0}", @http.Put)
    CollectionPatch(key, _) => ("collections/\{key.0}", @http.Patch)
  }
  let request : Request = {
    url: "http://\{client.service}/api/\{library_path}/\{route}",
    operation: COLLECTION_WRITE,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": bytes.length().to_string(),
    },
  }
  if verb is Post {
    request.headers["Zotero-Write-Token"] = self.token
  }
  let anchored = plan.library is Group(_) ||
    (plan.actual_library is Some(user) && user > 0L)
  let mut minimum_library_version = if anchored {
    plan.observed_library_version.0
  } else {
    0L
  }
  let report = client.dispatch(request, None, () => {
    with_submission_gate(id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      let observed = plan.revalidate_collection_write()
      if anchored {
        minimum_library_version = minimum_library_version.max(observed.0)
      }
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      self.send_collection_write(
        grant, request, verb, bytes, minimum_library_version,
      )
    })
  })
  self.result = Some(report)
  if @async.is_being_cancelled() {
    @async.pause()
  }
  let resolved = self.check_collection_receipt(report, grant)
  self.result = Some(resolved)
  resolved
}

///|
async fn CollectionWriteOperation::send_collection_write(
  self : CollectionWriteOperation,
  grant : Authorization,
  request : Request,
  verb : @http.RequestMethod,
  bytes : Bytes,
  minimum_library_version : Int64,
) -> CollectionWriteReport? {
  let plan = self.plan
  let client = plan.collections.library.client
  let id = plan.server_id
  let mut status = None
  fn unknown(reason : Reason, status : Int32?) -> CollectionWriteReport {
    let ClientError(failure) = diagnostic(
      reason,
      status?,
      operation=COLLECTION_WRITE,
    )
    let report = plan.collection_write_report(None, _ => Unknown(failure))
    self.result = Some(report)
    report
  }
  @async.with_timeout(client.timeout, () => {
    let wire = if verb is Post {
      (client.open_creation)(client.service, request)
    } else {
      open_submission(client.service, request, verb)
    }
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    if @async.is_being_cancelled() {
      @async.pause()
    }
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=COLLECTION_WRITE)
    }
    if !grant.remember {
      grant.used.val = true
    }
    mark_submission_dispatched(id)
    ignore(unknown(Connection, None))
    (wire.start)()
    (wire.write)(bytes)
    let reply = (wire.response)()
    status = Some(reply.status)
    let source = reply.headers.get("Zotero-Server-ID")
    let result = if source is Some(actual) && actual != id.0 {
      unknown(InstanceChanged, status)
    } else if plan.kind is (CollectionPut(key, _) | CollectionPatch(key, _)) &&
      reply.status == 204 &&
      source == Some(id.0) {
      let version = collection_version(reply, COLLECTION_WRITE) catch {
        _ => 0L
      }
      let original_version = plan.entries[0].before
        .map(row => row.version.0)
        .unwrap_or(0L)
      if version > 0L &&
        version >= original_version &&
        version >= minimum_library_version {
        plan.collection_write_report(Some(LibraryVersion(version)), _ => {
          CollectionSaved(key, None)
        })
      } else {
        unknown(InvalidResponse, status)
      }
    } else if verb is Post && reply.status == 200 && source == Some(id.0) {
      let invalid = unknown(InvalidResponse, status)
      let full = { ..reply, body: (wire.read)(), }
      self.decode_collection_write(full, grant, minimum_library_version) catch {
        _ => invalid
      }
    } else {
      let delay = client.record_cooldown(reply)
      let reason : Reason = match reply.status {
        401 => AuthRequired
        403 => ReadOnly
        404 => NotFound
        412 if !(verb is Post) => VersionConflict
        200..<300 => InvalidResponse
        _ => HttpError
      }
      let ClientError(failure) = diagnostic(
        reason,
        status?,
        delay?,
        operation=COLLECTION_WRITE,
      )
      plan.collection_write_report(None, _ => {
        if source == Some(id.0) &&
          reason is (AuthRequired | ReadOnly | NotFound) {
          CollectionRejected(failure)
        } else if source == Some(id.0) && reason is VersionConflict {
          CollectionConflict(failure)
        } else {
          Unknown(failure)
        }
      })
    }
    Some(result)
  }) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      if e is ClientError(_) {
        raise e
      }
      if self.result is None {
        raise diagnostic(
          transport_reason(e),
          status?,
          operation=COLLECTION_WRITE,
        )
      }
      Some(unknown(transport_reason(e), status))
    }
  }
}

///|
fn CollectionWritePreview::collection_write_report(
  self : CollectionWritePreview,
  version : LibraryVersion?,
  outcome : (Int32) -> CollectionWriteOutcome,
) -> CollectionWriteReport {
  let mut index = 0
  let entries = self.entries
    .iter()
    .map(change => {
      let result = if change.collection_change_needed() {
        let status = outcome(index)
        index += 1
        status
      } else {
        NoCollectionChange
      }
      { outcome: result, check: NoCollectionCheck, }
    })
    .to_array()
  { library_version: version, entries: ReadOnlyArray::from_array(entries), }
}

///|
fn CollectionWriteOperation::decode_collection_write(
  self : CollectionWriteOperation,
  reply : Reply,
  grant : Authorization,
  minimum_library_version : Int64,
) -> CollectionWriteReport raise ClientError {
  let plan = self.plan
  let invalid = diagnostic(
    InvalidResponse,
    status=200,
    operation=COLLECTION_WRITE,
  )
  let ClientError(failure) = invalid
  let version = collection_version(reply, COLLECTION_WRITE)
  guard version > 0L &&
    version >= minimum_library_version &&
    collection_json(reply, COLLECTION_WRITE)
    is {
      "successful": Object(successful),
      "success": Object(success),
      "unchanged": Object(unchanged),
      "failed": Object(failed),
      ..
    } else {
    raise invalid
  }
  let send = plan.entries
    .iter()
    .filter(change => change.collection_change_needed())
    .to_array()
  let aliases : Set[Int32] = Set([])
  for fields in [successful, success, unchanged, failed] {
    for key in fields.keys() {
      if decimal(key) is Some(index) && key != index.to_string() {
        aliases.insert(index)
      }
    }
  }
  let owners : Map[String, Int32] = Map([])
  let disputed : Set[String] = Set([])
  fn record_owner(key : String, index : Int32) -> Unit {
    match owners.get(key) {
      Some(previous) if previous != index => disputed.insert(key)
      Some(_) => ()
      None => owners[key] = index
    }
  }
  for position, claim in successful {
    if decimal(position) is Some(index) &&
      index < send.length() &&
      claim is { "key": String(key), .. } {
      record_owner(key, index)
    }
  }
  for position, claim in success {
    if decimal(position) is Some(index) &&
      index < send.length() &&
      claim is String(key) {
      record_owner(key, index)
    }
  }
  let libraries : Set[Int64] = Set([])
  let report = plan.collection_write_report(Some(LibraryVersion(version)), index => {
    let i = index.to_string()
    let change = send[index]
    if unchanged.contains(i) || aliases.contains(index) {
      return Unknown(failure)
    }
    if failed.get(i) is Some(error) {
      guard !successful.contains(i) &&
        !success.contains(i) &&
        error is { "key": String(key), "code": code, "message": String(_), .. } &&
        key == change.before.map(row => row.key.0).unwrap_or("") else {
        return Unknown(failure)
      }
      let value = nonnegative(code) catch { _ => return Unknown(failure) }
      guard value >= 400L && value <= 599L else { return Unknown(failure) }
      let status = value.to_int()
      let reason : Reason = match status {
        404 => NotFound
        412 => VersionConflict
        401 => AuthRequired
        403 => ReadOnly
        _ => HttpError
      }
      let ClientError(rejected) = diagnostic(
        reason,
        status~,
        operation=COLLECTION_WRITE,
      )
      return match status {
        412 => CollectionConflict(rejected)
        401 | 403 | 404 => CollectionRejected(rejected)
        _ => Unknown(rejected)
      }
    }
    guard successful.get(i) is Some(raw) &&
      success.get(i) is Some(String(key)) &&
      !disputed.contains(key) else {
      return Unknown(failure)
    }
    guard !(raw is { "data": { "itemType": _, .. }, .. }) else {
      return Unknown(failure)
    }
    let record = plan.collections.decode_collection(
      raw,
      plan.server_id,
      COLLECTION_WRITE,
    ) catch {
      _ => return Unknown(failure)
    }
    guard key == record.key.0 &&
      record.version.0 > 0L &&
      record.version.0 <= version &&
      record.name == change.name &&
      (match change.before {
        None => true
        Some(before) =>
          key == before.key.0 && record.version.0 > before.version.0
      }) &&
      record.parent.map(k => k.0) == change.parent.map(k => k.0) &&
      is_not_write_secret(key, grant, self.token) &&
      (
        plan.actual_library is None ||
        plan.actual_library == Some(record.library_id)
      ) else {
      return Unknown(failure)
    }
    libraries.insert(record.library_id)
    CollectionSaved(record.key, Some(record.version))
  })
  if libraries.length() > 1 {
    let entries = report.entries
      .iter()
      .map(row => {
        if row.outcome is CollectionSaved(_, _) {
          { ..row, outcome: Unknown(failure), }
        } else {
          row
        }
      })
      .to_array()
    { ..report, entries: ReadOnlyArray::from_array(entries), }
  } else {
    self.receipt_library = libraries.iter().next()
    report
  }
}

///|
fn CollectionWriteChange::collection_patch_payload(
  self : CollectionWriteChange,
) -> Json {
  guard self.before is Some(before) else {
    return self.collection_replacement_payload()
  }
  let data : Map[String, Json] = {
    "version": Json::number(
      before.version.0.to_double(),
      repr=before.version.0.to_string(),
    ),
  }
  if before.name != self.name {
    data["name"] = Json::string(self.name)
  }
  if collection_parent_json(before.parent) !=
    collection_parent_json(self.parent) {
    data["parentCollection"] = collection_parent_json(self.parent)
  }
  Json::object(data)
}

///|
fn CollectionWriteChange::collection_replacement_payload(
  self : CollectionWriteChange,
) -> Json {
  let data : Map[String, Json] = {
    "name": Json::string(self.name),
    "parentCollection": collection_parent_json(self.parent),
  }
  if self.before is Some(before) {
    data["version"] = Json::number(
      before.version.0.to_double(),
      repr=before.version.0.to_string(),
    )
  }
  Json::object(data)
}

///|
fn collection_parent_json(parent : CollectionKey?) -> Json {
  match parent {
    Some(key) => Json::string(key.0)
    None => Json::boolean(false)
  }
}
