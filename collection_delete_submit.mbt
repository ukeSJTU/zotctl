///|
/// Explicitly accept permanent erasure of collections, including invisible
/// descendants and their memberships. Items themselves are not erased.
///
/// ```mbt check
/// test {
///   let consent : @zotctl.CollectionCascadeConsent = AcceptPermanentCascade
///   assert_true(consent is AcceptPermanentCascade)
/// }
/// ```
pub(all) enum CollectionCascadeConsent {
  AcceptPermanentCascade
}

///|
/// Outcome of the physical DELETE. A completed batch does not attribute
/// success to individual keys; an unknown dispatch must not be replayed.
///
/// ```mbt check
/// test {
///   let confirmed = (outcome : @zotctl.CollectionDeleteOutcome) => {
///     outcome is (CollectionDeleted | CollectionBatchCompleted)
///   }
///   ignore(confirmed)
/// }
/// ```
pub enum CollectionDeleteOutcome {
  CollectionDeleted
  CollectionBatchCompleted
  CollectionDeleteRejected(Failure)
  Unknown(Failure)
}

///|
/// Receipt or safe local snapshot of a potentially dispatched deletion.
/// The visible impact remains incomplete even when confirmed.
///
/// ```mbt check
/// test {
///   let incomplete = (report : @zotctl.CollectionDeleteReport) => {
///     report.incomplete
///   }
///   ignore(incomplete)
/// }
/// ```
pub struct CollectionDeleteReport {
  outcome : CollectionDeleteOutcome
  server_id : ServerId
  library : LibraryId
  personal_user_id : Int64?
  before_library_version : LibraryVersion
  batch : Bool
  library_version : LibraryVersion?
  incomplete : Bool
  unknown_entries : ReadOnlyArray[CollectionDeleteUnknownEntry]
}

///|
/// An in-process deletion attempt with a queryable receipt snapshot.
///
/// ```mbt check
/// test {
///   let operation : (@zotctl.CollectionDeletePreview) -> @zotctl.CollectionDeleteOperation = plan => {
///     plan.operation()
///   }
///   ignore(operation)
/// }
/// ```
struct CollectionDeleteOperation {
  plan : CollectionDeletePreview
  mut running : Bool
  mut result : CollectionDeleteReport?
}

///|
/// Create an operation to submit this immutable preview at most once.
///
/// ```mbt check
/// test {
///   let operation = (plan : @zotctl.CollectionDeletePreview) => plan.operation()
///   ignore(operation)
/// }
/// ```
pub fn CollectionDeletePreview::operation(
  self : CollectionDeletePreview,
) -> CollectionDeleteOperation {
  { plan: self, running: false, result: None, }
}

///|
/// Inspect the operation after dispatch, including after cancellation.
/// `None` means no DELETE may have been dispatched by this operation.
///
/// ```mbt check
/// test {
///   let snapshot = (op : @zotctl.CollectionDeleteOperation) => op.report()
///   ignore(snapshot)
/// }
/// ```
pub fn CollectionDeleteOperation::report(
  self : CollectionDeleteOperation,
) -> CollectionDeleteReport? {
  self.result
}

