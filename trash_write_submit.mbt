///|
/// Submission evidence for one original selection, including the previewed
/// reason for skipping it when it had no direct change to make. `Updated`
/// confirms the direct flag only. A matching readback cannot turn `Unknown`
/// into success.
///
/// ```mbt check
/// test {
///   let key = (result : @zotctl.TrashWriteResult) => result.entry.key
///   ignore(key)
/// }
/// ```
pub struct TrashWriteResult {
  entry : TrashWriteEntry
  outcome : ItemUpdateOutcome
  check : ItemUpdateCheck
}

///|
/// Snapshot of the attempt, in original selection order.
/// `dispatched` means a POST might have reached the service. `has_batch_results`
/// distinguishes per-item evidence or possible writes from whole-request
/// refusals. `stopped` records a request refusal or why a later batch did not
/// proceed; earlier confirmed outcomes remain available.
///
/// ```mbt check
/// test {
///   let size = (report : @zotctl.TrashWriteReport) => report.entries.length()
///   ignore(size)
/// }
/// ```
pub struct TrashWriteReport {
  server_id : ServerId
  library : LibraryId
  dispatched : Bool
  has_batch_results : Bool
  stopped : Failure?
  entries : ReadOnlyArray[TrashWriteResult]
}

///|
/// One-shot operation bound to the preview's observations.
///
/// ```mbt check
/// test {
///   let bind : (@zotctl.TrashWritePreview) -> @zotctl.TrashWriteOperation = plan => {
///     plan.operation()
///   }
///   ignore(bind)
/// }
/// ```
struct TrashWriteOperation {
  plan : TrashWritePreview
  mut started : Bool
  mut dispatched : Bool
  mut has_batch_results : Bool
  mut stopped : Failure?
  mut library_version : Int64
  grant_keys : Set[String]
  expected : Map[String, Item]
  outcomes : Array[ItemUpdateOutcome]
  checks : Array[ItemUpdateCheck]
}

///|
/// Bind a one-shot attempt without reading, writing or asking for permission.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.TrashWritePreview) => plan.operation()
///   ignore(bind)
/// }
/// ```
pub fn TrashWritePreview::operation(
  self : TrashWritePreview,
) -> TrashWriteOperation {
  {
    plan: self,
    started: false,
    dispatched: false,
    has_batch_results: false,
    stopped: None,
    library_version: self.library_version.0,
    grant_keys: Set([]),
    expected: self.snapshots.copy(),
    outcomes: self.entries
    .iter()
    .map(_ => ItemUpdateOutcome::NotAttempted)
    .to_array(),
    checks: self.entries.iter().map(_ => ItemUpdateCheck::NotChecked).to_array(),
  }
}

///|
/// Read local evidence without contacting Zotero.
///
/// ```mbt check
/// test {
///   let snapshot = (attempt : @zotctl.TrashWriteOperation) => attempt.report()
///   ignore(snapshot)
/// }
/// ```
pub fn TrashWriteOperation::report(
  self : TrashWriteOperation,
) -> TrashWriteReport {
  let entries = []
  for position, entry in self.plan.entries {
    entries.push({
      entry,
      outcome: match self.outcomes[position] {
        Unknown(f) => Unknown(self.trash_safe_failure(f))
        Conflict(f) => Conflict(self.trash_safe_failure(f))
        Rejected(f) => Rejected(self.trash_safe_failure(f))
        Missing(f) => Missing(self.trash_safe_failure(f))
        result => result
      },
      check: match self.checks[position] {
        CheckFailed(f) => CheckFailed(self.trash_safe_failure(f))
        result => result
      },
    })
  }
  {
    server_id: self.plan.server_id,
    library: self.plan.library,
    dispatched: self.dispatched,
    has_batch_results: self.has_batch_results,
    stopped: self.stopped.map(f => self.trash_safe_failure(f)),
    entries: ReadOnlyArray::from_array(entries),
  }
}

