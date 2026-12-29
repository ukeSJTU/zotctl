///|
/// Read-only evidence for an inconclusive receipt or conflict. `Current`
/// records the object version, explicit intent match and retained-data match
/// in that order. A match is not proof that the update caused it.
///
/// ```mbt check
/// test {
///   let intent_matches = (check : @zotctl.ItemUpdateCheck) => {
///     check is Current(_, true, _)
///   }
///   ignore(intent_matches)
/// }
/// ```
pub enum ItemUpdateCheck {
  NotChecked
  Current(ObjectVersion, Bool, Bool)
  Absent
  CheckFailed(Failure)
}

///|
async fn ItemUpdateOperation::check_bibliography_batch(
  self : ItemUpdateOperation,
  batch : Array[(Int32, BibliographyUpdateRow)],
) -> Unit {
  let plan = self.plan
  for (position, _) in batch {
    if self.outcomes[position] is Unknown({ reason: InstanceChanged, .. } as f) {
      raise ClientError(f)
    }
  }
  if !batch
    .iter()
    .any(pair => self.outcomes[pair.0] is (Unknown(_) | Conflict(_))) {
    return
  }
  ignore(plan.items.library.client.attachment_write_server())
  for (position, row) in batch {
    if !(self.outcomes[position] is (Unknown(_) | Conflict(_))) {
      continue
    }
    let check : ItemUpdateCheck = try {
      let current = plan.items.read_bibliography_target(
        row.item.key,
        actual_library?=plan.actual_library,
      )
      Current(
        current.version,
        row.explicit_matches(current),
        row.retained_matches(current),
      )
    } catch {
      ClientError(f) if f.reason is NotFound => Absent
      ClientError(f) if !(f.reason is (InstanceChanged | LibraryMismatch)) =>
        CheckFailed(f)
      e => raise e
    }
    self.checks[position] = check
    if check is Current(version, true, true) &&
      version.0 >= row.item.version.0 &&
      self.unchanged_receipts.contains(position) {
      self.outcomes[position] = Unchanged
    }
  }
}
