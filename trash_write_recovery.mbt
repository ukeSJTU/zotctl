///|
async fn TrashWriteOperation::check_trash_batch(
  self : TrashWriteOperation,
  batch : Array[Int32],
) -> Unit {
  let plan = self.plan
  let items = self.trash_write_items()
  let anonymous = plan.library is Personal && plan.actual_library == Some(0L)
  let mut anonymous_conflict : Reason? = if anonymous &&
    self.stopped is Some({ reason: LibraryMismatch, .. }) {
    Some(LibraryMismatch)
  } else {
    None
  }
  for position in batch {
    if self.outcomes[position] is Missing(_) {
      self.checks[position] = Absent
      continue
    }
    if self.outcomes[position]
      is Unknown({ reason: InstanceChanged | LibraryMismatch, .. } as f) {
      self.checks[position] = CheckFailed(f)
      continue
    }
    if !(self.outcomes[position] is (Unknown(_) | Conflict(_))) {
      continue
    }
    let entry = plan.entries[position]
    if anonymous_conflict is Some(reason) {
      let ClientError(f) = diagnostic(
        reason,
        operation=TRASH_WRITE,
        item_key=entry.key,
      )
      self.checks[position] = CheckFailed(f)
      continue
    }
    self.checks[position] = try {
      let current = items.read_trash_write_target(
        entry.key,
        plan.actual_library,
        catalog_version=plan.schema_version,
      )
      let marker = current.has_direct_deletion_marker(TRASH_WRITE)
      Current(
        current.version,
        marker == entry.will_be_deleted,
        retained_trash_fields(
          plan.snapshots[entry.key.0],
          current,
          restoring=!entry.will_be_deleted,
        ),
      )
    } catch {
      ClientError(f) if f.reason is NotFound => Absent
      ClientError(f) => {
        if anonymous && f.reason is (LibraryMismatch | InstanceChanged) {
          anonymous_conflict = Some(f.reason)
        }
        CheckFailed(f)
      }
      e => raise e
    }
  }
}