///|
/// Display mask for credential collisions, including prior batches and versions
/// first observed in receipts or readback. Apply this mask when showing reports.
///
/// ```mbt check
/// test {
///   let mask = (attempt : @zotctl.TrashWriteOperation) => {
///     attempt.report_redactions()
///   }
///   ignore(mask)
/// }
/// ```
pub fn TrashWriteOperation::report_redactions(
  self : TrashWriteOperation,
) -> ItemUpdateRedactions? {
  let plan = self.plan
  let hits_server = self.trash_grant_collision(plan.server_id.0)
  let label = match plan.library {
    Personal => "personal"
    Group(group) => "group:\{group.0}"
  }
  let hits_library = self.trash_grant_collision(label)
  let entries = []
  for position, entry in plan.entries {
    let check_collision = match self.checks[position] {
      Current(version, _, _) =>
        self.trash_grant_collision(version.0.to_string())
      _ => false
    }
    if self.trash_grant_collision(entry.key.0) ||
      self.trash_grant_collision(entry.item_type) ||
      (entry.parent_key is Some(parent) && self.trash_grant_collision(parent.0)) ||
      self.trash_grant_collision(entry.original_version.0.to_string()) ||
      self.trash_grant_collision(
        self.expected[entry.key.0].version.0.to_string(),
      ) ||
      check_collision {
      entries.push(entry.index)
    }
  }
  if hits_server || hits_library || !entries.is_empty() {
    Some({
      server_id: hits_server,
      library: hits_library,
      entry_indices: ReadOnlyArray::from_array(entries),
    })
  } else {
    None
  }
}

///|
/// Revalidate and submit once, with at most 50 changes per batch. No-ops are
/// revalidated without authorization. If no usable grant was supplied, only
/// the explicit `authorize` callback can acquire one. A remembered grant can
/// serve multiple batches. Requests are never replayed after dispatch.
/// The final read and server write are not atomic.
///
/// ```mbt check
/// test {
///   let submit = async fn(attempt : @zotctl.TrashWriteOperation) {
///     attempt.submit()
///   }
///   ignore(submit)
/// }
/// ```
pub async fn TrashWriteOperation::submit(
  self : TrashWriteOperation,
  grant? : Authorization,
  authorize? : async () -> Authorization,
) -> TrashWriteReport {
  guard !self.started else {
    raise diagnostic(InputError, operation=TRASH_WRITE)
  }
  self.started = true
  let pending = []
  for position, row in self.plan.entries {
    if row.disposition is ChangeDirectFlag {
      pending.push(position)
    }
  }
  if grant is Some(grant) {
    self.grant_keys.insert(grant.key)
  }
  if pending.is_empty() {
    self.confirm_trash_snapshots() catch {
      ClientError(f) => raise ClientError(self.trash_safe_failure(f))
      e => raise e
    }
    self.mark_trash_skips()
    return self.report()
  }
  let mut available = grant
  for start = 0; start < pending.length(); start = start + 50 {
    let batch = pending[start:(start + 50).min(pending.length())].to_owned()
    self.invalidate_trash_skips()
    try {
      let grant = match available {
        Some(grant) if !grant.used.val => grant
        _ => {
          self.confirm_trash_snapshots()
          guard authorize is Some(acquire) else {
            raise diagnostic(AuthRequired, operation=TRASH_WRITE)
          }
          let grant = self
            .trash_write_client()
            .with_private_authorization_cooldown(acquire)
          self.grant_keys.insert(grant.key)
          available = Some(grant)
          grant
        }
      }
      self.submit_trash_batch(batch, grant)
    } catch {
      ClientError(f) if self.dispatched => {
        self.stopped = Some(f)
        break
      }
      ClientError(f) => raise ClientError(self.trash_safe_failure(f))
      e => raise e
    }
    if @async.is_being_cancelled() {
      @async.pause()
    }
    if self.stopped is Some(_) ||
      !batch.iter().all(position => self.outcomes[position] is Updated(_)) {
      if self.stopped is None ||
        (self.stopped is Some(f) && f.reason is LibraryMismatch) {
        self.check_trash_batch(batch)
      }
      break
    }
  }
  self.report()
}

///|
fn TrashWriteOperation::mark_trash_skips(self : TrashWriteOperation) -> Unit {
  for position, row in self.plan.entries {
    if !(row.disposition is ChangeDirectFlag) {
      self.outcomes[position] = Unchanged
    }
  }
}

