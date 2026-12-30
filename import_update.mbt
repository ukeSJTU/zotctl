///|
const IMPORT_UPDATE = "items.import.update"

///|
/// Remove evidence that would expose an authorization or write token.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let filter = (check : @zotctl.ItemUpdateCheck) => {
///     check.filter_import_evidence(_ => false)
///   }
///   ignore(filter)
/// }
/// ```
#internal(internal, "for import report sanitization only")
pub fn ItemUpdateCheck::filter_import_evidence(
  self : ItemUpdateCheck,
  allowed : (String) -> Bool,
) -> ItemUpdateCheck? {
  match self {
    NotChecked => None
    CheckFailed(failure) =>
      Some(CheckFailed(failure.filter_import_evidence(allowed)))
    other => Some(other)
  }
}

///|
/// A strict import append bound to the original bibliography and version.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let patch = (append : @zotctl.ImportAppend) => append.patch()
///   ignore(patch)
/// }
/// ```
struct ImportAppend {
  row : ItemUpdateRow
  collection : CollectionKey?
  tags : Array[String]
}

///|
/// Copy the explicit additions and the original object version for review.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let additions = (append : @zotctl.ImportAppend) => append.additions()
///   ignore(additions)
/// }
/// ```
#internal(internal, "for the import planning package")
pub fn ImportAppend::additions(
  self : ImportAppend,
) -> (ObjectVersion, CollectionKey?, Array[String]) {
  (self.row.item.version, self.collection, self.tags.copy())
}

///|
/// Copy the patch for preview, without exposing the original bibliography.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let patch : (@zotctl.ImportAppend) -> Json = append => append.patch()
///   ignore(patch)
/// }
/// ```
#internal(internal, "for the import planning package")
pub fn ImportAppend::patch(self : ImportAppend) -> Json {
  let encoded = update_batch_payload([(0, self.row)])
  let parsed = parse_creation_report(encoded) catch { _ => panic() }
  guard parsed is Array([patch]) else { panic() }
  patch
}

///|
/// Prepare an append using the original scanned bibliography. A no-op
/// has no patch. No authorization or additional request is made here.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let plan = (snapshot : @zotctl.ImportSnapshot, item : @zotctl.Item) => {
///     snapshot.plan_import_append(item, ["Reading"])
///   }
///   ignore(plan)
/// }
/// ```
#internal(internal, "for the import planning package")
pub fn ImportSnapshot::plan_import_append(
  self : ImportSnapshot,
  item : Item,
  tags : ArrayView[String],
  collection? : CollectionKey,
) -> ImportAppend? raise ClientError {
  let invalid = diagnostic(
    InputError,
    operation=IMPORT_UPDATE,
    item_key=item.key,
  )
  guard self.schema is Some(schema) &&
    item.data is Bibliography(_) &&
    item.server_id.0 == self.server_id.0 &&
    item.library.same_library(self.library) &&
    (
      !(self.library is Personal) ||
      Some(keyed_item_library(item)) == self.user_id
    ) &&
    self.versions.get(item.key.0) == Some(item.version.0) &&
    self.witnessed_import_item(item) else {
    raise invalid
  }
  let raw = @json.parse(item.raw.stringify(), preserve_number_repr=true) catch {
    _ => raise invalid
  }
  let item = { ..item, raw, }
  guard raw is { "data": Object(fields), .. } &&
    fields.get("parentItem") is (None | Some(False)) &&
    fields.get("deleted") is (None | Some(False)) else {
    raise invalid
  }
  let collection_keys = fields
    .get("collections")
    .bind(value => Some(bibliography_collections(value)) catch { _ => None })
  let added_tags = []
  let changed = Map([])
  if !tags.is_empty() {
    guard fields.get("tags") is Some(Array(before)) else { raise invalid }
    let names = Set([])
    for tag in before {
      if tag is Object(parts) &&
        parts.get("tag") is Some(String(name)) &&
        (
          parts.get("type") is None ||
          parts.get("type").bind(bibliography_tag_type) is Some(_)
        ) {
        names.insert(name)
      }
    }
    for name in tags {
      if names.insert_and_check(name) {
        guard is_item_tag_name(name) else { raise invalid }
        added_tags.push(name)
      }
    }
    if !added_tags.is_empty() {
      let additions : Array[Json] = added_tags.map(name => { "tag": name })
      changed["tags"] = Json::array([..before, ..additions])
    }
  }
  if collection is Some(key) {
    guard self.contains_collection(key) &&
      collection_keys is Some(_) &&
      fields.get("collections") is Some(Array(collections)) else {
      raise invalid
    }
    let value = Json::string(key.0)
    if !collections.contains(value) {
      changed["collections"] = Json::array([..collections, value])
    }
  }
  guard !changed.is_empty() else { return None }
  guard item.version.0 > 0L &&
    fields.get("tags").bind(direct_tag_types) is Some(_) &&
    collection_keys is Some(_) else {
    raise invalid
  }
  validate_tag_bibliography_replay(item, schema, invalid)
  Some({
    row: { item, explicit: changed, changed, rules: None, },
    collection: collection.filter(_ => changed.contains("collections")),
    tags: added_tags,
  })
}

