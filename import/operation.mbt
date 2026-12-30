///|
/// A result in source order. A planned write with no write result was not
/// dispatched. `before_version` identifies the batch's write precondition;
/// `check` is a read-only observation, never evidence of attribution.
///
/// ```mbt check
/// test {
///   let observation = (result : @import.ImportResult) => result.check
///   ignore(observation)
/// }
/// ```
pub struct ImportResult {
  entry : ImportEntry
  before_version : @sdk.LibraryVersion?
  personal_user_id : Int64?
  write_result : ImportWriteOutcome?
  check : @sdk.ItemUpdateCheck?
}

///|
/// A write result with keys withheld if they collide with a credential or token.
///
/// ```mbt check
/// test {
///   let confirmed = (outcome : @import.ImportWriteOutcome) => {
///     outcome is (Created(_, _) | Updated(_, _))
///   }
///   ignore(confirmed)
/// }
/// ```
pub enum ImportWriteOutcome {
  Created(@sdk.ItemKey?, @sdk.ObjectVersion)
  Updated(@sdk.ItemKey?, @sdk.ObjectVersion)
  Failed(Int32)
  Rejected(@sdk.Failure)
  Unknown(ImportUnknown)
}

///|
/// Read-only evidence for an uncertain import write.
///
/// ```mbt check
/// test {
///   let keys = (evidence : @import.ImportUnknown) => evidence.candidates
///   ignore(keys)
/// }
/// ```
pub struct ImportUnknown {
  server_id : @sdk.ServerId?
  library : @sdk.LibraryId?
  index : Int32
  failure : @sdk.Failure
  response_keys : Array[@sdk.ItemKey]
  candidates : Array[@sdk.ItemKey]
  checked_complete : Bool
}

///|
/// An independent snapshot of all decisions and observed write results.
///
/// ```mbt check
/// test {
///   let summary = (report : @import.ImportReport) => {
///     (report.format, report.authorization_missing)
///   }
///   ignore(summary)
/// }
/// ```
pub struct ImportReport {
  format : ImportFormat
  entries : Array[ImportResult]
  failure : @sdk.Failure?
  authorization_missing : Bool
}

///|
/// A previously started operation cannot be submitted again.
///
/// ```mbt check
/// test {
///   let repeated = (error : @import.OperationError) => error is AlreadySubmitted
///   ignore(repeated)
/// }
/// ```
pub suberror OperationError {
  AlreadySubmitted
  ReusedAuthorization
}

///|
/// One execution of a plan. Keep the operation to inspect it after cancellation.
///
/// ```mbt check
/// test {
///   let report = (op : @import.ImportOperation) => op.report()
///   ignore(report)
/// }
/// ```
struct ImportOperation {
  plan : ImportPlan
  batches : Array[ImportAttempt]
  grants : Array[@sdk.Authorization]
  mut started : Bool
  mut failure : @sdk.Failure?
  mut authorization_missing : Bool
}

///|
priv struct ImportAttempt {
  batch : ImportWriteBatch
  indices : Array[Int32]
  version : @sdk.LibraryVersion
  user : Int64?
}

///|
priv enum ImportWriteBatch {
  CreateBatch(@sdk.CreateBatchOperation)
  UpdateBatch(@sdk.ItemUpdateOperation)
}

///|
/// Prepare a single-use operation without requesting authorization.
///
/// ```mbt check
/// test {
///   let prepare = (plan : @import.ImportPlan) => plan.operation()
///   ignore(prepare)
/// }
/// ```
pub fn ImportPlan::operation(self : ImportPlan) -> ImportOperation {
  {
    plan: self,
    batches: [],
    grants: [],
    started: false,
    failure: None,
    authorization_missing: false,
  }
}