///|
/// Revalidate before calling `authorize`, after it returns, and at the
/// submission gate. No write lock is held while calling `authorize`.
/// An anonymous personal library is preview-only. No DELETE is replayed.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     op : @zotctl.CollectionDeleteOperation,
///     client : @zotctl.Client,
///   ) {
///     op.submit(accept=AcceptPermanentCascade, authorize=() => {
///       client.authorize("Example")
///     })
///   }
///   ignore(submit)
/// }
/// ```
pub async fn CollectionDeleteOperation::submit(
  self : CollectionDeleteOperation,
  accept~ : CollectionCascadeConsent,
  authorize~ : async () -> Authorization,
) -> CollectionDeleteReport {
  let AcceptPermanentCascade = accept
  let plan = self.plan
  let client = plan.collections.library.client
  let id = plan.server_id
  let operation = COLLECTION_DELETE
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation~)
  }
  guard plan.library is Group(_) || plan.personal_user_id.unwrap_or(0L) > 0L else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  self.running = true
  defer {
    self.running = false
  }
  plan.revalidate_collection_delete()
  let grant = authorize()
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
  let library_path = plan.library.collection_api_path(plan.personal_user_id)
  let route = if plan.batch {
    "collections?collectionKey=" + plan.roots.iter().map(key => key.0).join(",")
  } else {
    "collections/" + plan.roots[0].0
  }
  let url = "http://\{client.service}/api/\{library_path}/\{route}"
  let version = if plan.batch {
    plan.library_version.0
  } else {
    plan.entries[0].version.0
  }
  guard !url.contains(grant.key) &&
    !client.url.contains(grant.key) &&
    !id.0.contains(grant.key) &&
    !plan.library_version.0.to_string().contains(grant.key) &&
    !plan.proof
    .values()
    .any(row => {
      row.key.0.contains(grant.key) ||
      row.name.contains(grant.key) ||
      row.version.0.to_string().contains(grant.key)
    }) &&
    !plan.items.keys().any(key => key.contains(grant.key)) else {
    raise diagnostic(InputError, operation~)
  }
  let hide_delay = (seconds : BigInt) => {
    grant.hides_collection_delete_delay(seconds)
  }
  plan.revalidate_collection_delete(hide_delay~)
  let request : Request = {
    url,
    operation,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "If-Unmodified-Since-Version": version.to_string(),
      "Content-Length": "0",
    },
  }
  let result = client.dispatch(
    request,
    None,
    () => {
      with_submission_gate(id, gate => {
        gate.lock.acquire()
        let revision = gate.revision
        gate.lock.release()
        plan.revalidate_collection_delete(hide_delay~)
        gate.lock.acquire()
        defer gate.lock.release()
        if gate.revision != revision || client.remaining() > 0 {
          return None
        }
        self.send_collection_delete(grant, request)
      })
    },
    hide_delay~,
  )
  if @async.is_being_cancelled() {
    @async.pause()
  }
  if result.outcome is Unknown(failure) && !(failure.reason is InstanceChanged) {
    return self.check_collection_delete(result, grant)
  }
  result
}

///|
async fn CollectionDeletePreview::revalidate_collection_delete(
  self : CollectionDeletePreview,
  hide_delay? : (BigInt) -> Bool,
) -> Unit {
  let operation = COLLECTION_DELETE
  let current = self.collections.preview_collection_delete(
    self.entries.iter().map(entry => entry.selection).to_array(),
    self.batch,
    expected=self,
    hide_delay?,
  ) catch {
    AmbiguousCollections(_) => raise diagnostic(VersionConflict, operation~)
    ClientError({ reason: NotFound, http_status, .. }) =>
      raise diagnostic(VersionConflict, operation~, status?=http_status)
    ClientError({ http_status: Some(400), .. }) if self.personal_user_id.unwrap_or(
        0L,
      ) >
      0L => raise diagnostic(VersionConflict, operation~, status=400)
    e => raise e
  }
  guard current.items.length() == self.items.length() &&
    current.impact.length() == self.impact.length() else {
    raise diagnostic(VersionConflict, operation~)
  }
  for key, row in self.items {
    guard current.items.get(key) is Some(now) &&
      same_collection_member_json(now.raw, row.raw) else {
      raise diagnostic(VersionConflict, operation~)
    }
  }
  let impact = Map([])
  for row in current.impact {
    impact[row.key.0] = Set::from_iter(row.member_keys.iter().map(key => key.0))
  }
  for row in self.impact {
    guard impact.get(row.key.0) is Some(members) &&
      members.length() == row.member_keys.length() &&
      row.member_keys.iter().all(key => members.contains(key.0)) else {
      raise diagnostic(VersionConflict, operation~)
    }
  }
}

