///|
const CREATE_BATCH = "items.create_batch"

///|
const CREATE_BATCH_LIMIT = 50

///|
struct CreateBatchOperation {
  items : Items
  drafts : Array[NewItem]
  token : String
  import_snapshot : ImportSnapshot?
  import_indices : Array[Int32]?
  mut result : Array[CreateOutcome]?
  mut receipt_version : Int64?
  import_created_items : Map[String, Item]?
  mut receipt_user : Int64?
  mut import_account_conflict : Bool
  mut import_cooldown_filter : ((BigInt) -> Bool)?
  mut running : Bool
}

///|
/// Prepare one ordered batch of 1–50 bibliography items and/or notes in the
/// selected personal or group library without contacting Zotero. The operation keeps
/// its own copy of the draft array, including duplicates.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let batch = items.create_batch([@zotctl.NewItem::note(Text("Example"))])
///   assert_true(batch.outcomes() is None)
/// }
/// ```
pub fn Items::create_batch(
  self : Items,
  drafts : Array[NewItem],
) -> CreateBatchOperation raise ClientError {
  guard !drafts.is_empty() && drafts.length() <= CREATE_BATCH_LIMIT else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  prepare_create_batch(self, drafts[:])
}

///|
fn prepare_create_batch(
  items : Items,
  drafts : ArrayView[NewItem],
) -> CreateBatchOperation {
  {
    items,
    drafts: drafts.to_owned(),
    token: creation_token(),
    import_snapshot: None,
    import_indices: None,
    result: None,
    receipt_version: None,
    import_created_items: None,
    receipt_user: None,
    import_account_conflict: false,
    import_cooldown_filter: None,
    running: false,
  }
}

///|
/// Return a snapshot in input order. None means nothing was dispatched.
/// Inspect this after a rejection or cancellation before deciding what to do.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let op = items.create_batch([@zotctl.NewItem::note(Html("<p>Summary</p>"))])
///   assert_true(op.outcomes() is None)
/// }
/// ```
pub fn CreateBatchOperation::outcomes(
  self : CreateBatchOperation,
) -> Array[CreateOutcome]? {
  self.result.map(results => {
    results.map(result => {
      match result {
        Unknown(u) =>
          Unknown({
            ..u,
            index: self.import_indices
            .map(indices => indices[u.index])
            .unwrap_or(u.index),
            response_keys: u.response_keys.copy(),
            candidates: u.candidates.copy(),
          })
        other => other
      }
    })
  })
}

///|
/// Recheck the instance, applicable bibliography schema and every distinct
/// collection and note parent in the selected library, then submit once with
/// a grant from `Client::authorize`. Before any request, reject exact credential
/// or write-token collisions with the instance ID, canonical group ID, parent
/// or collection keys without spending the grant.
/// Results match input positions. `Failed` does not guarantee rollback, and
/// `Unknown` may contain read-only evidence from the requested library, not
/// proof of creation. Never replay a dispatched batch; retry the same
/// operation only if the previous call ended with `outcomes()` still `None`.
/// A preflight read that succeeds after a wait restarts preflight once; a
/// second such success raises InputError so the caller can try fresh preflight.
///
/// ```mbt check
/// test {
///   let submit : async (@zotctl.CreateBatchOperation, @zotctl.Authorization) -> Array[
///     @zotctl.CreateOutcome,
///   ] = (batch, grant) => batch.submit(grant)
///   ignore(submit)
/// }
/// ```
pub async fn CreateBatchOperation::submit(
  self : CreateBatchOperation,
  grant : Authorization,
) -> Array[CreateOutcome] {
  self.submit_batch(grant)
  self.outcomes().unwrap()
}

///|
async fn CreateBatchOperation::submit_batch(
  self : CreateBatchOperation,
  grant : Authorization,
  prior_created~ : Set[String] = Set([]),
  history_secrets~ : Set[String] = Set([]),
) -> Unit {
  let library = self.items.library
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  self.running = true
  defer {
    self.running = false
  }
  let token = self.token
  let importing = self.import_snapshot is Some(_)
  let allowed = value => {
    is_not_batch_write_secret(value, grant, token, history_secrets) &&
    (
      !importing ||
      (
        grant.allows_import_identifier(value) &&
        !value.contains(token) &&
        !history_secrets.iter().any(secret => value.contains(secret))
      )
    )
  }
  if importing {
    self.import_cooldown_filter = Some(seconds => !allowed(seconds.to_string()))
  }
  let client = self.batch_client()
  guard self.valid_identifiers(grant.server_id, allowed) &&
    !(self.import_snapshot is Some(snapshot) &&
    (
      (snapshot.user_id is Some(user) && !allowed(user.to_string())) ||
      !snapshot.versions.keys().all(allowed)
    )) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  guard client.service == grant.service &&
    !(self.import_snapshot is Some(snapshot) &&
    snapshot.server_id.0 != grant.server_id.0) else {
    raise diagnostic(InstanceChanged, operation=CREATE_BATCH)
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation=CREATE_BATCH)
  }
  let route = library
    .target_id()
    .collection_api_path(
      self.import_snapshot.bind(snapshot => snapshot.user_id),
    )
  let request : Request = {
    url: "http://\{client.service}/api/\{route}/items",
    operation: CREATE_BATCH,
    require_instance_on_success: false,
    headers: {
      "Zotero-Server-ID": grant.server_id.0,
      "Zotero-API-Version": "3",
      "Content-Type": "application/json",
      "Zotero-API-Key": grant.key,
      "Zotero-Write-Token": self.token,
    },
  }
  if self.import_snapshot is Some(snapshot) {
    request.headers["If-Unmodified-Since-Version"] = snapshot.version.0.to_string()
  }
  let before = async fn() {
    wait_for_submission(grant.server_id)
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=CREATE_BATCH)
    }
  }
  let mut restarted = false
  let initial_collections : Ref[Map[String, (Int64, Int64)]?] = Ref(None)
  let mut dispatched_plan = None
  client.dispatch(request, None, before~, () => {
    with_submission_gate(grant.server_id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      guard self.preflight(grant, initial_collections) is Some(plan) else {
        // A read that waited invalidates the whole round.
        guard !restarted else {
          raise diagnostic(InputError, operation=CREATE_BATCH)
        }
        restarted = true
        return None
      }
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      guard !grant.used.val else {
        raise diagnostic(AuthRequired, operation=CREATE_BATCH)
      }
      let payload = @utf8.encode(Json::array(plan.rows).stringify())
      request.headers["Content-Length"] = payload.length().to_string()
      dispatched_plan = Some(plan)
      self.send_batch(grant, plan, request, payload, allowed)
      if self.result is None {
        None
      } else {
        Some(())
      }
    })
  })
  let results = self.result.unwrap()
  if results
    .iter()
    .any(result => result is Unknown(u) && u.failure.reason != InstanceChanged) {
    self.reconcile_batch(
      grant,
      results,
      dispatched_plan.unwrap(),
      prior_created,
      allowed,
    ) catch {
      e => if @async.is_being_cancelled() { raise e }
    }
  }
}

