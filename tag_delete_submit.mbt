///|
/// A completed request does not confirm any individual tag deletion.
///
/// ```mbt check
/// test {
///   let completed = (outcome : @zotctl.TagDeleteOutcome) => {
///     outcome is TagDeleteCompleted
///   }
///   ignore(completed)
/// }
/// ```
pub enum TagDeleteOutcome {
  TagDeleteCompleted
  TagDeleteRejected(Failure)
  Unknown(Failure)
}

///|
/// One original input of a possibly dispatched request. Duplicates were
/// not entered in the request independently; `index` is zero-based.
///
/// ```mbt check
/// test {
///   let input = (row : @zotctl.TagDeleteUnknownEntry) => row.before.name
///   ignore(input)
/// }
/// ```
pub struct TagDeleteUnknownEntry {
  index : Int32
  before : TagDeleteEntry
  independently_targeted : Bool
  check : TagDeleteCheck
}

///|
/// An immutable receipt for an authorized library-level DELETE.
///
/// ```mbt check
/// test {
///   let version = (receipt : @zotctl.TagDeleteReport) => {
///     receipt.before_library_version
///   }
///   ignore(version)
/// }
/// ```
pub struct TagDeleteReport {
  outcome : TagDeleteOutcome
  library : LibraryId
  personal_user_id : Int64?
  server_id : ServerId
  before_library_version : LibraryVersion
  library_version : LibraryVersion?
  checked_library_version : LibraryVersion?
  unknown_entries : ReadOnlyArray[TagDeleteUnknownEntry]
}

///|
/// A single in-process attempt to submit a tag deletion preview.
///
/// ```mbt check
/// test {
///   let operation : (@zotctl.TagDeletePreview) -> @zotctl.TagDeleteOperation = plan => {
///     plan.operation()
///   }
///   ignore(operation)
/// }
/// ```
struct TagDeleteOperation {
  plan : TagDeletePreview
  mut running : Bool
  mut result : TagDeleteReport?
}

///|
/// Create a single-use operation from this immutable preview.
///
/// ```mbt check
/// test {
///   let operation = (plan : @zotctl.TagDeletePreview) => plan.operation()
///   ignore(operation)
/// }
/// ```
pub fn TagDeletePreview::operation(
  self : TagDeletePreview,
) -> TagDeleteOperation {
  { plan: self, running: false, result: None, }
}

///|
/// Return the latest snapshot, including after cancellation. `None` means
/// this operation cannot yet have dispatched a DELETE.
///
/// ```mbt check
/// test {
///   let report = (op : @zotctl.TagDeleteOperation) => op.report()
///   ignore(report)
/// }
/// ```
pub fn TagDeleteOperation::report(
  self : TagDeleteOperation,
) -> TagDeleteReport? {
  self.result
}

///|
/// Revalidate the whole selection before and after authorization and send a
/// single conditional DELETE. Never replay a possibly dispatched operation.
///
/// ```mbt check
/// test {
///   let submit = async fn(
///     op : @zotctl.TagDeleteOperation,
///     client : @zotctl.Client,
///   ) {
///     op.submit(authorize=() => client.authorize("Example"))
///   }
///   ignore(submit)
/// }
/// ```
pub async fn TagDeleteOperation::submit(
  self : TagDeleteOperation,
  authorize~ : async () -> Authorization,
) -> TagDeleteReport {
  let operation = TAG_DELETE
  let plan = self.plan
  let id = plan.server_id
  let client = plan.tags.library.client
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation~)
  }
  guard plan.library_version.0 > 0L &&
    (plan.library is Group(_) || plan.personal_user_id.unwrap_or(0L) > 0L) else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  self.running = true
  defer {
    self.running = false
  }
  let names = plan.entries.iter().map(row => row.name).to_array()
  let unique = tag_delete_names(names)
  let path = plan.library.collection_api_path(plan.personal_user_id)
  let query = percent_encode(unique.join("||"))
  let url = "http://\{client.service}/api/\{path}/tags?tag=\{query}"
  plan.revalidate_tag_delete()
  let grant = authorize()
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
  let version = plan.library_version.0.to_string()
  guard !url.contains(grant.key) &&
    !id.0.contains(grant.key) &&
    !version.contains(grant.key) &&
    !plan.entries
    .iter()
    .any(row => {
      row.name.contains(grant.key) ||
      row.statistics
      .iter()
      .any(stat => {
        stat.tag_type.to_string().contains(grant.key) ||
        stat.num_items.to_string().contains(grant.key)
      })
    }) else {
    raise diagnostic(InputError, operation~)
  }
  plan.revalidate_tag_delete(grant~)
  let request : Request = {
    url,
    operation,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "If-Unmodified-Since-Version": version,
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
        plan.revalidate_tag_delete(grant~)
        gate.lock.acquire()
        defer gate.lock.release()
        if gate.revision != revision || client.remaining() > 0 {
          return None
        }
        ignore(tag_delete_names(names))
        self.send_tag_delete(grant, request)
      })
    },
    hide_delay=seconds => seconds.to_string().contains(grant.key),
  )
  if @async.is_being_cancelled() {
    @async.pause()
  }
  if result.outcome is Unknown(failure) && !(failure.reason is InstanceChanged) {
    return self.check_tag_delete(result, grant)
  }
  result
}

