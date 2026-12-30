///|
/// Evidence for one original target. An unknown response does not establish
/// that the update failed or authorize another attempt.
///
/// ```mbt check
/// test {
///   let saved = (outcome : @zotctl.ItemUpdateOutcome) => outcome is Updated(_)
///   ignore(saved)
/// }
/// ```
pub enum ItemUpdateOutcome {
  Updated(ObjectVersion)
  Unchanged
  Missing(Failure)
  Conflict(Failure)
  Rejected(Failure)
  NotAttempted
  Unknown(Failure)
}

///|
/// One result in the original selection order.
///
/// ```mbt check
/// test {
///   let key = (row : @zotctl.ItemUpdateResult) => row.key.0
///   ignore(key)
/// }
/// ```
pub struct ItemUpdateResult {
  index : Int32
  key : ItemKey
  original_version : ObjectVersion?
  outcome : ItemUpdateOutcome
  check : ItemUpdateCheck
}

///|
/// A snapshot of a strict update attempt. `dispatched` means at least one
/// POST might have reached the service. `has_batch_results` distinguishes
/// confirmed per-item results or possible writes from request-level refusals.
/// Both can be false before submission.
///
/// ```mbt check
/// test {
///   let count = (report : @zotctl.ItemUpdateReport) => {
///     if report.has_batch_results {
///       report.entries.length()
///     } else {
///       0
///     }
///   }
///   ignore(count)
/// }
/// ```
pub struct ItemUpdateReport {
  server_id : ServerId
  library : LibraryId
  dispatched : Bool
  has_batch_results : Bool
  entries : ReadOnlyArray[ItemUpdateResult]
}

///|
/// A bound, one-shot strict update attempt.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.ItemUpdatePreview) => plan.operation()
///   ignore(bind)
/// }
/// ```
struct ItemUpdateOperation {
  plan : ItemUpdatePreview
  outcomes : Array[ItemUpdateOutcome]
  checks : Array[ItemUpdateCheck]
  unchanged_receipts : Set[Int32]
  relationship_receipts : Map[String, (Item, Item)]
  mut import_receipt_version : Int64?
  mut import_cooldown_client : Client?
  mut redactions : ItemUpdateRedactions?
  mut started : Bool
  mut dispatched : Bool
  mut has_batch_results : Bool
  mut highest_library_version : Int64
}

///|
/// Prepare an attempt without sending requests or acquiring a grant.
///
/// ```mbt check
/// test {
///   let bind = (plan : @zotctl.ItemUpdatePreview) => plan.operation().report()
///   ignore(bind)
/// }
/// ```
pub fn ItemUpdatePreview::operation(
  self : ItemUpdatePreview,
) -> ItemUpdateOperation {
  let outcomes : Array[ItemUpdateOutcome] = self.entries
    .iter()
    .map(entry => {
      match entry.failure {
        Some(f) if f.reason is NotFound => ItemUpdateOutcome::Missing(f)
        Some(f) => ItemUpdateOutcome::Rejected(f)
        None => ItemUpdateOutcome::NotAttempted
      }
    })
    .to_array()
  {
    plan: self,
    outcomes,
    checks: self.rows.map(_ => NotChecked),
    unchanged_receipts: Set([]),
    relationship_receipts: Map([]),
    import_receipt_version: None,
    import_cooldown_client: None,
    redactions: None,
    started: false,
    dispatched: false,
    has_batch_results: false,
    highest_library_version: 0L,
  }
}

///|
/// Query the latest evidence, including after cancellation. The returned
/// snapshot does not change as the attempt progresses.
///
/// ```mbt check
/// test {
///   let query = (op : @zotctl.ItemUpdateOperation) => op.report()
///   ignore(query)
/// }
/// ```
pub fn ItemUpdateOperation::report(
  self : ItemUpdateOperation,
) -> ItemUpdateReport {
  let entries = []
  for position in 0..<self.plan.entries.length() {
    let entry = self.plan.entries[position]
    entries.push({
      index: entry.index,
      key: entry.key,
      original_version: self.plan.rows[position].map(row => row.item.version),
      outcome: self.outcomes[position],
      check: self.checks[position],
    })
  }
  {
    server_id: self.plan.server_id,
    library: self.plan.library,
    dispatched: self.dispatched,
    has_batch_results: self.has_batch_results,
    entries: ReadOnlyArray::from_array(entries),
  }
}