///|
fn CreateBatchOperation::batch_client(self : CreateBatchOperation) -> Client {
  let client = self.items.library.client
  match self.import_cooldown_filter {
    Some(hide) => client.with_cooldown_privacy(hide)
    None => client
  }
}

///|
priv struct CreateBatchPlan {
  parents : Map[String, ObjectVersion]
  rows : Array[Json]
  library_id : Int64?
}

///|
async fn CreateBatchOperation::preflight(
  self : CreateBatchOperation,
  grant : Authorization,
  initial_collections : Ref[Map[String, (Int64, Int64)]?],
) -> CreateBatchPlan? {
  let client = self.batch_client()
  let info = client.server_info()
  guard info.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=CREATE_BATCH)
  }
  let mut waited = false
  let observed = {
    ..client,
    wait: ms => {
      waited = true
      (client.wait)(ms)
    },
  }
  let target = { ..self.items.library, client: observed, }
  let items = target.items()
  let parents : Map[String, ObjectVersion] = Map([])
  let schema = if self.drafts.iter().any(NewItem::is_bibliography) {
    Some(observed.schema_at(info))
  } else {
    None
  }
  if self.import_snapshot is Some(snapshot) {
    snapshot.check_import_snapshot(items, schema)
  }
  let rows = self.drafts.map(draft => {
    let data = draft.to_json()
    match schema {
      Some(schema) if draft.is_bibliography() =>
        schema.validate_bibliography(data).to_json()
      _ => data
    }
  })
  if waited {
    return None
  }
  let parent_ids : Array[Int64] = []
  for draft in self.drafts {
    if draft.parent is Some(key) && !parents.contains(key.0) {
      let item = items.get(key)
      if waited {
        return None
      }
      parents[key.0] = item.note_parent_version()
      if schema is Some(_) && items.library.target_id() is Personal {
        parent_ids.push(@string.parse_int64(item.record_library_id(), radix=10))
      }
    }
  }
  let library_id = if self.import_snapshot is Some(snapshot) {
    if waited {
      return None
    }
    snapshot.user_id
  } else if schema is Some(_) {
    let collections = items.create_collections(
      info.server_id,
      rows,
      expected?=initial_collections.val,
    )
    let anchor = create_collection_library_id(
      items.library.target_id(),
      collections,
      parent_ids,
      CREATE_BATCH,
    )
    if initial_collections.val is None && !collections.is_empty() {
      initial_collections.val = Some(collections)
      ignore(
        items.create_collections(info.server_id, rows, expected=collections),
      )
    }
    if waited {
      return None
    }
    anchor
  } else {
    None
  }
  Some({ parents, rows, library_id, })
}

///|
fn CreateBatchOperation::unconfirmed(
  self : CreateBatchOperation,
  id : ServerId,
  parents : Map[String, ObjectVersion],
  failure : Failure,
) -> Array[CreateOutcome] {
  self.drafts.mapi((index, draft) => {
    Unknown({
      index,
      server_id: id,
      library: self.items.library.target_id(),
      parent: draft.parent,
      parent_version: draft.parent.bind(key => parents.get(key.0)),
      failure,
      response_keys: [],
      candidates: [],
      checked_complete: false,
    })
  })
}

///|
fn is_not_batch_write_secret(
  value : String,
  grant : Authorization,
  token : String,
  history_secrets : Set[String],
) -> Bool {
  is_not_write_secret(value, grant, token) && !history_secrets.contains(value)
}

///|
fn CreateBatchOperation::valid_identifiers(
  self : CreateBatchOperation,
  id : ServerId,
  allowed : (String) -> Bool,
) -> Bool {
  allowed(id.0) &&
  (match self.items.library.target_id() {
    Personal => true
    Group(group) => allowed(group.0.to_string())
  }) &&
  self.drafts
  .iter()
  .all(draft => {
    (match draft.parent {
      None => true
      Some(key) => allowed(key.0)
    }) &&
    (!draft.is_bibliography() || draft.collection_identifiers_allowed(allowed))
  })
}
