///|
/// Evidence of request completion, not of whether Zotero created or updated
/// the item. `Completed` carries a library version, not an item version.
///
/// ```mbt check
/// test {
///   let completed = (outcome : @zotctl.KeyedItemOutcome) => {
///     outcome is Completed(_)
///   }
///   ignore(completed)
/// }
/// ```
pub enum KeyedItemOutcome {
  NotAttempted
  Unchanged
  Completed(LibraryVersion)
  Rejected(Failure)
  Conflict(Failure)
  Unknown(Failure)
}

///|
/// Latest known result for the original key. Dispatch does not imply success.
///
/// ```mbt check
/// test {
///   let was_sent = (report : @zotctl.KeyedItemReport) => report.dispatched
///   ignore(was_sent)
/// }
/// ```
pub struct KeyedItemReport {
  server_id : ServerId
  library : LibraryId
  key : ItemKey
  dispatched : Bool
  outcome : KeyedItemOutcome
  check : ItemUpdateCheck
}

///|
/// One-shot execution bound to the preview's client and target.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.KeyedItemPreview) => plan.operation()
///   ignore(bind)
/// }
/// ```
struct KeyedItemOperation {
  plan : KeyedItemPreview
  mut started : Bool
  mut dispatched : Bool
  mut outcome : KeyedItemOutcome
  mut check : ItemUpdateCheck
  mut can_check : Bool
  mut highest_library_version : Int64
}

///|
/// Bind the attempt without sending requests or asking for authorization.
///
/// ```mbt check
/// test {
///   let bind = (preview : @zotctl.KeyedItemPreview) => {
///     preview.operation().report()
///   }
///   ignore(bind)
/// }
/// ```
pub fn KeyedItemPreview::operation(
  self : KeyedItemPreview,
) -> KeyedItemOperation {
  {
    plan: self,
    started: false,
    dispatched: false,
    outcome: NotAttempted,
    check: NotChecked,
    can_check: true,
    highest_library_version: self.library_version.0,
  }
}

///|
/// Snapshot evidence without sending requests, including after cancellation.
///
/// ```mbt check
/// test {
///   let snapshot = (op : @zotctl.KeyedItemOperation) => op.report()
///   ignore(snapshot)
/// }
/// ```
pub fn KeyedItemOperation::report(self : KeyedItemOperation) -> KeyedItemReport {
  {
    server_id: self.plan.server_id,
    library: self.plan.library,
    key: self.plan.key,
    dispatched: self.dispatched,
    outcome: self.outcome,
    check: self.check,
  }
}

///|
/// Revalidate and dispatch at most once. The last read and the server write are
/// not atomic. A no-op requires no authorization but is still revalidated.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     op : @zotctl.KeyedItemOperation,
///     grant : @zotctl.Authorization,
///   ) {
///     op.submit(grant~)
///   }
///   ignore(submit)
/// }
/// ```
pub async fn KeyedItemOperation::submit(
  self : KeyedItemOperation,
  grant? : Authorization,
) -> KeyedItemReport {
  let plan = self.plan
  let client = plan.items.library.client
  let id = plan.server_id
  if grant is Some(grant) {
    let route_id = plan.actual_library.unwrap_or(0L).to_string()
    guard !id.0.contains(grant.key) &&
      !plan.key.0.contains(grant.key) &&
      !route_id.contains(grant.key) &&
      !plan.collections.iter().any(row => row.key.0.contains(grant.key)) else {
      raise diagnostic(InputError, operation=KEYED_ITEM)
    }
  }
  guard !self.started else { raise plan.keyed_item_error(InputError) }
  self.started = true
  if plan.payload.is_empty() {
    ignore(plan.revalidate_keyed_item())
    self.outcome = Unchanged
    return self.report()
  }
  guard grant is Some(grant) && !grant.used.val else {
    raise plan.keyed_item_error(AuthRequired)
  }
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise plan.keyed_item_error(InstanceChanged)
  }
  let payload = plan.payload.copy()
  let version = plan.original_version.map(v => v.0).unwrap_or(0L)
  payload["version"] = Json::number(
    version.to_double(),
    repr=version.to_string(),
  )
  let bytes = @utf8.encode(Json::object(payload).stringify())
  let path = plan.library.collection_api_path(plan.actual_library)
  let request : Request = {
    url: "http://\{client.service}/api/\{path}/items/\{plan.key.0}",
    operation: KEYED_ITEM,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": bytes.length().to_string(),
    },
  }
  ignore(
    client.dispatch(request, None, () => {
      with_submission_gate(id, gate => {
        gate.lock.acquire()
        let revision = gate.revision
        gate.lock.release()
        let observed = plan.revalidate_keyed_item(grant~)
        let minimum = if plan.is_keyed_library_anchored() {
          guard observed >= self.highest_library_version else {
            raise plan.keyed_item_error(VersionConflict)
          }
          self.highest_library_version = observed
          observed.max(version)
        } else {
          version
        }
        gate.lock.acquire()
        defer gate.lock.release()
        if gate.revision != revision || client.remaining() > 0 {
          return None
        }
        self.send_keyed_item(grant, request, bytes, minimum)
      })
    }),
  )
  if @async.is_being_cancelled() {
    @async.pause()
  }
  if self.can_check && self.outcome is (Unknown(_) | Conflict(_)) {
    self.check = plan.check_keyed_item(self.highest_library_version, grant)
  }
  self.report()
}