///|
fn ImportSnapshot::witnessed_import_item(
  self : ImportSnapshot,
  item : Item,
) -> Bool {
  self.records is Some(records) &&
  records.get(item.key.0) is Some(expected) &&
  item.raw is { "data": current, .. } &&
  same_update_json(expected, current)
}

///|
/// Bind a physical batch of original import targets without doing I/O.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let prepare = (
///     snapshot : @zotctl.ImportSnapshot,
///     append : @zotctl.ImportAppend,
///   ) => snapshot.import_update_batch([append])
///   ignore(prepare)
/// }
/// ```
#internal(internal, "for the import execution package")
pub fn ImportSnapshot::import_update_batch(
  self : ImportSnapshot,
  appends : ArrayView[ImportAppend],
) -> ItemUpdateOperation raise ClientError {
  guard appends.length() is (1..<=50) else {
    raise diagnostic(InputError, operation=IMPORT_UPDATE)
  }
  let entries = []
  let rows = []
  let seen = Set([])
  for index, append in appends {
    let row = append.row
    let item = row.item
    guard self.versions.get(item.key.0) == Some(item.version.0) &&
      item.server_id.0 == self.server_id.0 &&
      item.library.same_library(self.library) &&
      (
        !(self.library is Personal) ||
        Some(keyed_item_library(item)) == self.user_id
      ) &&
      self.witnessed_import_item(item) &&
      seen.insert_and_check(item.key.0) else {
      raise diagnostic(InputError, operation=IMPORT_UPDATE)
    }
    entries.push({
      index,
      key: item.key,
      changes: Json::empty_object(),
      failure: None,
    })
    rows.push(Some(row))
  }
  let preview : ItemUpdatePreview = {
    entries: ReadOnlyArray::from_array(entries),
    server_id: self.server_id,
    library: self.library,
    items: self.items,
    actual_library: self.user_id,
    kind: ImportMembership(self),
    rows,
  }
  preview.operation()
}

///|
/// Independently recheck the full library and the original item details before
/// asking a caller for authorization. Submission does a separate recheck.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let check = async fn(batch : @zotctl.ItemUpdateOperation) {
///     batch.revalidate_import_update()
///   }
///   ignore(check)
/// }
/// ```
#internal(internal, "for the import execution package")
pub async fn ItemUpdateOperation::revalidate_import_update(
  self : ItemUpdateOperation,
) -> Unit {
  self.check_import_update(self.plan.items)
}

///|
async fn ItemUpdateOperation::check_import_update(
  self : ItemUpdateOperation,
  items : Items,
) -> Unit {
  guard self.plan.kind is ImportMembership(snapshot) else {
    raise diagnostic(InputError, operation=IMPORT_UPDATE)
  }
  let client = items.library.client
  let info = client.discover_server(strict_instance=true)
  snapshot.check_import_snapshot(
    items,
    Some(client.schema_at(info)),
    operation=IMPORT_UPDATE,
  )
  let preview = { ..self.plan, items, }
  for planned in self.plan.rows {
    let row = planned.unwrap()
    let key = row.item.key
    let drift = diagnostic(
      VersionConflict,
      operation=IMPORT_UPDATE,
      item_key=key,
    )
    let now = preview.read_update_target(key) catch {
      ClientError(f) if f.reason is NotFound || malformed_membership_snapshot(f) =>
        raise drift
      e => raise e
    }
    guard now.version.0 == row.item.version.0 &&
      now.record_library_id() == row.item.record_library_id() &&
      now.raw is { "data": data, .. } &&
      row.item.raw is { "data": original, .. } &&
      same_update_json(data, original) else {
      raise drift
    }
  }
}

