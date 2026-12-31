///|
/// Explicit consent to irreversible native erasure and a non-atomic cascade.
///
/// ```mbt check
/// test {
///   let consent : @zotctl.TrashCascadeConsent = AcceptPermanentCascade
///   assert_true(consent is AcceptPermanentCascade)
/// }
/// ```
pub(all) enum TrashCascadeConsent {
  AcceptPermanentCascade
}

///|
/// Evidence for the physical DELETE, not for cleanup of files or settings.
/// `ItemBatchCompleted` does not confirm the deletion of any individual key.
///
/// ```mbt check
/// test {
///   let confirmed = (result : @zotctl.TrashDeleteOutcome) => result is ItemDeleted
///   ignore(confirmed)
/// }
/// ```
pub enum TrashDeleteOutcome {
  ItemDeleted
  ItemBatchCompleted
  ItemDeleteRejected(Failure)
  Unknown(Failure)
}

///|
/// Current receipt for a potentially dispatched deletion. An absent version
/// does not imply that no object was erased.
///
/// ```mbt check
/// test {
///   let observed = (report : @zotctl.TrashDeleteReport) => report.library_version
///   ignore(observed)
/// }
/// ```
pub struct TrashDeleteReport {
  outcome : TrashDeleteOutcome
  server_id : ServerId
  library : LibraryId
  personal_user_id : Int64?
  before_library_version : LibraryVersion
  library_version : LibraryVersion?
  batch : Bool
  entries : ReadOnlyArray[TrashDeleteEntry]
  unknown_entries : ReadOnlyArray[TrashDeleteUnknownEntry]
}

///|
/// One-shot submission with a local receipt available after dispatch.
///
/// ```mbt check
/// test {
///   let bind : (@zotctl.TrashDeletePreview) -> @zotctl.TrashDeleteOperation = plan => {
///     plan.operation()
///   }
///   ignore(bind)
/// }
/// ```
struct TrashDeleteOperation {
  plan : TrashDeletePreview
  mut started : Bool
  mut result : TrashDeleteReport?
}

///|
/// Bind an operation without sending any request or acquiring authorization.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.TrashDeletePreview) => plan.operation()
///   ignore(bind)
/// }
/// ```
pub fn TrashDeletePreview::operation(
  self : TrashDeletePreview,
) -> TrashDeleteOperation {
  { plan: self, started: false, result: None, }
}

///|
/// Inspect locally available evidence without sending any requests, even
/// after cancellation. `None` means dispatch has not started.
///
/// ```mbt check
/// test {
///   let inspect = (op : @zotctl.TrashDeleteOperation) => op.report()
///   ignore(inspect)
/// }
/// ```
pub fn TrashDeleteOperation::report(
  self : TrashDeleteOperation,
) -> TrashDeleteReport? {
  self.result
}

///|
/// Revalidate before authorization, after it returns and inside the local
/// submission gate. The gate does not prevent other Zotero clients changing
/// the library. A single DELETE checks only the original object version, not
/// its descendants. A batch checks the library version only before processing
/// its first key. A concurrently restored item or new descendant can still be
/// erased. Missing receipts must not be retried blindly.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     op : @zotctl.TrashDeleteOperation,
///     client : @zotctl.Client,
///   ) {
///     op.submit(accept=AcceptPermanentCascade, authorize=() => {
///       client.authorize("Example")
///     })
///   }
///   ignore(submit)
/// }
/// ```
pub async fn TrashDeleteOperation::submit(
  self : TrashDeleteOperation,
  accept~ : TrashCascadeConsent,
  authorize~ : async () -> Authorization,
) -> TrashDeleteReport {
  let AcceptPermanentCascade = accept
  let operation = TRASH_DELETE
  let plan = self.plan
  let client = plan.items.library.client
  let id = plan.server_id
  guard !self.started else { raise diagnostic(InputError, operation~) }
  self.started = true
  guard plan.personal_user_id != Some(0L) else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  plan.revalidate_trash_delete()
  let grant = client.with_private_authorization_cooldown(authorize)
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
  let path = plan.library.collection_api_path(plan.personal_user_id)
  let (route, version) = if plan.batch {
    (
      "items?itemKey=" + plan.roots.iter().map(key => key.0).join(","),
      plan.library_version.0,
    )
  } else {
    ("items/" + plan.roots[0].0, plan.entries[0].version.0)
  }
  let url = "http://\{client.service}/api/\{path}/\{route}"
  let label = match plan.library {
    Personal => "personal"
    Group(group) => "group:\{group.0}"
  }
  guard !url.contains(grant.key) &&
    !client.url.contains(grant.key) &&
    !label.contains(grant.key) &&
    !id.0.contains(grant.key) &&
    !plan.library_version.0.to_string().contains(grant.key) &&
    !plan.evidence
    .iter()
    .any(pair => {
      let (key, evidence) = pair
      key.contains(grant.key) ||
      evidence.version.to_string().contains(grant.key) ||
      evidence.item_type.contains(grant.key)
    }) else {
    raise diagnostic(InputError, operation~)
  }
  let hide_delay = (seconds : BigInt) => seconds.to_string().contains(grant.key)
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
  let result = try {
    plan.revalidate_trash_delete(hide_delay~)
    client.dispatch(
      request,
      None,
      () => {
        with_submission_gate(id, gate => {
          gate.lock.acquire()
          let revision = gate.revision
          gate.lock.release()
          plan.revalidate_trash_delete(hide_delay~)
          gate.lock.acquire()
          defer gate.lock.release()
          if gate.revision != revision || client.remaining() > 0 {
            return None
          }
          self.send_trash_delete(grant, request, hide_delay)
        })
      },
      hide_delay~,
    )
  } catch {
    ClientError(failure) =>
      raise ClientError(trash_delete_safe_failure(failure, grant))
    e => raise e
  }
  if @async.is_being_cancelled() {
    @async.pause()
  }
  if result.outcome is Unknown(failure) && !(failure.reason is InstanceChanged) {
    return self.check_trash_delete(result, grant, hide_delay)
  }
  result
}

