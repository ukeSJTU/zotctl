///|
/// Created carries the object key and version. Failed reports a per-item
/// service code, not proof of rollback. A request rejection also throws.
/// Unknown never establishes whether this operation created a note.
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
  mut result : CreateOutcome?
  mut running : Bool
}

///|
/// Prepare a single standalone or child note in the selected personal or
/// group library. Does not access Zotero.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let op = items.create(@zotctl.NewItem::note(Text("Example")))
///   assert_true(op.outcome() is None)
/// }
/// ```
pub fn Items::create(self : Items, draft : NewItem) -> CreateOperation {
  { items: self, draft, token: creation_token(), result: None, running: false, }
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
/// Rediscover the local service and reread the specified parent, if any, in
/// the selected library before submitting once. There is no separate check
/// that a group exists. The explicit grant must match the service and instance;
/// it does not establish group edit permission. A single-use grant is spent at
/// possible dispatch and cannot then be used in another library. A group write
/// is rejected before preflight, without spending the grant, if the canonical
/// group ID, parent key, or instance ID exactly equals the grant key.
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
  let target_id = library.target_id()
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
  let data : Json = [self.draft.to_json()]
  let payload = @utf8.encode(data.stringify())
  headers["Content-Type"] = "application/json"
  headers["Content-Length"] = payload.length().to_string()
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
    serialize_submission(grant.server_id, () => ())
    guard !grant.used.val else {
      raise diagnostic(AuthRequired, operation=req.operation)
    }
  }
  client.dispatch(req, None, before~, () => {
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
    let target = { ..library, client: observed, }
    let plan = target.items().preview_target(self.draft, info)
    if waited {
      ignore(client.server_info())
    }
    if submissions.contains(grant.server_id.0) || client.remaining() > 0 {
      return None
    }
    serialize_submission(grant.server_id, () => {
      guard !grant.used.val else {
        raise diagnostic(AuthRequired, operation=req.operation)
      }
      self.send(plan, grant, req, payload)
      if self.result is None {
        None
      } else {
        Some(())
      }
    })
  })
  if self.result is Some(Unknown(u)) && u.failure.reason != InstanceChanged {
    self.reconcile(u, grant) catch {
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