///|
async fn CollectionDeleteOperation::send_collection_delete(
  self : CollectionDeleteOperation,
  grant : Authorization,
  request : Request,
) -> CollectionDeleteReport? {
  let plan = self.plan
  let client = plan.collections.library.client
  let id = plan.server_id
  let operation = COLLECTION_DELETE
  let mut status = None
  fn report(
    outcome : CollectionDeleteOutcome,
    library_version : LibraryVersion?,
  ) -> CollectionDeleteReport {
    let rows = []
    if outcome is Unknown(_) {
      for index in 0..<plan.entries.length() {
        rows.push({ index, before: plan.entries[index], check: NotVerified, })
      }
    }
    let snapshot = {
      outcome,
      server_id: plan.server_id,
      library: plan.library,
      personal_user_id: plan.personal_user_id,
      before_library_version: plan.library_version,
      batch: plan.batch,
      library_version,
      incomplete: plan.incomplete,
      unknown_entries: ReadOnlyArray::from_array(rows),
    }
    self.result = Some(snapshot)
    snapshot
  }
  fn unknown(reason : Reason) -> CollectionDeleteReport {
    let ClientError(failure) = diagnostic(reason, status?, operation~)
    report(Unknown(failure), None)
  }
  @async.with_timeout(client.timeout, () => {
    let wire = open_submission(client.service, request, Delete)
    defer (wire.close)()
    if client.remaining() > 0 {
      return None
    }
    if @async.is_being_cancelled() {
      @async.pause()
    }
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
    if !grant.remember {
      grant.used.val = true
    }
    mark_submission_dispatched(id)
    ignore(unknown(Connection))
    (wire.start)()
    let reply = (wire.response)()
    status = Some(reply.status)
    let instance = reply.headers.get("Zotero-Server-ID")
    let result = if instance is Some(actual) && actual != id.0 {
      unknown(InstanceChanged)
    } else if reply.status == 204 && instance == Some(id.0) {
      let version = collection_version(reply, operation) catch { _ => 0L }
      let empty = match reply.headers.get("Content-Length") {
        None => true
        Some(length) => !length.is_empty() && length.iter().all(c => c == '0')
      }
      if version > 0L &&
        version >= plan.library_version.0 &&
        !version.to_string().contains(grant.key) &&
        empty &&
        reply.headers.get("Transfer-Encoding") is None {
        report(
          if plan.batch {
            CollectionBatchCompleted
          } else {
            CollectionDeleted
          },
          Some(LibraryVersion(version)),
        )
      } else {
        unknown(InvalidResponse)
      }
    } else {
      let delay = client.record_cooldown(reply, hide_delay=seconds => {
        grant.hides_collection_delete_delay(seconds)
      })
      let reason : Reason = match reply.status {
        400 if plan.personal_user_id.unwrap_or(0L) > 0L => VersionConflict
        400 => InputError
        401 => AuthRequired
        403 => ReadOnly
        404 => NotFound
        412 | 428 => VersionConflict
        200..<300 => InvalidResponse
        _ => HttpError
      }
      let ClientError(failure) = diagnostic(reason, status?, delay?, operation~)
      if (reply.status == 401 && instance is None) ||
        (instance == Some(id.0) && reply.status >= 400 && reply.status < 500) {
        report(CollectionDeleteRejected(failure), None)
      } else {
        report(Unknown(failure), None)
      }
    }
    Some(result)
  }) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      guard self.result is Some(_) else {
        if e is ClientError(_) {
          raise e
        }
        raise diagnostic(transport_reason(e), status?, operation~)
      }
      Some(unknown(transport_reason(e)))
    }
  }
}

///|
fn Authorization::hides_collection_delete_delay(
  self : Authorization,
  seconds : BigInt,
) -> Bool {
  seconds.to_string().contains(self.key)
}