///|
/// Revalidate and execute a preview with explicit authorization. Write
/// requests are not retried after dispatch. A remembered grant can serve
/// multiple batches. If a batch needs a fresh grant, only the caller's
/// explicitly supplied callback may obtain it.
///
/// ```mbt check
/// test {
///   let send = async fn(
///     op : @zotctl.ItemUpdateOperation,
///     grant : @zotctl.Authorization,
///   ) {
///     op.submit(grant~)
///   }
///   ignore(send)
/// }
/// ```
pub async fn ItemUpdateOperation::submit(
  self : ItemUpdateOperation,
  grant? : Authorization,
  authorize? : async () -> Authorization,
) -> ItemUpdateReport {
  guard !self.started && !(self.plan.kind is ImportMembership(_)) else {
    raise diagnostic(InputError, operation=ITEM_UPDATE)
  }
  self.started = true
  let pending = []
  for position, row in self.plan.rows {
    if row is Some(row) && !row.changed.is_empty() {
      pending.push((position, row))
    }
  }
  let mut available = grant
  for start = 0; start < pending.length(); start = start + 50 {
    self.invalidate_skipped_bibliography_evidence()
    let batch = pending[start:(start + 50).min(pending.length())].to_owned()
    let (ready, grant) = match available {
      Some(grant) if !grant.used.val => (batch, grant)
      _ => {
        let info = self.plan.items.library.client.attachment_write_server()
        let (ready, blocked) = self.revalidate_bibliography_rows(batch, info)
        for (position, outcome) in blocked {
          self.outcomes[position] = outcome
        }
        if ready.is_empty() {
          self.check_bibliography_batch(batch)
          if self.dispatched {
            self.recheck_skipped_bibliographies()
            self.confirm_membership_before_result()
          }
          continue
        }
        if self.plan.kind.is_direct_relationship() {
          self.recheck_update_preflight(info, verify_tag_schema=true)
          // A proved skip before permission cannot stand in for the post-permission read.
          self.invalidate_skipped_bibliography_evidence()
        }
        guard authorize is Some(acquire) else {
          raise diagnostic(AuthRequired, operation=ITEM_UPDATE)
        }
        let grant = acquire()
        available = Some(grant)
        (ready, grant)
      }
    }
    let interrupted = self.submit_bibliography_batch(ready, grant)
    if @async.is_being_cancelled() {
      @async.pause()
    }
    if self.plan.kind.is_direct_relationship() &&
      interrupted is Err(f) &&
      ready.iter().all(pair => self.outcomes[pair.0] is Rejected(_)) {
      raise ClientError(f)
    }
    self.check_bibliography_batch(batch)
    if interrupted is Err(f) {
      raise ClientError(f)
    }
    for (position, _) in batch {
      if self.outcomes[position]
        is Rejected({ reason: AuthRequired | ReadOnly, .. } as f) {
        raise ClientError(f)
      }
    }
  }
  if !self.dispatched {
    self.invalidate_skipped_bibliography_evidence()
    self.recheck_skipped_bibliographies()
    self.confirm_membership_before_result()
  }
  self.report()
}

///|
async fn ItemUpdateOperation::recheck_update_preflight(
  self : ItemUpdateOperation,
  info : ServerInfo,
  verify_tag_schema~ : Bool,
) -> Unit {
  if self.plan.kind is DirectTags(_) {
    self.recheck_skipped_bibliographies(tag_info=info)
    if verify_tag_schema {
      self.confirm_tag_schema(info)
    }
  } else {
    self.recheck_skipped_bibliographies()
    self.confirm_membership_before_result()
  }
}

///|
async fn ItemUpdateOperation::confirm_membership_before_result(
  self : ItemUpdateOperation,
) -> Unit {
  if self.plan.kind is DirectMembership(binding) {
    errdefer self.invalidate_skipped_bibliography_evidence()
    binding.confirm()
  }
}