///|
async fn TagDeletePreview::revalidate_tag_delete(
  self : TagDeletePreview,
  grant? : Authorization,
) -> Unit {
  let operation = TAG_DELETE
  let (scan, user, rows) = self.tags.library.read_tag_delete_catalog(
    expected_user?=self.personal_user_id,
    grant?,
  ) catch {
    ClientError({ reason: NotFound, http_status, .. }) =>
      raise diagnostic(VersionConflict, operation~, status?=http_status)
    e => raise e
  }
  guard scan.server_id.0 == self.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard user == self.personal_user_id else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  guard scan.version.0 == self.library_version.0 else {
    raise diagnostic(VersionConflict, operation~)
  }
  for row in self.entries {
    if row.duplicate_of is Some(_) {
      continue
    }
    let matches = rows.filter(tag => tag.tag == row.name)
    guard matches.length() == row.statistics.length() else {
      raise diagnostic(VersionConflict, operation~)
    }
    for index, stat in row.statistics {
      guard matches[index].tag_type == stat.tag_type &&
        matches[index].num_items == stat.num_items else {
        raise diagnostic(VersionConflict, operation~)
      }
    }
  }
}

///|
async fn TagDeleteOperation::send_tag_delete(
  self : TagDeleteOperation,
  grant : Authorization,
  request : Request,
) -> TagDeleteReport? {
  let plan = self.plan
  let client = plan.tags.library.client
  let operation = TAG_DELETE
  let id = plan.server_id
  let mut status = None
  fn report(
    outcome : TagDeleteOutcome,
    version : LibraryVersion?,
  ) -> TagDeleteReport {
    let rows = []
    if outcome is Unknown(_) {
      for index, before in plan.entries {
        rows.push({
          index,
          before,
          independently_targeted: before.duplicate_of is None,
          check: TagNotVerified,
        })
      }
    }
    let snapshot = {
      outcome,
      library: plan.library,
      personal_user_id: plan.personal_user_id,
      server_id: id,
      before_library_version: plan.library_version,
      library_version: version,
      checked_library_version: None,
      unknown_entries: ReadOnlyArray::from_array(rows),
    }
    self.result = Some(snapshot)
    snapshot
  }
  fn unknown(reason : Reason) -> TagDeleteReport {
    let ClientError(failure) = diagnostic(reason, operation~, status?)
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
    if instance is Some(actual) &&
      valid_record_instance(actual) &&
      actual != id.0 {
      return Some(unknown(InstanceChanged))
    }
    let version = collection_version(reply, operation) catch { _ => 0L }
    let empty = match reply.headers.get("Content-Length") {
      None => true
      Some(length) => !length.is_empty() && length.iter().all(c => c == '0')
    }
    if reply.status == 204 &&
      instance == Some(id.0) &&
      version >= plan.library_version.0 &&
      !version.to_string().contains(grant.key) &&
      empty &&
      reply.headers.get("Transfer-Encoding") is None {
      Some(report(TagDeleteCompleted, Some(LibraryVersion(version))))
    } else {
      let trusted = instance == Some(id.0)
      let delay = if trusted {
        client.record_cooldown(reply, hide_delay=seconds => {
          seconds.to_string().contains(grant.key)
        })
      } else {
        None
      }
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
      let ClientError(failure) = diagnostic(reason, operation~, status?, delay?)
      if (reply.status == 401 && instance is None) ||
        (trusted && reply.status >= 400 && reply.status < 500) {
        Some(report(TagDeleteRejected(failure), None))
      } else {
        Some(report(Unknown(failure), None))
      }
    }
  }) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      guard self.result is Some(_) else {
        if e is ClientError(_) {
          raise e
        }
        raise diagnostic(transport_reason(e), operation~, status?)
      }
      Some(unknown(transport_reason(e)))
    }
  }
}
