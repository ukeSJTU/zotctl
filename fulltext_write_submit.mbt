///|
/// Safe result for one requested attachment. A lost or invalid receipt does
/// not prove that Zotero did not apply the update.
///
/// ```mbt check
/// test {
///   let confirmed = (outcome : @zotctl.FulltextWriteOutcome) => outcome is Written
///   ignore(confirmed)
/// }
/// ```
pub enum FulltextWriteOutcome {
  Written
  Skipped
  Unchanged
  NotDispatched(Failure)
  TargetChanged
  Rejected(Failure)
  VersionConflict(Failure)
  Unknown(Failure)
}

///|
/// One result in the original input order.
///
/// ```mbt check
/// test {
///   let key = (row : @zotctl.FulltextWriteResult) => row.key.0
///   ignore(key)
/// }
/// ```
pub struct FulltextWriteResult {
  key : ItemKey
  outcome : FulltextWriteOutcome
  check : FulltextWriteCheck
}

///|
/// Safe receipt with the server's library version when confirmed by the write
/// response, never an item or fulltext version.
///
/// ```mbt check
/// test {
///   let version = (report : @zotctl.FulltextWriteReport) => report.library_version
///   ignore(version)
/// }
/// ```
pub struct FulltextWriteReport {
  library_version : LibraryVersion?
  entries : ReadOnlyArray[FulltextWriteResult]
}

///|
/// Revalidate the preview and make at most one unconditional PUT. Zotero
/// offers no compare-and-swap on this route: the target can still change
/// between the SDK's final preflight and the actual write.
///
/// ```mbt check
/// test {
///   let send : async (
///     @zotctl.Fulltext,
///     @zotctl.FulltextWritePreview,
///     @zotctl.Authorization,
///   ) -> @zotctl.FulltextWriteReport = (text, plan, grant) => {
///     text.put(plan, grant)
///   }
///   ignore(send)
/// }
/// ```
pub async fn Fulltext::put(
  self : Fulltext,
  plan : FulltextWritePreview,
  grant : Authorization,
) -> FulltextWriteReport {
  guard plan.condition is None else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE)
  }
  plan.operation().submit_fulltext_write(self, grant)
}

///|
/// Revalidate an ordered batch preview and make at most one conditional POST,
/// even if only one attachment requires a write. Zotero checks the library
/// condition at batch entry, not before each item; external writes can race.
///
/// ```mbt check
/// test {
///   let send : async (
///     @zotctl.Fulltext,
///     @zotctl.FulltextWritePreview,
///     @zotctl.Authorization,
///   ) -> @zotctl.FulltextWriteReport = (text, plan, grant) => {
///     text.write_many(plan, grant)
///   }
///   ignore(send)
/// }
/// ```
pub async fn Fulltext::write_many(
  self : Fulltext,
  plan : FulltextWritePreview,
  grant : Authorization,
) -> FulltextWriteReport {
  guard plan.condition is Some(_) else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE)
  }
  plan.operation().submit_fulltext_write(self, grant)
}

