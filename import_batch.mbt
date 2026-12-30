///|
/// Prepare an ordered batch of bibliography creates against this snapshot.
/// Submission rechecks the snapshot and sends its version as a precondition.
/// If supplied, `indices` maps physical rows to increasing source positions.
///
/// ```mbt check
/// test {
///   let prepare : (@zotctl.ImportSnapshot, Array[@zotctl.NewItem]) -> @zotctl.CreateBatchOperation raise @zotctl.ClientError = (
///     snapshot,
///     drafts,
///   ) => snapshot.create_batch(drafts)
///   ignore(prepare)
/// }
/// ```
pub fn ImportSnapshot::create_batch(
  self : ImportSnapshot,
  drafts : Array[NewItem],
  indices? : ArrayView[Int32],
) -> CreateBatchOperation raise ClientError {
  guard self.schema is Some(_) &&
    drafts
    .iter()
    .all(draft => {
      draft.is_bibliography() &&
      draft.collection_identifiers_allowed(value => {
        self.collections is Some(proof) && proof.contains(value)
      })
    }) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  if indices is Some(positions) {
    let mut previous = -1
    guard positions.length() == drafts.length() else {
      raise diagnostic(InputError, operation=CREATE_BATCH)
    }
    for position in positions {
      guard position > previous else {
        raise diagnostic(InputError, operation=CREATE_BATCH)
      }
      previous = position
    }
  }
  let operation = self.items.create_batch(drafts)
  {
    ..operation,
    import_snapshot: Some(self),
    import_indices: indices.map(view => view.to_owned()),
    import_created_items: self.records.map(_ => Map([])),
  }
}

///|
/// Submit an import batch with opaque history for receipt and recovery filtering.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let submit : async (@zotctl.CreateBatchOperation, @zotctl.Authorization) -> Array[
///     @zotctl.CreateOutcome,
///   ] = (batch, grant) => batch.submit_import(grant, [], [])
///   ignore(submit)
/// }
/// ```
#internal(internal, "for the import execution package")
pub async fn CreateBatchOperation::submit_import(
  self : CreateBatchOperation,
  grant : Authorization,
  grants : ArrayView[Authorization],
  batches : ArrayView[CreateBatchOperation],
) -> Array[CreateOutcome] {
  guard self.import_snapshot is Some(_) else {
    raise diagnostic(InputError, operation=CREATE_BATCH)
  }
  let history_secrets : Set[String] = Set([])
  for previous in grants {
    history_secrets.insert(previous.key)
  }
  for previous in batches {
    history_secrets.insert(previous.token)
  }
  self.submit_batch(grant, history_secrets~)
  self.outcomes().unwrap()
}

///|
/// The account bound before dispatch, or established by a trusted receipt.
///
/// ```mbt check
/// test {
///   let account = (batch : @zotctl.CreateBatchOperation) => batch.import_user_id()
///   ignore(account)
/// }
/// ```
pub fn CreateBatchOperation::import_user_id(
  self : CreateBatchOperation,
) -> Int64? {
  match self.import_snapshot {
    Some({ user_id: Some(user), .. }) => Some(user)
    Some(_) => self.receipt_user
    None => None
  }
}

///|
/// Whether an identifier avoids a collision with this batch's write token.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let visible = (batch : @zotctl.CreateBatchOperation) => {
///     batch.allows_import_identifier("AAAA2345")
///   }
///   ignore(visible)
/// }
/// ```
#internal(internal, "for import report sanitization only")
pub fn CreateBatchOperation::allows_import_identifier(
  self : CreateBatchOperation,
  value : String,
) -> Bool {
  !value.contains(self.token)
}

///|
/// Withhold a key or cooldown delay that collides with protected report data.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let clean = (failure : @zotctl.Failure) => {
///     failure.filter_import_evidence(_ => false)
///   }
///   ignore(clean)
/// }
/// ```
#internal(internal, "for import report sanitization only")
pub fn Failure::filter_import_evidence(
  self : Failure,
  allowed : (String) -> Bool,
) -> Failure {
  {
    ..self,
    item_key: self.item_key.filter(key => allowed(key.0)),
    retry_after_seconds: self.retry_after_seconds.filter(seconds => {
      allowed(seconds.to_string())
    }),
  }
}

///|
/// Recheck the captured target and library contents before seeking authorization.
/// Submission does its own independent check before dispatch.
///
/// ```mbt check
/// test {
///   let check : async (@zotctl.ImportSnapshot) -> Unit = snapshot => {
///     snapshot.revalidate()
///   }
///   ignore(check)
/// }
/// ```
pub async fn ImportSnapshot::revalidate(self : ImportSnapshot) -> Unit {
  let client = self.items.library.client
  let info = client.discover_server(strict_instance=true)
  self.check_import_snapshot(self.items, Some(client.schema_at(info)))
}