///|
fn ItemUpdateOperation::invalidate_skipped_bibliography_evidence(
  self : ItemUpdateOperation,
) -> Unit {
  // An earlier read cannot prove that a skip is safe in a new preflight.
  for position, row in self.plan.rows {
    guard row is Some(row) && row.changed.is_empty() else { continue }
    self.outcomes[position] = NotAttempted
    self.checks[position] = NotChecked
  }
}

///|
async fn ItemUpdateOperation::recheck_skipped_bibliographies(
  self : ItemUpdateOperation,
  tag_info? : ServerInfo,
) -> Unit {
  let plan = self.plan
  let skipped = []
  for position, row in plan.rows {
    if row is Some(row) && row.changed.is_empty() {
      skipped.push((position, row))
    }
  }
  if skipped.is_empty() {
    return
  }
  let info = match tag_info {
    Some(info) => info
    None => plan.items.library.client.attachment_write_server()
  }
  for (position, row) in skipped {
    let key = row.item.key
    self.outcomes[position] = try {
      let current = plan.read_update_target(key)
      if plan.kind is DirectTags(binding) {
        self.confirm_tag_parent(binding, row.item.key)
        plan.items.validate_tag_replay(current, info)
      }
      let intent = plan.kind.matches_intent(row, current)
      let retained = row.retained_matches(
        current,
        direct_tags=plan.kind is DirectTags(_),
      )
      self.checks[position] = Current(current.version, intent, retained)
      if current.version.0 == row.item.version.0 && intent && retained {
        Unchanged
      } else {
        let ClientError(f) = diagnostic(
          VersionConflict,
          operation=ITEM_UPDATE,
          item_key=key,
        )
        Conflict(f)
      }
    } catch {
      ClientError(f) if f.reason is NotFound => {
        self.checks[position] = Absent
        Missing(f)
      }
      ClientError(f) if (
          plan.kind.is_direct_relationship() && malformed_membership_snapshot(f)
        ) ||
        (plan.kind is DirectTags(_) && f.reason is InputError) => {
        self.checks[position] = CheckFailed(f)
        Rejected(f)
      }
      ClientError(f) if plan.kind is DirectTags(_) &&
        f.reason is VersionConflict => {
        self.checks[position] = CheckFailed(f)
        Conflict(f)
      }
      e => raise e
    }
  }
}

///|
async fn ItemUpdateOperation::submit_bibliography_batch(
  self : ItemUpdateOperation,
  pending : Array[(Int32, ItemUpdateRow)],
  grant : Authorization,
) -> Result[Unit, Failure] {
  let plan = self.plan
  let client = plan.items.library.client
  let id = plan.server_id
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation=ITEM_UPDATE)
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation=ITEM_UPDATE)
  }
  let path = plan.library.collection_api_path(plan.actual_library)
  let request : Request = {
    url: client.url + path + "/items",
    operation: ITEM_UPDATE,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
    },
  }
  client.dispatch(request, None, () => {
    self.invalidate_skipped_bibliography_evidence()
    with_submission_gate(id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      if plan.kind is DirectTags(binding) {
        self.check_tag_grant(binding, pending, path, grant)
      } else {
        guard !id.0.contains(grant.key) &&
          pending.iter().all(pair => !pair.1.item.key.0.contains(grant.key)) else {
          raise diagnostic(InputError, operation=ITEM_UPDATE)
        }
      }
      if plan.kind is DirectMembership(binding) {
        guard !path.contains(grant.key) &&
          binding.proof
          .iter()
          .all(row => {
            !row.key.0.contains(grant.key) && !row.name.contains(grant.key)
          }) &&
          pending
          .iter()
          .all(pair => {
            guard pair.1.explicit.get("collections") is Some(Array(wanted)) else {
              return false
            }
            wanted
            .iter()
            .all(value => value is String(key) && !key.contains(grant.key))
          }) else {
          raise diagnostic(InputError, operation=COLLECTION_MEMBERSHIP)
        }
      }
      let info = client.attachment_write_server()
      let (send, blocked) = self.revalidate_bibliography_rows(pending, info)
      self.recheck_update_preflight(info, verify_tag_schema=!send.is_empty())
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      for (position, outcome) in blocked {
        self.outcomes[position] = outcome
      }
      if send.is_empty() {
        return Some(Ok(()))
      }
      let bytes = update_batch_payload(send)
      request.headers["Content-Length"] = bytes.length().to_string()
      self.send_bibliography_batch(request, bytes, send, grant)
    })
  })
}