///|
async fn FulltextWriteOperation::submit_fulltext_write(
  operation : FulltextWriteOperation,
  self : Fulltext,
  grant : Authorization,
) -> FulltextWriteReport {
  guard !operation.running && operation.result is None else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE)
  }
  let plan = operation.plan
  self.require_fulltext_preview(plan, grant)
  operation.running = true
  defer {
    operation.running = false
  }
  let client = self.library.client
  let library_url = "http://\{client.service}/api/\{plan.library.api_path()}"
  let headers : @http.Headers = {
    "Zotero-Server-ID": plan.server_id.0,
    "Zotero-API-Version": "3",
    "Zotero-API-Key": grant.key,
    "Content-Type": "application/json",
  }
  let (url, verb) = if plan.condition is Some(version) {
    headers["If-Unmodified-Since-Version"] = version.0.to_string()
    (library_url + "/fulltext", @http.Post)
  } else {
    (
      library_url + "/items/" + plan.rows[0].update.key.0 + "/fulltext",
      @http.Put,
    )
  }
  let request : Request = {
    url,
    operation: FULLTEXT_WRITE,
    headers,
    require_instance_on_success: true,
  }
  let (report, recover) = client.dispatch(request, None, () => {
    with_submission_gate(plan.server_id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      if client.remaining() > 0 {
        return None
      }
      guard client.attachment_write_server().server_id.0 == plan.server_id.0 else {
        raise diagnostic(InstanceChanged, operation=FULLTEXT_WRITE)
      }
      let outcomes = []
      let send = []
      let library_ids = plan.rows.map(row => row.library_id)
      for index, row in plan.rows {
        let (library_id, outcome) = self.fulltext_write_revalidate(row)
        library_ids.push(library_id)
        outcomes.push(outcome)
        if outcome is None {
          send.push(index)
        }
      }
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      if plan.library is Personal &&
        fulltext_library_ids_disagree(library_ids.iter()) {
        let ClientError(failure) = diagnostic(
          LibraryMismatch,
          operation=FULLTEXT_WRITE,
          status=200,
        )
        let blocked = Array::make(
          plan.rows.length(),
          Some(NotDispatched(failure)),
        )
        return Some((plan.fulltext_write_report(None, blocked), false))
      }
      if send.is_empty() {
        return Some((plan.fulltext_write_report(None, outcomes), false))
      }
      operation.send_fulltext_write(grant, request, verb, send, outcomes)
    })
  })
  operation.result = Some(report)
  if @async.is_being_cancelled() {
    @async.pause()
  }
  let result = if recover {
    operation.check_fulltext_write(report)
  } else {
    report
  }
  operation.result = Some(result)
  result
}

///|
fn FulltextWritePreview::fulltext_write_report(
  self : FulltextWritePreview,
  library_version : LibraryVersion?,
  outcomes : Array[FulltextWriteOutcome?],
) -> FulltextWriteReport {
  {
    library_version,
    entries: ReadOnlyArray::from_array(
      self.rows.mapi((index, row) => {
        key: row.update.key,
        outcome: outcomes[index].unwrap(),
        check: NotChecked,
      }),
    ),
  }
}

///|
fn Fulltext::require_fulltext_preview(
  self : Fulltext,
  plan : FulltextWritePreview,
  grant : Authorization,
) -> Unit raise ClientError {
  let client = self.library.client
  guard plan.library.same_library(self.library.target_id()) else {
    raise diagnostic(LibraryMismatch, operation=FULLTEXT_WRITE)
  }
  guard physical_equal(client, plan.fulltext.library.client) &&
    client.service == grant.service &&
    plan.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=FULLTEXT_WRITE)
  }
  guard !plan.server_id.0.contains(grant.key) &&
    !(plan.library is Group(id) && id.0.to_string().contains(grant.key)) &&
    plan.rows.iter().all(row => !row.update.key.0.contains(grant.key)) else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE)
  }
}

///|
async fn Fulltext::fulltext_write_revalidate(
  self : Fulltext,
  original : FulltextWriteRow,
) -> (String?, FulltextWriteOutcome?) {
  if original.disposition is Blocked(failure) {
    return (None, Some(NotDispatched(failure)))
  }
  let mut different_target = false
  let current = self.fulltext_write_read(original.update, accept_target=now => {
    different_target = original.library_id != Some(now.record_library_id()) ||
      !(original.observed is Some((old, _)) &&
      old.version.0 == now.version.0 &&
      same_fulltext_write_target(old, now))
    !different_target
  })
  let id = current.library_id
  if different_target {
    return (id, Some(TargetChanged))
  }
  if current.disposition is Blocked(failure) {
    return (id, Some(NotDispatched(failure)))
  }
  if current.disposition is Identical {
    return (id, Some(Skipped))
  }
  guard original.observed is Some((_, before)) &&
    current.observed is Some((_, after)) &&
    same_fulltext_write_cache(before, after) else {
    return (id, Some(TargetChanged))
  }
  (id, None)
}

///|
fn same_fulltext_write_target(old : Item, now : Item) -> Bool {
  guard old.raw is { "data": Object(before), .. } &&
    now.raw is { "data": Object(after), .. } else {
    return false
  }
  ["linkMode", "contentType", "parentItem", "filename", "path", "url"]
  .iter()
  .all(field => before.get(field) == after.get(field))
}

