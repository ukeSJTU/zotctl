///|
const CREATE_MANY = "items.create_many"

///|
struct CreateManyOperation {
  library : Library
  batches : Array[CreateBatchOperation]
  created : Set[String]
  secrets : Set[String]
  mut instance : ServerId?
  mut next_batch : Int32
  mut running : Bool
}

///|
/// Prepare ordered batches of up to 50 bibliography items and/or notes in the
/// selected personal or group library without contacting Zotero. Copies the drafts, preserving
/// duplicates, and accepts an empty array.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let op = items.create_many([@zotctl.NewItem::note(Text("Example"))])
///   assert_true(op.next_index() == Some(0) && op.outcomes() is [None])
/// }
/// ```
pub fn Items::create_many(
  self : Items,
  drafts : Array[NewItem],
) -> CreateManyOperation {
  let batches = []
  for start = 0; start < drafts.length(); {
    let end = start + (drafts.length() - start).min(CREATE_BATCH_LIMIT)
    batches.push(prepare_create_batch(self, drafts[start:end]))
    continue end
  }
  {
    library: self.library,
    batches,
    created: Set([]),
    secrets: Set([]),
    instance: self.library.client.instance,
    next_batch: 0,
    running: false,
  }
}

///|
/// Return an independent snapshot in original input order. A `None` entry
/// is not yet dispatched. `Unknown.index` refers to the full input array.
///
/// ```mbt check
/// test {
///   let inspect : (@zotctl.CreateManyOperation) -> Array[@zotctl.CreateOutcome?] = op => {
///     op.outcomes()
///   }
///   ignore(inspect)
/// }
/// ```
pub fn CreateManyOperation::outcomes(
  self : CreateManyOperation,
) -> Array[CreateOutcome?] {
  let outcomes = []
  for batch in self.batches {
    match batch.outcomes() {
      None =>
        for _ in batch.drafts {
          outcomes.push(None)
        }
      Some(results) =>
        for result in results {
          let indexed : CreateOutcome = match result {
            Unknown(u) => Unknown({ ..u, index: outcomes.length(), })
            other => other
          }
          outcomes.push(Some(indexed))
        }
    }
  }
  outcomes
}

///|
/// Return the first undispatched input index, or `None` when none remain.
/// Dispatch does not imply success, and a call may still be in progress.
///
/// ```mbt check
/// test {
///   let op = @zotctl.Client::new().personal_library().items().create_many([])
///   assert_true(op.next_index() is None)
/// }
/// ```
pub fn CreateManyOperation::next_index(self : CreateManyOperation) -> Int32? {
  let next = self.next_batch
  if next >= self.batches.length() {
    None
  } else if self.batches[next].result is None {
    Some(next * CREATE_BATCH_LIMIT)
  } else if next + 1 < self.batches.length() {
    Some((next + 1) * CREATE_BATCH_LIMIT)
  } else {
    None
  }
}

///|
/// Submit only the next batch with an explicit grant for the fixed service
/// and instance. Local rejection neither rediscovers the instance nor records
/// secrets. Once an attempt passes local validation, its secrets are kept out
/// of new identifiers and evidence, even if the attempt never dispatches.
/// Preflight rediscovers the instance and checks the current batch's schema
/// where applicable, and its distinct collections and note parents in the
/// selected library. A remembered grant can be reused; use a
/// fresh grant after dispatch with a single-use grant. Batches are not atomic
/// together. Wait for each call to end and inspect `outcomes` before deciding
/// whether to continue, especially after errors or cancellation. Later calls
/// never resend dispatched positions, even when failed, rejected, or uncertain.
///
/// ```mbt check
/// test {
///   let submit_clean : async (@zotctl.CreateManyOperation, @zotctl.Authorization) -> Unit = (
///     op,
///     grant,
///   ) => {
///     if !grant.remember {
///       return
///     }
///     while op.next_index() is Some(_) {
///       op.submit_next(grant)
///       if op
///         .outcomes()
///         .iter()
///         .any(out => out is Some(Failed(_) | Rejected(_) | Unknown(_))) {
///         break
///       }
///     }
///   }
///   ignore(submit_clean)
/// }
/// ```
pub async fn CreateManyOperation::submit_next(
  self : CreateManyOperation,
  grant : Authorization,
) -> Unit {
  guard !self.running && self.next_batch < self.batches.length() else {
    raise diagnostic(InputError, operation=CREATE_MANY)
  }
  let batch = self.batches[self.next_batch]
  let client = self.library.client
  let bound = client.instance
  guard batch.valid_identifiers(grant.server_id, value => {
    is_not_batch_write_secret(value, grant, batch.token, self.secrets)
  }) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  guard client.service == grant.service &&
    !(self.instance is Some(id) && id.0 != grant.server_id.0) &&
    !(bound is Some(id) && id.0 != grant.server_id.0) else {
    raise diagnostic(InstanceChanged, operation=CREATE_BATCH)
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation=CREATE_BATCH)
  }
  // Freeze the validated identity and retain each attempted secret before any await.
  if self.instance is None {
    self.instance = Some(bound.unwrap_or(grant.server_id))
  }
  self.secrets.insert(grant.key)
  self.secrets.insert(batch.token)
  self.running = true
  defer {
    if batch.result is Some(results) {
      for result in results {
        if result is Created(key, _) {
          self.created.insert(key.0)
        }
      }
      self.next_batch += 1
    }
    self.running = false
  }
  batch.submit_batch(
    grant,
    prior_created=self.created,
    history_secrets=self.secrets,
  )
}