///|
async fn ItemUpdateOperation::revalidate_bibliography_rows(
  self : ItemUpdateOperation,
  pending : Array[(Int32, ItemUpdateRow)],
  info : ServerInfo,
) -> (Array[(Int32, ItemUpdateRow)], Array[(Int32, ItemUpdateOutcome)]) {
  let plan = self.plan
  let client = plan.items.library.client
  let bibliography = match plan.kind {
    BibliographyFields(patch) => Some((patch, client.schema_at(info)))
    DirectMembership(binding) => {
      binding.confirm()
      None
    }
    DirectTags(_) => None
    ImportMembership(_) => abort("use import update preflight")
  }
  let send = []
  let blocked : Array[(Int32, ItemUpdateOutcome)] = []
  for (position, row) in pending {
    let key = row.item.key
    let now = plan.read_update_target(key) catch {
      ClientError(f) if f.reason is NotFound => {
        blocked.push((position, ItemUpdateOutcome::Missing(f)))
        continue
      }
      ClientError(f) if plan.kind.is_direct_relationship() &&
        malformed_membership_snapshot(f) => {
        blocked.push((position, ItemUpdateOutcome::Rejected(f)))
        continue
      }
      e => raise e
    }
    let ClientError(conflict) = diagnostic(
      VersionConflict,
      operation=ITEM_UPDATE,
      item_key=key,
    )
    if now.version.0 != row.item.version.0 ||
      !row.retained_matches(
        now,
        include_explicit=true,
        direct_tags=plan.kind is DirectTags(_),
      ) {
      blocked.push((position, ItemUpdateOutcome::Conflict(conflict)))
      continue
    }
    if plan.kind is DirectTags(binding) {
      self.confirm_tag_parent(binding, key) catch {
        ClientError(f) if f.reason is VersionConflict => {
          blocked.push((position, ItemUpdateOutcome::Conflict(f)))
          continue
        }
        ClientError(f) if f.reason is InputError => {
          blocked.push((position, ItemUpdateOutcome::Rejected(f)))
          continue
        }
        e => raise e
      }
      plan.items.validate_tag_replay(now, info) catch {
        ClientError(f) if f.reason is InputError => {
          blocked.push((position, ItemUpdateOutcome::Rejected(f)))
          continue
        }
        e => raise e
      }
      send.push((position, row))
      continue
    }
    if bibliography is Some((patch, schema)) {
      let (_, revalidated) = preview_bibliography_row(now, patch, schema) catch {
        ClientError(f) if f.reason is InputError => {
          blocked.push((position, ItemUpdateOutcome::Rejected(f)))
          continue
        }
        e => raise e
      }
      if !same_update_json(
          Json::object(row.changed),
          Json::object(revalidated.changed),
        ) ||
        !same_update_json(
          Json::object(row.explicit),
          Json::object(revalidated.explicit),
        ) {
        blocked.push((position, ItemUpdateOutcome::Conflict(conflict)))
        continue
      }
    }
    if plan.kind is DirectMembership(_) && now.data is Bibliography(_) {
      let rules = validate_membership_bibliography(now, client.schema_at(info)) catch {
        ClientError(f) if f.reason is InputError => {
          blocked.push((position, ItemUpdateOutcome::Rejected(f)))
          continue
        }
        e => raise e
      }
      send.push((position, { ..row, rules: Some(rules), }))
      continue
    }
    send.push((position, row))
  }
  (send, blocked)
}

///|
fn update_batch_payload(rows : Array[(Int32, ItemUpdateRow)]) -> Bytes {
  @utf8.encode(
    Json::array(
      rows.map(pair => {
        let (_, row) = pair
        let data = row.changed.copy()
        data["key"] = Json::string(row.item.key.0)
        let v = row.item.version.0
        data["version"] = Json::number(v.to_double(), repr=v.to_string())
        Json::object(data)
      }),
    ).stringify(),
  )
}