///|
/// Read current progress without sending network requests.
///
/// ```mbt check
/// test {
///   let result = (plan : @import.ImportPlan) => plan.operation().report()
///   ignore(result)
/// }
/// ```
pub fn ImportOperation::report(self : ImportOperation) -> ImportReport {
  let entries = self.plan
    .entries()
    .map(entry => {
      entry,
      before_version: None,
      personal_user_id: None,
      write_result: None,
      check: None,
    })
  for attempt in self.batches {
    match attempt.batch {
      CreateBatch(batch) =>
        if batch.outcomes() is Some(outcomes) {
          for pos, outcome in outcomes {
            let index = attempt.indices[pos]
            let entry = entries[index].entry
            let entry = match outcome {
              Created(key, _) => { ..entry, key: Some(key), }
              _ => entry
            }
            entries[index] = {
              entry,
              before_version: Some(attempt.version),
              personal_user_id: batch
              .import_user_id()
              .filter(user => self.allows_identifier(user.to_string())),
              write_result: Some(self.report_write(outcome)),
              check: None,
            }
          }
        }
      UpdateBatch(batch) => {
        let report = batch.report()
        for row in report.entries {
          let index = attempt.indices[row.index]
          let entry = entries[index].entry
          let allowed = value => self.allows_identifier(value)
          let key = Some(row.key).filter(key => allowed(key.0))
          let result = match row.outcome {
            Updated(version) => Some(ImportWriteOutcome::Updated(key, version))
            Missing(f) | Conflict(f) | Rejected(f) =>
              Some(Rejected(f.filter_import_evidence(allowed)))
            Unknown(f) =>
              Some(
                Unknown({
                  server_id: Some(report.server_id).filter(id => allowed(id.0)),
                  library: Some(report.library).filter(library => {
                    match library {
                      Personal => true
                      Group(id) => allowed(id.0.to_string())
                    }
                  }),
                  index,
                  failure: f.filter_import_evidence(allowed),
                  response_keys: [],
                  candidates: [],
                  checked_complete: row.check is (Current(_, _, _) | Absent),
                }),
              )
            _ => None
          }
          if result is Some(_) {
            entries[index] = {
              entry,
              before_version: Some(attempt.version),
              personal_user_id: attempt.user.filter(user => {
                allowed(user.to_string())
              }),
              write_result: result,
              check: row.check.filter_import_evidence(allowed),
            }
          }
        }
      }
    }
  }
  for index, result in entries {
    let entry = result.entry
    let key = match entry.action {
      Duplicate(first) => entries[first].entry.key
      _ => entry.key
    }
    entries[index] = {
      ..result,
      entry: {
        ..entry,
        key: key.filter(key => self.allows_identifier(key.0)),
        write: if self.started {
          None
        } else {
          entry.write
        },
        addition: entry.addition.map(addition => {
          ..addition,
          collections: addition.collections.filter(key => {
            self.allows_identifier(key.0)
          }),
          tags: addition.tags.filter(tag => self.allows_identifier(tag)),
        }),
        candidates: entry.candidates.filter(candidate => {
          match candidate {
            ExactLibraryCandidate(key, _) | MetadataLibraryCandidate(key, _) =>
              self.allows_identifier(key.0)
            MetadataInputCandidate(_) => true
          }
        }),
      },
    }
  }
  {
    format: self.plan.input.format,
    entries,
    failure: self.failure.map(failure => {
      failure.filter_import_evidence(value => self.allows_identifier(value))
    }),
    authorization_missing: self.authorization_missing,
  }
}

///|
/// Whether an identifier can be shown without colliding with a known grant.
///
/// ```mbt check
/// #warnings("-alert_internal")
/// test {
///   let visible = (op : @import.ImportOperation) => {
///     op.allows_identifier("personal")
///   }
///   ignore(visible)
/// }
/// ```
#internal(internal, "for the bundled import report")
pub fn ImportOperation::allows_identifier(
  self : ImportOperation,
  identifier : String,
) -> Bool {
  self.grants.iter().all(grant => grant.allows_import_identifier(identifier)) &&
  self.batches
  .iter()
  .all(attempt => {
    match attempt.batch {
      CreateBatch(batch) => batch.allows_import_identifier(identifier)
      UpdateBatch(_) => true
    }
  })
}

///|
fn ImportOperation::report_write(
  self : ImportOperation,
  raw : @sdk.CreateOutcome,
) -> ImportWriteOutcome {
  let allowed = value => self.allows_identifier(value)
  match raw {
    Created(key, version) =>
      Created(Some(key).filter(key => allowed(key.0)), version)
    Failed(code) => Failed(code)
    Rejected(failure) => Rejected(failure.filter_import_evidence(allowed))
    Unknown(evidence) =>
      Unknown({
        server_id: Some(evidence.server_id).filter(id => allowed(id.0)),
        library: Some(evidence.library).filter(library => {
          match library {
            Personal => true
            Group(id) => allowed(id.0.to_string())
          }
        }),
        index: evidence.index,
        failure: evidence.failure.filter_import_evidence(allowed),
        response_keys: evidence.response_keys.filter(key => allowed(key.0)),
        candidates: evidence.candidates.filter(key => allowed(key.0)),
        checked_complete: evidence.checked_complete,
      })
  }
}