///|
fn KeyedItemPreview::keyed_item_error(
  self : KeyedItemPreview,
  reason : Reason,
) -> ClientError {
  diagnostic(reason, operation=KEYED_ITEM, item_key=self.key)
}

///|
async fn KeyedItemPreview::revalidate_keyed_item(
  self : KeyedItemPreview,
  grant? : Authorization,
) -> Int64 {
  let client = self.items.library.client
  let info = client.attachment_write_server()
  let schema = client.schema_at(info)
  for expected in self.collections {
    let current = self.items.read_keyed_collection(
      expected.key,
      self.actual_library,
    ) catch {
      ClientError(f) if f.reason is NotFound =>
        raise self.keyed_item_error(VersionConflict)
      e => raise e
    }
    guard same_collection_snapshot(expected, current) &&
      expected.raw is { "data": before, .. } &&
      current.raw is { "data": after, .. } &&
      same_update_json(before, after) else {
      raise self.keyed_item_error(VersionConflict)
    }
  }
  let now = self.items.read_keyed_item(self.key, self.actual_library)
  let observed = match now {
    None => {
      let (observed, actual) = self.items.prove_keyed_absence(
        self.key,
        self.actual_library,
        grant?,
      )
      guard actual == self.actual_library else {
        raise self.keyed_item_error(VersionConflict)
      }
      observed
    }
    Some(row) =>
      self.items.keyed_item_versions(
        self.key,
        self.actual_library,
        Some(row.version),
      )
  }
  let stable = match (self.original, now) {
    (None, None) => true
    (Some(before), Some(now)) =>
      keyed_item_library(before) == keyed_item_library(now) &&
      before.version.0 == now.version.0 &&
      before.raw is { "data": data, .. } &&
      now.raw is { "data": current, .. } &&
      same_update_json(data, current)
    _ => false
  }
  guard stable &&
    (!self.is_keyed_library_anchored() || observed >= self.library_version.0) else {
    raise self.keyed_item_error(VersionConflict)
  }
  let (_, payload) = self.input.plan_keyed_fields(schema, self.key, now)
  guard same_update_json(Json::object(payload), Json::object(self.payload)) else {
    raise self.keyed_item_error(VersionConflict)
  }
  observed
}

///|
async fn KeyedItemOperation::send_keyed_item(
  self : KeyedItemOperation,
  grant : Authorization,
  request : Request,
  bytes : Bytes,
  minimum : Int64,
) -> KeyedItemReport? {
  let plan = self.plan
  let client = plan.items.library.client
  let id = plan.server_id
  @async.with_timeout(client.timeout, () => {
    let verb : @http.RequestMethod = if plan.input is KeyedPut(_) {
      Put
    } else {
      Patch
    }
    let wire = open_submission(client.service, request, verb)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    if @async.is_being_cancelled() {
      @async.pause()
    }
    guard !grant.used.val else { raise plan.keyed_item_error(AuthRequired) }
    if !grant.remember {
      grant.used.val = true
    }
    mark_submission_dispatched(id)
    self.dispatched = true
    let ClientError(failure) = plan.keyed_item_error(Connection)
    self.outcome = Unknown(failure)
    (wire.start)()
    (wire.write)(bytes)
    let reply = (wire.response)()
    let status = reply.status
    let source = reply.headers.get("Zotero-Server-ID")
    self.can_check = source == Some(id.0) || (source is None && status != 412)
    let version = if status == 204 && source == Some(id.0) {
      collection_version(reply, KEYED_ITEM) catch {
        _ => 0L
      }
    } else {
      0L
    }
    if version > 0L && version >= minimum {
      self.outcome = Completed(LibraryVersion(version))
    } else {
      let switched = source is Some(actual) &&
        valid_record_instance(actual) &&
        actual != id.0
      let rejected = (
          source == Some(id.0) && status is (400 | 401 | 403 | 404 | 428)
        ) ||
        (source is None && status == 401)
      let conflict = source == Some(id.0) && status == 412
      let reason : Reason = if switched {
        InstanceChanged
      } else if conflict {
        VersionConflict
      } else if rejected {
        match status {
          400 => InputError
          401 => AuthRequired
          403 => ReadOnly
          404 => NotFound
          _ => HttpError
        }
      } else if status is (200..<300) {
        InvalidResponse
      } else {
        HttpError
      }
      let delay = if switched { None } else { client.record_cooldown(reply) }
      let ClientError(failure) = diagnostic(
        reason,
        operation=KEYED_ITEM,
        status~,
        delay?,
        item_key=plan.key,
      )
      self.outcome = if rejected {
        Rejected(failure)
      } else if conflict {
        Conflict(failure)
      } else {
        Unknown(failure)
      }
    }
    Some(self.report())
  }) catch {
    e => {
      if @async.is_being_cancelled() || e is ClientError(_) {
        raise e
      }
      let ClientError(failure) as err = plan.keyed_item_error(
        transport_reason(e),
      )
      if !self.dispatched {
        raise err
      }
      self.outcome = Unknown(failure)
      Some(self.report())
    }
  }
}

///|
fn KeyedItemPreview::is_keyed_library_anchored(self : KeyedItemPreview) -> Bool {
  self.library is Group(_) || (self.actual_library is Some(user) && user > 0L)
}
