///|
const CREATE_BATCH = "items.create_batch"

///|
struct CreateBatchOperation {
  items : Items
  drafts : Array[NewItem]
  token : String
  mut result : Array[CreateOutcome]?
  mut running : Bool
}

///|
/// Prepare one ordered batch of 1–50 new notes without contacting Zotero.
/// The operation keeps its own copy of the draft array, including duplicates.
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
  guard drafts.length() is (1..<=50) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  {
    items: self,
    drafts: drafts.copy(),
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
/// Recheck the target and every distinct parent, then submit once with
/// explicit local permission. The result positions match the draft positions.
/// Retry only after the previous call has ended without dispatching. A
/// parent read that succeeds after a wait restarts preflight once; a second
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
  let client = self.items.0
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  self.running = true
  defer {
    self.running = false
  }
  guard is_not_write_secret(grant.server_id.0, grant, self.token) &&
    self.drafts
    .iter()
    .all(draft => {
      match draft.parent {
        None => true
        Some(key) => is_not_write_secret(key.0, grant, self.token)
      }
    }) else {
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
    url: client.url + "users/0/items",
    operation: CREATE_BATCH,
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
      self.send_batch(grant, parents, request, payload)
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
    self.reconcile_batch(grant, results) catch {
      e => if @async.is_being_cancelled() { raise e }
    }
  }
  self.outcomes().unwrap()
}

///|
async fn CreateBatchOperation::preflight(
  self : CreateBatchOperation,
  grant : Authorization,
) -> Map[String, ObjectVersion]? {
  let client = self.items.0
  let info = client.server_info()
  guard info.server_id.0 == grant.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=CREATE_BATCH)
  }
  let mut waited = false
  let observed = Items({
    ..client,
    wait: ms => {
      waited = true
      (client.wait)(ms)
    },
  })
  let parents : Map[String, ObjectVersion] = Map([])
  for draft in self.drafts {
    if draft.parent is Some(key) && !parents.contains(key.0) {
      let item = observed.get(key)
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
      library: Personal,
      parent: draft.parent,
      parent_version: draft.parent.bind(key => parents.get(key.0)),
      failure,
      response_keys: [],
      candidates: [],
      checked_complete: false,
    })
  })
}