///|
async fn ItemUpdateOperation::send_bibliography_batch(
  self : ItemUpdateOperation,
  request : Request,
  bytes : Bytes,
  pending : Array[(Int32, ItemUpdateRow)],
  grant : Authorization,
  transport_client? : Client,
) -> Result[Unit, Failure]? {
  let client = transport_client.unwrap_or(self.plan.items.library.client)
  let operation = request.operation
  let mut dispatched = false
  let mut status = None
  fn unknown(reason : Reason, delay : BigInt?) -> Failure {
    let ClientError(failure) = diagnostic(reason, operation~, status?, delay?)
    for (position, _) in pending {
      self.outcomes[position] = Unknown(failure)
    }
    failure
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
    guard !grant.used.val else { raise diagnostic(AuthRequired, operation~) }
    if !grant.remember {
      grant.used.val = true
    }
    mark_submission_dispatched(self.plan.server_id)
    dispatched = true
    self.dispatched = true
    let previous_batch_results = self.has_batch_results
    self.has_batch_results = true
    ignore(unknown(Connection, None))
    (wire.start)()
    (wire.write)(bytes)
    let reply = (wire.response)()
    status = Some(reply.status)
    if reply.has_creation_report(self.plan.server_id) {
      ignore(unknown(Connection, None))
      let parsed = { ..reply, body: (wire.read)(), }
      ignore(unknown(InvalidResponse, None))
      if self.decode_bibliography_batch(parsed, pending, operation~)
        is Err(reason) {
        let ClientError(f) = diagnostic(reason, operation~, status?)
        return Some(Err(f))
      }
    } else if self.plan.update_request_refusal(reply) is Some(reason) {
      self.has_batch_results = previous_batch_results
      let ClientError(failure) = diagnostic(reason, operation~, status?)
      for (position, _) in pending {
        self.outcomes[position] = Rejected(failure)
      }
      if self.plan.kind.is_direct_relationship() {
        return Some(Err(failure))
      }
    } else {
      let delay = client.record_cooldown(reply)
      let reason : Reason = match reply.headers.get("Zotero-Server-ID") {
        Some(id) if id != self.plan.server_id.0 => InstanceChanged
        _ if reply.status is (200..<300) => InvalidResponse
        _ => HttpError
      }
      return Some(Err(unknown(reason, delay)))
    }
    Some(Ok(()))
  }) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      if e is ClientError(_) {
        raise e
      }
      if !dispatched {
        raise diagnostic(transport_reason(e), operation~, status?)
      }
      Some(Err(unknown(transport_reason(e), None)))
    }
  }
}