///|
async fn TrashDeletePreview::revalidate_trash_delete(
  self : TrashDeletePreview,
  hide_delay? : (BigInt) -> Bool,
) -> Unit {
  let keys = self.entries.iter().map(row => row.key).to_array()
  ignore(
    self.items.preview_trash_delete(
      keys,
      self.batch,
      expected=self,
      hide_delay?,
    ),
  ) catch {
    ClientError(
      { reason: NotFound | InputError | LibraryMismatch, http_status, .. },
    ) =>
      raise diagnostic(
        VersionConflict,
        operation=TRASH_DELETE,
        status?=http_status,
      )
    e => raise e
  }
}

///|
fn trash_delete_safe_failure(
  failure : Failure,
  grant : Authorization,
) -> Failure {
  {
    ..failure,
    item_key: failure.item_key.filter(key => !key.0.contains(grant.key)),
    http_status: failure.http_status.filter(status => {
      !status.to_string().contains(grant.key)
    }),
    retry_after_seconds: failure.retry_after_seconds.filter(seconds => {
      !seconds.to_string().contains(grant.key)
    }),
  }
}

///|
async fn TrashDeleteOperation::send_trash_delete(
  self : TrashDeleteOperation,
  grant : Authorization,
  request : Request,
  hide_delay : (BigInt) -> Bool,
) -> TrashDeleteReport? {
  let plan = self.plan
  let client = plan.items.library.client
  let operation = TRASH_DELETE
  let mut status = None
  fn snapshot(
    outcome : TrashDeleteOutcome,
    library_version : LibraryVersion?,
  ) -> TrashDeleteReport {
    let unknown_entries = if outcome is Unknown(_) {
      ReadOnlyArray::from_iter(
        plan.entries.iter().map(before => { before, check: ItemNotVerified, }),
      )
    } else {
      ReadOnlyArray::from_array([])
    }
    let report = {
      outcome,
      server_id: plan.server_id,
      library: plan.library,
      personal_user_id: plan.personal_user_id,
      before_library_version: plan.library_version,
      library_version,
      batch: plan.batch,
      entries: plan.entries,
      unknown_entries,
    }
    self.result = Some(report)
    report
  }
  fn unknown(reason : Reason, delay : BigInt?) -> TrashDeleteReport {
    let ClientError(failure) = diagnostic(reason, status?, delay?, operation~)
    snapshot(Unknown(trash_delete_safe_failure(failure, grant)), None)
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
    mark_submission_dispatched(plan.server_id)
    ignore(unknown(Connection, None))
    (wire.start)()
    let reply = (wire.response)()
    status = Some(reply.status)
    let instance = reply.headers.get("Zotero-Server-ID")
    let report = if instance is Some(id) && id != plan.server_id.0 {
      unknown(InstanceChanged, None)
    } else if reply.status == 204 && instance == Some(plan.server_id.0) {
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
        snapshot(
          if plan.batch {
            ItemBatchCompleted
          } else {
            ItemDeleted
          },
          Some(LibraryVersion(version)),
        )
      } else {
        unknown(InvalidResponse, None)
      }
    } else {
      let delay = client.record_cooldown(reply, hide_delay~)
      let reason : Reason = match reply.status {
        400 if plan.personal_user_id is Some(_) => VersionConflict
        400 => InputError
        401 => AuthRequired
        403 => ReadOnly
        404 => NotFound
        412 | 428 => VersionConflict
        200..<300 => InvalidResponse
        _ => HttpError
      }
      if (reply.status == 401 && instance is None) ||
        (
          instance == Some(plan.server_id.0) &&
          reply.status is (400 | 401 | 403 | 404 | 412 | 428)
        ) {
        let ClientError(failure) = diagnostic(
          reason,
          status?,
          delay?,
          operation~,
        )
        snapshot(
          ItemDeleteRejected(trash_delete_safe_failure(failure, grant)),
          None,
        )
      } else {
        unknown(reason, delay)
      }
    }
    Some(report)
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
      Some(unknown(transport_reason(e), None))
    }
  }
}
