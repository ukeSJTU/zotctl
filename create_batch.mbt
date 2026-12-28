///|
const CREATE_BATCH = "items.create_batch"

///|
const CREATE_BATCH_LIMIT = 50

///|
struct CreateBatchOperation {
  items : Items
  drafts : Array[NewItem]
  token : String
  mut result : Array[CreateOutcome]?
  mut running : Bool
}

///|
/// Prepare one ordered batch of 1–50 standalone or child notes in the selected
/// personal or group library without contacting Zotero. The operation keeps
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
    result: None,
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
            response_keys: u.response_keys.copy(),
            candidates: u.candidates.copy(),
          })
        other => other
      }
    })
  })
}

///|
/// Recheck the instance and every distinct parent in the selected library,
/// then submit once with a grant from `Client::authorize`. Before any request,
/// reject exact credential or write-token collisions with the instance ID,
/// canonical group ID, or parent keys without spending the grant.
/// Results match input positions. `Failed` does not guarantee rollback, and
/// `Unknown` may contain read-only evidence from the requested library, not
/// proof of creation. Never replay a dispatched batch; retry the same
/// operation only if the previous call ended with `outcomes()` still `None`.
/// A parent read that succeeds after a wait restarts preflight once; a second
/// such success raises InputError so the caller can try fresh preflight.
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
  let client = library.client
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  self.running = true
  defer {
    self.running = false
  }
  let allowed = value => {
    is_not_batch_write_secret(value, grant, self.token, history_secrets)
  }
  guard self.valid_identifiers(grant.server_id, allowed) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  guard client.service == grant.service else {
    raise diagnostic(InstanceChanged, operation=CREATE_BATCH)
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation=CREATE_BATCH)
  }
  let payload = @utf8.encode(
    Json::array(self.drafts.map(d => d.to_json())).stringify(),
  )
  let request : Request = {
    url: client.item_write_url(library.target_id()),
    operation: CREATE_BATCH,
    require_instance_on_success: false,
    headers: {
      "Zotero-Server-ID": grant.server_id.0,
      "Zotero-API-Version": "3",
      "Content-Type": "application/json",
      "Content-Length": payload.length().to_string(),
      "Zotero-API-Key": grant.key,
      "Zotero-Write-Token": self.token,
    },
  }
  let before = async fn() {
    serialize_submission(grant.server_id, () => ())
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=CREATE_BATCH)
    }
  }
  let mut restarted = false
  client.dispatch(request, None, before~, () => {
    guard self.preflight(grant) is Some(parents) else {
      // Cooldown or backoff during a parent read invalidates the whole round.
      guard !restarted else {
        raise diagnostic(InputError, operation=CREATE_BATCH)
      }
      restarted = true
      return None
    }
    if submissions.contains(grant.server_id.0) || client.remaining() > 0 {
      return None
    }
    serialize_submission(grant.server_id, () => {
      guard !grant.used.val else {
        raise diagnostic(AuthRequired, operation=CREATE_BATCH)
      }
      self.send_batch(grant, parents, request, payload, allowed)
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
    self.reconcile_batch(grant, results, prior_created, allowed) catch {
      e => if @async.is_being_cancelled() { raise e }
    }
  }
}

///|
async fn CreateBatchOperation::preflight(
  self : CreateBatchOperation,
  grant : Authorization,
) -> Map[String, ObjectVersion]? {
  let client = self.items.library.client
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
  for draft in self.drafts {
    if draft.parent is Some(key) && !parents.contains(key.0) {
      let item = items.get(key)
      if waited {
        return None
      }
      parents[key.0] = item.note_parent_version()
    }
  }
  Some(parents)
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
    match draft.parent {
      None => true
      Some(key) => allowed(key.0)
    }
  })
}