///|
/// Read a new continuation snapshot after a known batch result. Its version
/// and rows must be explainable by the batch's confirmed creates alone.
/// `verify` can reject fresh evidence that conflicts with a higher-level plan.
///
/// ```mbt check
/// test {
///   let next : async (@zotctl.CreateBatchOperation) -> @zotctl.ImportSnapshot = batch => {
///     batch.import_checkpoint()
///   }
///   ignore(next)
/// }
/// ```
pub async fn CreateBatchOperation::import_checkpoint(
  self : CreateBatchOperation,
  verify~ : (ImportSnapshot) -> Bool = _ => true,
) -> ImportSnapshot {
  let operation = CREATE_BATCH
  guard !self.running &&
    self.import_snapshot is Some(before) &&
    self.result is Some(results) &&
    self.receipt_version is Some(version) else {
    raise diagnostic(InputError, operation~)
  }
  let versions = before.versions.copy()
  let mut expected = before.version.0
  for outcome in results {
    match outcome {
      Created(key, version) => {
        expected += 1L
        guard expected == version.0 && !versions.contains(key.0) else {
          raise diagnostic(VersionConflict, operation~)
        }
        versions[key.0] = version.0
      }
      Failed(code) if !(code is (401 | 403 | 409 | 412)) => ()
      _ => raise diagnostic(VersionConflict, operation~)
    }
  }
  guard version == expected else {
    raise diagnostic(VersionConflict, operation~)
  }
  let user = if before.user_id is Some(_) {
    before.user_id
  } else {
    self.receipt_user
  }
  let client = self.batch_client()
  let library = { ..self.items.library, client, }
  let items = library.items()
  let info = client.discover_server(strict_instance=true)
  let fresh = before.read_import_again(
    items,
    Some(client.schema_at(info)),
    user,
  )
  guard fresh.version.0 == version &&
    import_versions_equal(versions, fresh.versions) &&
    before.metadata
    .iter()
    .all(entry => {
      let (key, metadata) = entry
      fresh.metadata.get(key) == Some(metadata)
    }) &&
    before.same_import_records(fresh) &&
    self.same_import_created_items(fresh) else {
    raise diagnostic(VersionConflict, operation~)
  }
  let fresh = fresh.check_import_collections(items, before)
  guard verify(fresh) else { raise diagnostic(VersionConflict, operation~) }
  fresh
}

///|
fn CreateBatchOperation::same_import_created_items(
  self : CreateBatchOperation,
  fresh : ImportSnapshot,
) -> Bool {
  guard self.import_created_items is Some(saved) else { return true }
  let mut verified = 0
  for entry in fresh.entries {
    if saved.get(entry.item.key.0) is Some(expected) {
      guard same_import_saved_item(expected, entry.item) else { return false }
      verified += 1
    }
  }
  verified == saved.length()
}

///|
async fn ImportSnapshot::read_import_again(
  self : ImportSnapshot,
  items : Items,
  schema : Schema?,
  user : Int64?,
  operation~ : String = CREATE_BATCH,
) -> ImportSnapshot {
  guard schema is Some(schema) &&
    self.schema is Some(previous) &&
    schema.zotero_schema_version == previous.zotero_schema_version &&
    schema.text == previous.text else {
    raise diagnostic(VersionConflict, operation~)
  }
  let fresh = items.scan_import_rechecked(
    user,
    Some(schema),
    track_records=self.records is Some(_),
  )
  guard self.server_id.0 == fresh.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard fresh.user_id == user else {
    raise diagnostic(LibraryMismatch, operation~)
  }
  fresh
}

///|
async fn ImportSnapshot::check_import_snapshot(
  self : ImportSnapshot,
  items : Items,
  schema : Schema?,
  operation~ : String = CREATE_BATCH,
) -> Unit {
  let fresh = self.read_import_again(items, schema, self.user_id, operation~)
  guard fresh.version.0 == self.version.0 &&
    import_versions_equal(self.versions, fresh.versions) &&
    self.metadata == fresh.metadata &&
    self.same_import_records(fresh) else {
    raise diagnostic(VersionConflict, operation~)
  }
  ignore(fresh.check_import_collections(items, self))
}

///|
fn ImportSnapshot::same_import_records(
  self : ImportSnapshot,
  fresh : ImportSnapshot,
  except~ : (String) -> Bool = _ => false,
) -> Bool {
  guard self.records is Some(before) else { return true }
  guard fresh.records is Some(after) else { return false }
  before
  .iter()
  .all(pair => {
    let (key, data) = pair
    except(key) ||
    (after.get(key) is Some(current) && same_update_json(data, current))
  })
}