///|
fn TrashWriteOperation::invalidate_trash_skips(
  self : TrashWriteOperation,
) -> Unit {
  for position, row in self.plan.entries {
    if !(row.disposition is ChangeDirectFlag) {
      self.outcomes[position] = NotAttempted
    }
  }
}

///|
async fn TrashWriteOperation::submit_trash_batch(
  self : TrashWriteOperation,
  pending : Array[Int32],
  grant : Authorization,
) -> Unit {
  let plan = self.plan
  let id = plan.server_id
  let client = self.trash_write_client()
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation=TRASH_WRITE)
  }
  let path = plan.library.collection_api_path(plan.actual_library)
  guard self.report_redactions() is None && !self.trash_grant_collision(path) else {
    raise diagnostic(
      InputError,
      operation="items.trash_write.credential_collision",
    )
  }
  let bytes = @utf8.encode(
    Json::array(
      pending.map(position => {
        let row = plan.entries[position]
        let version = row.original_version.0
        {
          "key": row.key.0,
          "version": Json::number(version.to_double(), repr=version.to_string()),
          "deleted": row.will_be_deleted,
        }
      }),
    ).stringify(),
  )
  let request : Request = {
    url: client.url + path + "/items",
    operation: TRASH_WRITE,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": bytes.length().to_string(),
      "If-Unmodified-Since-Version": self.library_version.to_string(),
    },
  }
  ignore(
    client.dispatch(request, None, () => {
      with_submission_gate(id, gate => {
        gate.lock.acquire()
        let revision = gate.revision
        gate.lock.release()
        self.confirm_trash_snapshots()
        gate.lock.acquire()
        defer gate.lock.release()
        if gate.revision != revision || client.remaining() > 0 {
          return None
        }
        self.mark_trash_skips()
        self.send_trash_batch(request, bytes, pending, grant)
      })
    }),
  )
}

///|
fn TrashWriteOperation::trash_safe_failure(
  self : TrashWriteOperation,
  failure : Failure,
) -> Failure {
  {
    ..failure,
    item_key: failure.item_key.filter(key => !self.trash_grant_collision(key.0)),
    http_status: failure.http_status.filter(status => {
      !self.trash_grant_collision(status.to_string())
    }),
    retry_after_seconds: failure.retry_after_seconds.filter(seconds => {
      !self.trash_grant_collision(seconds.to_string())
    }),
  }
}

///|
async fn TrashWriteOperation::send_trash_batch(
  self : TrashWriteOperation,
  request : Request,
  bytes : Bytes,
  pending : Array[Int32],
  grant : Authorization,
) -> Unit? {
  let client = self.trash_write_client()
  let mut started = false
  let mut observed_status = None
  fn unknown(reason : Reason, status : Int32?, delay : BigInt?) -> Unit {
    let ClientError(f) = diagnostic(
      reason,
      operation=TRASH_WRITE,
      status?,
      delay?,
    )
    for position in pending {
      self.outcomes[position] = Unknown(f)
    }
  }
  @async.with_timeout(client.timeout, () => {
    let wire = (client.open_creation)(client.service, request)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    if @async.is_being_cancelled() {
      @async.pause()
    }
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=TRASH_WRITE)
    }
    if !grant.remember {
      grant.used.val = true
    }
    mark_submission_dispatched(self.plan.server_id)
    started = true
    self.dispatched = true
    let previous_batch_results = self.has_batch_results
    self.has_batch_results = true
    unknown(Connection, None, None)
    (wire.start)()
    (wire.write)(bytes)
    let reply = (wire.response)()
    observed_status = Some(reply.status)
    if reply.has_creation_report(self.plan.server_id) {
      unknown(Connection, observed_status, None)
      let reply = { ..reply, body: (wire.read)(), }
      unknown(InvalidResponse, Some(200), None)
      self.accept_trash_receipts(reply, pending)
    } else {
      let delay = client.record_cooldown(reply)
      let status = reply.status
      let source = reply.headers.get("Zotero-Server-ID")
      if self.plan.trash_request_refused(source, status) is Some(reason) {
        let ClientError(f) = diagnostic(
          reason,
          operation=TRASH_WRITE,
          status~,
          delay?,
        )
        self.has_batch_results = previous_batch_results
        self.stopped = Some(f)
        for position in pending {
          self.outcomes[position] = if reason is VersionConflict {
            Conflict(f)
          } else {
            Rejected(f)
          }
        }
      } else {
        let reason = match source {
          Some(other) if other != self.plan.server_id.0 => InstanceChanged
          _ if status is (200..<300) => InvalidResponse
          _ => HttpError
        }
        unknown(reason, Some(status), delay)
      }
    }
    Some(())
  }) catch {
    e if @async.is_being_cancelled() || e is ClientError(_) => raise e
    e if !started =>
      raise diagnostic(transport_reason(e), operation=TRASH_WRITE)
    e => {
      unknown(transport_reason(e), observed_status, None)
      Some(())
    }
  }
}