///|
fn same_fulltext_write_cache(
  before : FulltextResult,
  after : FulltextResult,
) -> Bool {
  match (before, after) {
    (
      Unavailable({ reason: CacheMiss, .. }),
      Unavailable({ reason: CacheMiss, .. }),
    ) => true
    (Read(old), Read(now)) =>
      old.fulltext_version.0 == now.fulltext_version.0 &&
      old.content == now.content &&
      old.indexed_chars == now.indexed_chars &&
      old.total_chars == now.total_chars &&
      old.indexed_pages == now.indexed_pages &&
      old.total_pages == now.total_pages
    _ => false
  }
}

///|
fn FulltextUpdate::fulltext_payload(
  self : FulltextUpdate,
  include_key : Bool,
) -> Json {
  let fields : Map[String, Json] = { "content": Json::string(self.content) }
  if include_key {
    fields["key"] = Json::string(self.key.0)
  }
  for
    (name, value) in [
      ("indexedChars", self.indexed_chars),
      ("totalChars", self.total_chars),
      ("indexedPages", self.indexed_pages),
      ("totalPages", self.total_pages),
    ] {
    if value is Some(n) {
      fields[name] = Json::number(n.to_double(), repr=n.to_string())
    }
  }
  Json::object(fields)
}

///|
async fn FulltextWriteOperation::send_fulltext_write(
  self : FulltextWriteOperation,
  grant : Authorization,
  request : Request,
  verb : @http.RequestMethod,
  send : Array[Int32],
  outcomes : Array[FulltextWriteOutcome?],
) -> (FulltextWriteReport, Bool)? {
  let plan = self.plan
  let client = plan.fulltext.library.client
  let id = plan.server_id
  let body = if verb is Post {
    Json::array(
      send.map(index => plan.rows[index].update.fulltext_payload(true)),
    )
  } else {
    plan.rows[send[0]].update.fulltext_payload(false)
  }
  let bytes = @utf8.encode(body.stringify())
  request.headers["Content-Length"] = bytes.length().to_string()
  let mut dispatched = false
  let mut status = None
  let mut recover = true
  fn unknown(reason : Reason, status : Int32?) -> FulltextWriteReport {
    let ClientError(failure) = diagnostic(
      reason,
      status?,
      operation=FULLTEXT_WRITE,
    )
    for index in send {
      outcomes[index] = Some(Unknown(failure))
    }
    let snapshot = plan.fulltext_write_report(None, outcomes)
    self.result = Some(snapshot)
    snapshot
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
      raise diagnostic(AuthRequired, operation=FULLTEXT_WRITE)
    }
    if !grant.remember {
      grant.used.val = true
    }
    dispatched = true
    mark_submission_dispatched(id)
    ignore(unknown(Connection, None))
    (wire.start)()
    (wire.write)(bytes)
    let reply = (wire.response)()
    status = Some(reply.status)
    let identity = reply.headers.get("Zotero-Server-ID")
    let delay = if identity is Some(actual) && actual != id.0 {
      None
    } else {
      client.record_cooldown(reply)
    }
    let receipt = reply.classify_fulltext_write(id, verb is Post, delay)
    recover = receipt.recover
    for index in send {
      outcomes[index] = Some(receipt.outcome)
    }
    let version = if receipt.version is Some(version) {
      match verb {
        Put => {
          outcomes[send[0]] = Some(Written)
          Some(version)
        }
        Post => {
          ignore(unknown(Connection, status))
          let ClientError(invalid) = diagnostic(
            InvalidResponse,
            status?,
            operation=FULLTEXT_WRITE,
          )
          let body = (wire.read)()
          for index in send {
            outcomes[index] = Some(Unknown(invalid))
          }
          if plan.decode_fulltext_write(body, send, outcomes) {
            Some(version)
          } else {
            None
          }
        }
        _ => None
      }
    } else {
      None
    }
    Some((plan.fulltext_write_report(version, outcomes), recover))
  }) catch {
    e => {
      if !dispatched {
        if @async.is_being_cancelled() || e is ClientError(_) {
          raise e
        }
        raise diagnostic(transport_reason(e), status?, operation=FULLTEXT_WRITE)
      }
      let snapshot = unknown(transport_reason(e), status)
      if @async.is_being_cancelled() {
        raise e
      }
      Some((snapshot, recover))
    }
  }
}