///|
/// Execute the plan once. A fresh authorization is requested only for a batch
/// that has passed read-only preflight. For desktop prompts use
/// `Client::authorize_import`, which keeps authorization cooldowns private.
/// No dispatch is automatically retried.
///
/// ```mbt check
/// test {
///   let execute : async (@import.ImportOperation) -> @import.ImportReport = op => {
///     op.submit(() => None)
///   }
///   ignore(execute)
/// }
/// ```
pub async fn ImportOperation::submit(
  self : ImportOperation,
  authorize : async () -> @sdk.Authorization?,
) -> ImportReport {
  guard !self.started else { raise AlreadySubmitted }
  self.started = true
  self.run_import(authorize) catch {
    @sdk.ClientError(failure) => self.failure = Some(failure)
    error => raise error
  }
  self.report()
}

///|
async fn ImportOperation::run_import(
  self : ImportOperation,
  authorize : async () -> @sdk.Authorization?,
) -> Unit {
  let indices = []
  for index, row in self.plan.rows {
    if row.draft is Some(_) || row.append is Some(_) {
      indices.push(index)
    }
  }
  let mut target = self.plan.target
  for start = 0; start < indices.length(); {
    let updating = self.plan.rows[indices[start]].append is Some(_)
    let mut end = start + 1
    while end < (start + 50).min(indices.length()) &&
          (self.plan.rows[indices[end]].append is Some(_)) == updating {
      end += 1
    }
    let positions = indices[start:end].to_owned()
    let update = if updating {
      let appends = positions.map(index => self.plan.rows[index].append.unwrap())
      let batch = target.import_update_batch(appends[:])
      batch.revalidate_import_update()
      Some(batch)
    } else {
      target.revalidate()
      None
    }
    guard authorize() is Some(grant) else {
      self.authorization_missing = true
      return
    }
    guard !self.grants.iter().any(previous => physical_equal(previous, grant)) else {
      raise ReusedAuthorization
    }
    let previous_grants = self.grants[:]
    let previous_batches = self.batches.filter_map(attempt => {
      match attempt.batch {
        CreateBatch(batch) => Some(batch)
        UpdateBatch(_) => None
      }
    })
    self.grants.push(grant)
    if update is Some(batch) {
      self.batches.push({
        batch: UpdateBatch(batch),
        indices: positions,
        version: target.version,
        user: target.user_id,
      })
      batch.submit_import_update(grant, previous_grants, previous_batches[:])
      if !batch.report().entries.iter().all(row => row.outcome is Updated(_)) {
        return
      }
      if end < indices.length() {
        target = batch.import_update_checkpoint()
      }
      continue end
    }
    let drafts = positions.map(index => self.plan.rows[index].draft.unwrap())
    let batch = target.create_batch(drafts, indices=positions[:])
    self.batches.push({
      batch: CreateBatch(batch),
      indices: positions,
      version: target.version,
      user: target.user_id,
    })
    let outcomes = batch.submit_import(
      grant,
      previous_grants,
      previous_batches[:],
    )
    if self.plan.on_existing is Add &&
      outcomes.iter().any(outcome => !(outcome is Created(_, _))) {
      return
    }
    if outcomes
      .iter()
      .any(outcome => {
        outcome is (Unknown(_) | Rejected(_) | Failed(401 | 403 | 409 | 412))
      }) {
      return
    }
    if end < indices.length() {
      let pending = indices[end:]
        .iter()
        .filter_map(index => self.plan.rows[index].draft)
        .to_array()
      let created : Set[String] = Set([])
      for outcome in outcomes {
        if outcome is Created(key, _) {
          created.insert(key.0)
        }
      }
      target = batch.import_checkpoint(verify=fresh => {
        no_new_import_matches(fresh, pending[:], created, self.plan.on_existing)
      })
    }
    continue end
  }
}

///|
fn no_new_import_matches(
  fresh : @sdk.ImportSnapshot,
  pending : ArrayView[@sdk.NewItem],
  created : Set[String],
  on_existing : ImportExistingPolicy,
) -> Bool {
  guard fresh.schema is Some(schema) else { return false }
  let matches = []
  for draft in pending {
    let prepared = schema.prepare_import_draft(draft.to_json()) catch {
      _ => return false
    }
    matches.push(@duplicates.MatchInput::from_bibliography(prepared.data))
  }
  // Old pairs were already present at planning. Skip keeps its original
  // pending-draft check; Add also checks new keys against the whole library.
  let new_positions : Set[Int32] = Set([])
  for row in fresh.entries {
    let new_key = created.contains(row.item.key.0)
    if !new_key && on_existing is Skip {
      continue
    }
    guard row.item.data is Bibliography(data) else { return false }
    if new_key {
      new_positions.insert(matches.length())
    }
    matches.push(@duplicates.MatchInput::from_bibliography(data))
  }
  @duplicates.find_matches(
    matches,
    selected=index => new_positions.contains(index),
    crossing=on_existing is Skip,
  ).is_empty()
}
