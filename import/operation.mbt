///|
/// A result in source order. A planned create with no write result was not
/// dispatched. `before_version` identifies the batch's write precondition.
///
/// ```mbt check
/// test {
///   let position = (result : @import.ImportResult) => result.entry.index
///   ignore(position)
/// }
/// ```
pub struct ImportResult {
  entry : ImportEntry
  before_version : @sdk.LibraryVersion?
  personal_user_id : Int64?
  write_result : ImportWriteOutcome?
}

///|
/// A write result with keys withheld if they collide with a credential or token.
///
/// ```mbt check
/// test {
///   let confirmed = (outcome : @import.ImportWriteOutcome) => {
///     outcome is Created(_, _)
///   }
///   ignore(confirmed)
/// }
/// ```
pub enum ImportWriteOutcome {
  Created(@sdk.ItemKey?, @sdk.ObjectVersion)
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
  batch : @sdk.CreateBatchOperation
  indices : Array[Int32]
  version : @sdk.LibraryVersion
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
    })
  for attempt in self.batches {
    if attempt.batch.outcomes() is Some(outcomes) {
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
          personal_user_id: attempt.batch
          .import_user_id()
          .filter(user => self.allows_identifier(user.to_string())),
          write_result: Some(self.report_write(outcome)),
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
  .all(attempt => attempt.batch.allows_import_identifier(identifier))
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
  let drafts = []
  for index, row in self.plan.rows {
    if row.draft is Some(draft) {
      indices.push(index)
      drafts.push(draft)
    }
  }
  let mut target = self.plan.target
  for start = 0; start < drafts.length(); {
    let end = (start + 50).min(drafts.length())
    target.revalidate()
    guard authorize() is Some(grant) else {
      self.authorization_missing = true
      return
    }
    guard !self.grants.iter().any(previous => physical_equal(previous, grant)) else {
      raise ReusedAuthorization
    }
    let previous_grants = self.grants[:]
    let previous_batches = self.batches.map(attempt => attempt.batch)
    self.grants.push(grant)
    let batch = target.create_batch(
      drafts[start:end].to_owned(),
      indices=indices[start:end],
    )
    self.batches.push({
      batch,
      indices: indices[start:end].to_owned(),
      version: target.version,
    })
    let outcomes = batch.submit_import(
      grant,
      previous_grants,
      previous_batches[:],
    )
    if outcomes
      .iter()
      .any(outcome => {
        outcome is (Unknown(_) | Rejected(_) | Failed(401 | 403 | 409 | 412))
      }) {
      return
    }
    if end < drafts.length() {
      let created : Set[String] = Set([])
      for outcome in outcomes {
        if outcome is Created(key, _) {
          created.insert(key.0)
        }
      }
      target = batch.import_checkpoint(verify=fresh => {
        no_new_import_matches(fresh, drafts[end:], created)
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
) -> Bool {
  guard fresh.schema is Some(schema) else { return false }
  let matches = []
  for draft in pending {
    let prepared = schema.prepare_import_draft(draft.to_json()) catch {
      _ => return false
    }
    matches.push(@duplicates.MatchInput::from_bibliography(prepared.data))
  }
  let split = matches.length()
  for row in fresh.entries {
    if created.contains(row.item.key.0) {
      guard row.item.data is Bibliography(data) else { return false }
      matches.push(@duplicates.MatchInput::from_bibliography(data))
    }
  }
  @duplicates.find_matches(
    matches,
    selected=index => index < split,
    crossing=true,
  ).is_empty()
}