///|
/// Submit an import-only update after rechecking the full witnessed library.
/// No create token is sent, and a physical batch is never replayed.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let submit = async fn(
///     batch : @zotctl.ItemUpdateOperation,
///     grant : @zotctl.Authorization,
///   ) {
///     batch.submit_import_update(grant, [], [])
///   }
///   ignore(submit)
/// }
/// ```
#internal(internal, "for the import execution package")
pub async fn ItemUpdateOperation::submit_import_update(
  self : ItemUpdateOperation,
  grant : Authorization,
  grants : ArrayView[Authorization],
  creates : ArrayView[CreateBatchOperation],
) -> Unit {
  guard !self.started && self.plan.kind is ImportMembership(snapshot) else {
    raise diagnostic(InputError, operation=IMPORT_UPDATE)
  }
  self.started = true
  let plan = self.plan
  let client = plan.items.library.client
  let id = plan.server_id
  let allowed = value => {
    grant.allows_import_identifier(value) &&
    grants.iter().all(previous => previous.allows_import_identifier(value)) &&
    creates.iter().all(previous => previous.allows_import_identifier(value))
  }
  let client = client.with_cooldown_privacy(delay => !allowed(delay.to_string()))
  self.import_cooldown_client = Some(client)
  guard grant.service == client.service && grant.server_id.0 == id.0 else {
    raise diagnostic(InstanceChanged, operation=IMPORT_UPDATE)
  }
  let route = plan.library.collection_api_path(plan.actual_library)
  let pending = plan.rows.mapi((index, row) => (index, row.unwrap()))
  guard allowed(route) &&
    allowed(id.0) &&
    snapshot.versions.keys().all(allowed) &&
    pending
    .iter()
    .all(pair => {
      pair.1.changed
      .values()
      .all(value => {
        value is Array(parts) &&
        parts
        .iter()
        .all(part => {
          match part {
            String(name) | { "tag": String(name), .. } => allowed(name)
            _ => false
          }
        })
      })
    }) else {
    raise diagnostic(InputError, operation=IMPORT_UPDATE)
  }
  let bytes = update_batch_payload(pending)
  let request : Request = {
    url: client.url + route + "/items",
    operation: IMPORT_UPDATE,
    require_instance_on_success: true,
    headers: {
      "Zotero-Server-ID": id.0,
      "Zotero-API-Version": "3",
      "Zotero-API-Key": grant.key,
      "Content-Type": "application/json",
      "Content-Length": bytes.length().to_string(),
      "If-Unmodified-Since-Version": snapshot.version.0.to_string(),
    },
  }
  let before = async fn() {
    wait_for_submission(id)
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=IMPORT_UPDATE)
    }
  }
  let library = { ..plan.items.library, client, }
  let mut restarted_after_wait = false
  let interrupted = client.dispatch(request, None, before~, () => {
    with_submission_gate(id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      let mut waited = false
      let observed = {
        ..client,
        wait: ms => {
          waited = true
          (client.wait)(ms)
        },
      }
      let items = { ..library, client: observed, }.items()
      self.check_import_update(items)
      if waited {
        guard !restarted_after_wait else {
          raise diagnostic(InputError, operation=IMPORT_UPDATE)
        }
        restarted_after_wait = true
        return None
      }
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      self.send_bibliography_batch(
        request,
        bytes,
        pending,
        grant,
        transport_client=client,
      )
    })
  })
  if @async.is_being_cancelled() {
    @async.pause()
  }
  if interrupted is Err(failure) &&
    pending.iter().all(pair => self.outcomes[pair.0] is Rejected(_)) {
    raise ClientError(failure)
  }
  let recovery = { ..self, plan: { ..plan, items: library.items(), }, }
  recovery.check_bibliography_batch(pending)
  if interrupted is Err(failure) {
    raise ClientError(failure)
  }
}

///|
/// Continue only if the full library is explained by the confirmed updates in
/// physical order. Confirmed individual outcomes survive a failed checkpoint.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let next = async fn(batch : @zotctl.ItemUpdateOperation) {
///     batch.import_update_checkpoint()
///   }
///   ignore(next)
/// }
/// ```
#internal(internal, "for the import execution package")
pub async fn ItemUpdateOperation::import_update_checkpoint(
  self : ItemUpdateOperation,
) -> ImportSnapshot {
  let operation = IMPORT_UPDATE
  let plan = self.plan
  guard plan.kind is ImportMembership(before) &&
    self.import_receipt_version is Some(receipt) &&
    self.import_cooldown_client is Some(client) else {
    raise diagnostic(InputError, operation~)
  }
  let versions = before.versions.copy()
  let mut expected = before.version.0
  for row in plan.rows {
    let row = row.unwrap()
    expected += 1L
    guard self.relationship_receipts.get(row.item.key.0) is Some((_, saved)) &&
      saved.version.0 == expected else {
      raise diagnostic(VersionConflict, operation~)
    }
    versions[saved.key.0] = expected
  }
  guard expected == receipt else {
    raise diagnostic(VersionConflict, operation~)
  }
  let library = { ..plan.items.library, client, }
  let items = library.items()
  let info = client.discover_server(strict_instance=true)
  let fresh = before.read_import_again(
    items,
    Some(client.schema_at(info)),
    before.user_id,
    operation~,
  )
  guard fresh.version.0 == receipt &&
    import_versions_equal(versions, fresh.versions) &&
    fresh.metadata == before.metadata &&
    before.same_import_records(fresh, except=key => {
      self.relationship_receipts.contains(key)
    }) else {
    raise diagnostic(VersionConflict, operation~)
  }
  for entry in fresh.entries {
    let item = entry.item
    if self.relationship_receipts.get(item.key.0) is Some((_, saved)) {
      guard same_import_saved_item(saved, item) else {
        raise diagnostic(VersionConflict, operation~, item_key=item.key)
      }
    }
  }
  fresh.check_import_collections(items, before)
}

///|
fn same_import_saved_item(expected : Item, current : Item) -> Bool {
  guard expected.version.0 == current.version.0 &&
    expected.record_library_id() == current.record_library_id() &&
    expected.raw is { "data": Object(before), .. } &&
    current.raw is { "data": Object(after), .. } &&
    before.length() == after.length() else {
    return false
  }
  before
  .iter()
  .all(pair => {
    let (field, value) = pair
    after.get(field) is Some(actual) &&
    (if field == "tags" {
      retained_bibliography_tags_match(value, actual)
    } else {
      import_membership_equal(field, value, actual)
    })
  })
}
