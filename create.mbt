///|
/// Created carries the object key and version. Failed reports a per-item
/// service code, not proof of rollback. A request rejection also throws.
/// Unknown never establishes whether this operation created an item.
pub enum CreateOutcome {
  Created(ItemKey, ObjectVersion)
  Failed(Int32)
  Rejected(Failure)
  Unknown(UnconfirmedCreate)
}

///|
struct CreateOperation {
  items : Items
  draft : NewItem
  token : String
  before_authorization : CreatePreview?
  mut result : CreateOutcome?
  mut running : Bool
}

///|
/// Prepare one bibliography item or standalone or child note in the selected
/// personal or group library. Does not access Zotero.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let op = items.create(@zotctl.NewItem::note(Text("Example")))
///   assert_true(op.outcome() is None)
/// }
/// ```
pub fn Items::create(self : Items, draft : NewItem) -> CreateOperation {
  {
    items: self,
    draft,
    token: creation_token(),
    before_authorization: None,
    result: None,
    running: false,
  }
}

///|
#internal(internal, "for the bundled CLI bibliography creation only")
#doc(hidden)
pub fn Items::create_after_preview(
  self : Items,
  draft : NewItem,
  plan : CreatePreview,
) -> CreateOperation raise ClientError {
  guard self.library.client.service == plan.service else {
    raise diagnostic(InstanceChanged, operation="items.create")
  }
  guard self.library.target_id().same_library(plan.library) else {
    raise diagnostic(LibraryMismatch, operation="items.create")
  }
  { ..self.create(draft), before_authorization: Some(plan), }
}

///|
/// Inspect a dispatch, including after cancellation. None means not yet
/// dispatched. Wait for any active submit to finish before trying again.
///
/// ```mbt check
/// test {
///   let inspect : (@zotctl.CreateOperation) -> @zotctl.CreateOutcome? = op => {
///     op.outcome()
///   }
///   ignore(inspect)
/// }
/// ```
pub fn CreateOperation::outcome(self : CreateOperation) -> CreateOutcome? {
  match self.result {
    Some(Unknown(u)) =>
      Some(
        Unknown({
          ..u,
          response_keys: u.response_keys.copy(),
          candidates: u.candidates.copy(),
        }),
      )
    other => other
  }
}

///|
/// Rediscover the local service and recheck the current schema and referenced
/// collections for bibliography, or the specified parent for a child note.
/// There is no separate check
/// that a group exists. The explicit grant must match the service and instance;
/// it does not establish group edit permission. A single-use grant is spent at
/// possible dispatch and cannot then be used in another library. A group write
/// is rejected before preflight, without spending the grant, if the canonical
/// group ID, parent key, or instance ID exactly equals the grant key. For
/// bibliography the instance and collection keys must also not equal either
/// the grant key or the write token.
/// Inspect outcome after cancellation. An unknown write is not replayed;
/// its read-only check is limited to the selected library and even a unique
/// match is not proof of creation. Do not recreate an unknown write.
///
/// ```mbt check
/// test {
///   let send : async (@zotctl.CreateOperation, @zotctl.Authorization) -> @zotctl.CreateOutcome = (
///     op,
///     grant,
///   ) => op.submit(grant)
///   ignore(send)
/// }
/// ```
pub async fn CreateOperation::submit(
  self : CreateOperation,
  grant : Authorization,
) -> CreateOutcome {
  let library = self.items.library
  let client = library.client
  guard !self.running && self.result is None else {
    raise diagnostic(InputError, operation="items.create")
  }
  self.running = true
  defer {
    self.running = false
  }
  guard client.service == grant.service else {
    raise diagnostic(InstanceChanged, operation="items.create")
  }
  guard !grant.used.val else {
    raise diagnostic(AuthRequired, operation="items.create")
  }
  if self.before_authorization is Some(plan) &&
    plan.server_id.0 != grant.server_id.0 {
    raise diagnostic(InstanceChanged, operation="items.create")
  }
  let target_id = library.target_id()
  if self.draft.is_bibliography() {
    let allowed = value => is_not_write_secret(value, grant, self.token)
    guard allowed(grant.server_id.0) &&
      self.draft.collection_identifiers_allowed(allowed) else {
      raise diagnostic(InputError, operation="items.create")
    }
  }
  if target_id is Group(group) &&
    (
      group.0.to_string() == grant.key ||
      grant.server_id.0 == grant.key ||
      self.draft.parent.map(k => k.0) == Some(grant.key)
    ) {
    raise diagnostic(InputError, operation="items.create")
  }
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Zotero-Server-ID": grant.server_id.0,
    "Zotero-API-Version": "3",
  }
  headers["Content-Type"] = "application/json"
  headers["Zotero-API-Key"] = grant.key
  headers["Zotero-Write-Token"] = self.token
  let req : Request = {
    url: client.item_write_url(target_id),
    operation: "items.create",
    headers,
    require_instance_on_success: false,
  }
  let before = async fn() -> Unit {
    // Never wait for a read, including its cooldown, with the submission
    // gate held. Discard the check if a new submitter has taken the gate.
    wait_for_submission(grant.server_id)
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=req.operation)
    }
  }
  let mut dispatched_plan = None
  let mut initial_collections = self.before_authorization.map(plan => {
    plan.collection_versions
  })
  let mut restarted = false
  client.dispatch(req, None, before~, () => {
    with_submission_gate(grant.server_id, gate => {
      gate.lock.acquire()
      let revision = gate.revision
      gate.lock.release()
      let info = client.server_info()
      guard info.server_id.0 == grant.server_id.0 else {
        raise diagnostic(InstanceChanged, operation=req.operation)
      }
      let mut waited = false
      let observed = {
        ..client,
        wait: ms => {
          waited = true
          (client.wait)(ms)
        },
      }
      let target = { ..library, client: observed, }.items()
      let plan = target.preview_target(
        self.draft,
        info,
        expected_collections?=initial_collections,
      )
      if initial_collections is None && !plan.collection_versions.is_empty() {
        initial_collections = Some(plan.collection_versions)
        ignore(
          target.create_collections(
            info.server_id,
            [plan.after],
            expected?=initial_collections,
          ),
        )
      }
      if waited {
        if self.draft.is_bibliography() {
          guard !restarted else {
            raise diagnostic(InputError, operation=req.operation)
          }
          restarted = true
          return None
        }
        ignore(client.server_info())
      }
      gate.lock.acquire()
      defer gate.lock.release()
      if gate.revision != revision || client.remaining() > 0 {
        return None
      }
      guard !grant.used.val else {
        raise diagnostic(AuthRequired, operation=req.operation)
      }
      let data : Json = [plan.after]
      let payload = @utf8.encode(data.stringify())
      req.headers["Content-Length"] = payload.length().to_string()
      dispatched_plan = Some(plan)
      self.send(plan, grant, req, payload)
      if self.result is None {
        None
      } else {
        Some(())
      }
    })
  })
  if self.result is Some(Unknown(u)) && u.failure.reason != InstanceChanged {
    self.reconcile(u, grant, dispatched_plan.unwrap()) catch {
      e => if @async.is_being_cancelled() { raise e }
    }
  }
  self.outcome().unwrap()
}

///|
fn creation_token() -> String {
  let token = StringBuilder()
  for _ in 0..<16 {
    token.write_string(@random.int32(limit=256).to_byte().to_hex())
  }
  token.to_string()
}