///|
fn TrashWritePreview::trash_request_refused(
  self : TrashWritePreview,
  source : String?,
  status : Int32,
) -> Reason? {
  if status == 401 && source is None {
    return Some(AuthRequired)
  }
  guard source == Some(self.server_id.0) else { return None }
  match status {
    400 if self.library is Personal && self.actual_library.unwrap_or(0L) > 0L =>
      Some(LibraryMismatch)
    400 | 413 | 428 => Some(HttpError)
    401 => Some(AuthRequired)
    403 => Some(ReadOnly)
    404 => Some(NotFound)
    412 => Some(VersionConflict)
    501 => Some(UnsupportedVersion)
    _ => None
  }
}

///|
fn TrashWriteOperation::accept_trash_receipts(
  self : TrashWriteOperation,
  reply : Reply,
  pending : Array[Int32],
) -> Unit {
  let plan = self.plan
  let parsed = parse_creation_report(reply.body) catch { _ => return }
  // A positive contradiction wins over missing version headers, duplicate claims,
  // and bad ordinals: an anonymous-route readback could hit another account.
  let mismatches : Set[String] = Set([])
  if parsed is { "successful": Object(successful), .. } {
    for claim in successful.values() {
      if !item_write_library_conflicts(claim, plan.library, plan.actual_library) {
        continue
      }
      if plan.library is Personal && plan.actual_library == Some(0L) {
        let ClientError(f) = diagnostic(
          LibraryMismatch,
          operation=TRASH_WRITE,
          status=200,
        )
        self.stopped = Some(f)
      }
      if claim is { "key": String(name), .. } {
        mismatches.insert(name)
      }
    }
  }
  for position in pending {
    let key = plan.entries[position].key
    if mismatches.contains(key.0) {
      let ClientError(f) = diagnostic(
        LibraryMismatch,
        operation=TRASH_WRITE,
        status=200,
        item_key=key,
      )
      self.outcomes[position] = Unknown(f)
    }
  }
  guard creation_report_maps(parsed, reply) is Some(maps) else { return }
  let version = collection_version(reply, TRASH_WRITE) catch { _ => return }
  guard version >= self.library_version else { return }
  let disputed = disputed_item_write_receipts(
    maps,
    pending.map(position => plan.entries[position].key.0),
  )
  for ordinal, position in pending {
    let entry = plan.entries[position]
    let i = ordinal.to_string()
    guard !mismatches.contains(entry.key.0) &&
      !disputed.contains(entry.key.0) &&
      !maps.unchanged.contains(i) else {
      continue
    }
    if maps.failed.get(i) is Some(claim) {
      guard !maps.success.contains(i) &&
        !maps.successful.contains(i) &&
        claim is { "key": String(key), "code": code, "message": String(_), .. } &&
        key == entry.key.0 &&
        decimal(code.stringify()) is Some(status) &&
        status is (400..<600) else {
        continue
      }
      let reason : Reason = match status {
        401 => AuthRequired
        403 => ReadOnly
        404 => NotFound
        412 => VersionConflict
        _ => HttpError
      }
      let ClientError(f) = diagnostic(
        reason,
        operation=TRASH_WRITE,
        status~,
        item_key=entry.key,
      )
      self.outcomes[position] = match status {
        401 | 403 => Rejected(f)
        404 => Missing(f)
        412 => Conflict(f)
        _ => Unknown(f)
      }
      continue
    }
    guard maps.success.get(i) == Some(Json::string(entry.key.0)) &&
      maps.successful.get(i) is Some(raw) else {
      continue
    }
    let item = decode_item(raw, plan.server_id, library=plan.library) catch {
      _ => continue
    }
    let before = plan.snapshots[entry.key.0]
    guard item.key.0 == entry.key.0 &&
      item.record_library_id() == before.record_library_id() &&
      item.version.0 > self.library_version &&
      item.version.0 <= version &&
      (item.has_direct_deletion_marker(TRASH_WRITE) catch { _ => continue }) ==
      entry.will_be_deleted &&
      retained_trash_fields(before, item, restoring=!entry.will_be_deleted) else {
      continue
    }
    self.outcomes[position] = Updated(item.version)
    self.expected[entry.key.0] = item
  }
  self.library_version = version
}