///|
fn ItemUpdatePreview::update_request_refusal(
  self : ItemUpdatePreview,
  reply : Reply,
) -> Reason? {
  let source = reply.headers.get("Zotero-Server-ID")
  if self.kind.is_direct_relationship() {
    if reply.status == 401 && source is None {
      return Some(AuthRequired)
    }
    guard source == Some(self.server_id.0) else { return None }
    return match reply.status {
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
  guard source == Some(self.server_id.0) else { return None }
  match reply.status {
    401 => Some(AuthRequired)
    403 => Some(ReadOnly)
    _ => None
  }
}

///|
fn ItemUpdateOperation::decode_bibliography_batch(
  self : ItemUpdateOperation,
  reply : Reply,
  pending : Array[(Int32, ItemUpdateRow)],
  operation~ : String,
) -> Result[Unit, Reason] {
  let doc = parse_creation_report(reply.body) catch {
    _ => return Err(InvalidResponse)
  }
  guard creation_report_maps(doc, reply) is Some(maps) else {
    return Err(InvalidResponse)
  }
  let library_version = collection_version(reply, operation) catch {
    _ => return Err(InvalidResponse)
  }
  guard library_version > 0L &&
    pending.iter().all(pair => pair.1.item.version.0 <= library_version) else {
    return Err(InvalidResponse)
  }
  if self.plan.library is Group(_) ||
    (self.plan.actual_library is Some(user) && user > 0L) {
    guard library_version >= self.highest_library_version else {
      return Err(InvalidResponse)
    }
    self.highest_library_version = library_version
  }
  let minimum = match self.plan.kind {
    ImportMembership(snapshot) => snapshot.version.0
    _ => 0L
  }
  guard library_version >= minimum else { return Err(InvalidResponse) }
  if self.plan.kind is ImportMembership(_) {
    self.import_receipt_version = Some(library_version)
  }
  let library_conflicts = if self.plan.kind
    is (DirectTags(_) | ImportMembership(_)) {
    tag_receipt_library_conflicts(maps.successful, pending)
  } else {
    Set([])
  }
  let disputed = disputed_bibliography_receipts(maps, pending)
  for ordinal, pair in pending {
    let (position, row) = pair
    let i = ordinal.to_string()
    if library_conflicts.contains(row.item.key.0) {
      let ClientError(f) = diagnostic(
        LibraryMismatch,
        operation=if self.plan.kind is DirectTags(_) {
          TAG_MEMBERSHIP
        } else {
          operation
        },
        status=reply.status,
        item_key=row.item.key,
      )
      self.outcomes[position] = Unknown(f)
      continue
    }
    if disputed.contains(row.item.key.0) {
      continue
    }
    if maps.unchanged.get(i) is Some(claim) {
      if claim == Json::string(row.item.key.0) &&
        !maps.failed.contains(i) &&
        !maps.success.contains(i) &&
        !maps.successful.contains(i) {
        self.unchanged_receipts.insert(position)
      }
      continue
    }
    if maps.failed.get(i) is Some(error) {
      guard !maps.success.contains(i) &&
        !maps.successful.contains(i) &&
        error is { "key": String(key), "code": code, "message": String(_), .. } &&
        key == row.item.key.0 &&
        decimal(code.stringify()) is Some(status) &&
        status is (400..<600) else {
        continue
      }
      let reason : Reason = match status {
        404 => NotFound
        412 => VersionConflict
        401 => AuthRequired
        403 => ReadOnly
        _ => HttpError
      }
      let ClientError(failure) = diagnostic(
        reason,
        status~,
        operation~,
        item_key=row.item.key,
      )
      self.outcomes[position] = match status {
        404 => Missing(failure)
        412 => Conflict(failure)
        401 | 403 => Rejected(failure)
        _ => Unknown(failure)
      }
      continue
    }
    guard maps.success.get(i) == Some(Json::string(row.item.key.0)) &&
      maps.successful.get(i) is Some(raw) else {
      continue
    }
    let now = decode_item(raw, self.plan.server_id, library=self.plan.library) catch {
      _ => continue
    }
    guard now.key.0 == row.item.key.0 &&
      now.record_library_id() == row.item.record_library_id() &&
      now.version.0 > row.item.version.0 &&
      now.version.0 > minimum &&
      now.version.0 <= library_version &&
      self.plan.kind.matches_intent(row, now) &&
      (if self.plan.kind is ImportMembership(_) {
        row.retained_import_fields(now)
      } else {
        row.retained_matches(now, direct_tags=self.plan.kind is DirectTags(_))
      }) else {
      continue
    }
    if self.plan.kind is (DirectTags(_) | ImportMembership(_)) {
      self.relationship_receipts[row.item.key.0] = (row.item, now)
    }
    self.outcomes[position] = Updated(now.version)
  }
  if !library_conflicts.is_empty() {
    Err(LibraryMismatch)
  } else {
    Ok(())
  }
}

///|
fn disputed_bibliography_receipts(
  maps : CreationReportMaps,
  pending : Array[(Int32, ItemUpdateRow)],
) -> Set[String] {
  let disputed : Set[String] = Set([])
  for partition in [maps.successful, maps.success, maps.unchanged, maps.failed] {
    for ordinal, claim in partition {
      let expected = decimal(ordinal)
        .bind(index => pending.get(index))
        .map(pair => pair.1.item.key.0)
      let claimed = match claim {
        String(key) | { "key": String(key), .. } => Some(key)
        _ => None
      }
      let canonical = decimal(ordinal).map(index => index.to_string()) ==
        Some(ordinal)
      if (!canonical || expected is None || claimed != expected) &&
        claimed is Some(key) {
        disputed.insert(key)
      }
      if (!canonical || claimed != expected) && expected is Some(key) {
        disputed.insert(key)
      }
      if claim is { "data": { "key": nested, .. }, .. } &&
        claimed.map(Json::string) != Some(nested) {
        if nested is String(key) {
          disputed.insert(key)
        }
        if claimed is Some(key) {
          disputed.insert(key)
        }
        if expected is Some(key) {
          disputed.insert(key)
        }
      }
    }
  }
  disputed
}