///|
fn retained_trash_fields(
  before : Item,
  after : Item,
  restoring~ : Bool,
) -> Bool {
  guard before.raw is { "data": Object(old), .. } &&
    after.raw is { "data": Object(now), .. } else {
    return false
  }
  fn retained(field : String) -> Bool {
    !(field is ("key" | "version" | "deleted" | "dateModified"))
  }
  old
  .iter()
  .all(pair => {
    let (field, value) = pair
    !retained(field) ||
    (
      now.get(field) is Some(current) &&
      (
        same_update_json(value, current) ||
        (
          field == "relations" &&
          restoring &&
          native_trash_self_relation(before, value, current)
        )
      )
    )
  }) &&
  now.keys().all(field => !retained(field) || old.contains(field))
}

///|
fn TrashWriteOperation::trash_grant_collision(
  self : TrashWriteOperation,
  value : String,
) -> Bool {
  self.grant_keys.iter().any(key => value.contains(key))
}

///|
fn TrashWriteOperation::trash_write_client(
  self : TrashWriteOperation,
) -> Client {
  self.plan.items.library.client.with_cooldown_privacy(seconds => {
    self.trash_grant_collision(seconds.to_string())
  })
}

///|
fn TrashWriteOperation::trash_write_items(self : TrashWriteOperation) -> Items {
  { ..self.plan.items.library, client: self.trash_write_client(), }.items()
}

///|
async fn TrashWriteOperation::confirm_trash_snapshots(
  self : TrashWriteOperation,
) -> Unit {
  if self.expected.is_empty() {
    return
  }
  let plan = self.plan
  let items = self.trash_write_items()
  let info = items.library.client.attachment_write_server()
  guard info.server_id.0 == plan.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=TRASH_WRITE)
  }
  let conflict = diagnostic(VersionConflict, operation=TRASH_WRITE)
  guard info.zotero_schema_version == plan.schema_version else {
    raise conflict
  }
  let (version, versions) = items.read_write_item_versions(
    plan.actual_library,
    TRASH_WRITE,
    catalog_version=plan.schema_version,
  )
  guard version == self.library_version else { raise conflict }
  for _, before in self.expected {
    let now = items.read_trash_write_target(
      before.key,
      plan.actual_library,
      catalog_version=plan.schema_version,
    ) catch {
      ClientError(f) if f.reason is NotFound => raise conflict
      e => raise e
    }
    guard versions.get(before.key.0) == Some(before.version.0) &&
      now.version.0 == before.version.0 &&
      before.raw is { "data": old, .. } &&
      now.raw is { "data": current, .. } &&
      same_update_json(old, current) else {
      raise conflict
    }
  }
  let (end_version, end_versions) = items.read_write_item_versions(
    plan.actual_library,
    TRASH_WRITE,
    catalog_version=plan.schema_version,
  )
  guard version == end_version &&
    self.expected
    .values()
    .all(item => end_versions.get(item.key.0) == Some(item.version.0)) else {
    raise conflict
  }
}
