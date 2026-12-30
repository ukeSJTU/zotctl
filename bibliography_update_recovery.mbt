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
  batch : Array[(Int32, ItemUpdateRow)],
) -> Unit {
  let plan = self.plan
  for (position, _) in batch {
    if self.outcomes[position] is Unknown({ reason: InstanceChanged, .. } as f) {
      raise ClientError(f)
    }
    if plan.kind is (DirectTags(_) | ImportMembership(_)) &&
      self.outcomes[position] is Unknown({ reason: LibraryMismatch, .. } as f) {
      raise ClientError(f)
    }
  }
  if !batch
    .iter()
    .any(pair => self.outcomes[pair.0] is (Unknown(_) | Conflict(_))) {
    return
  }
  self.confirm_membership_before_result()
  ignore(plan.items.library.client.attachment_write_server())
  let observed : Array[(Int32, ItemUpdateRow, ItemUpdateCheck)] = []
  for (position, row) in batch {
    if !(self.outcomes[position] is (Unknown(_) | Conflict(_))) {
      continue
    }
    let check : ItemUpdateCheck = try {
      let current = plan.read_update_target(row.item.key)
      if plan.kind is DirectTags(binding) {
        self.confirm_tag_parent(binding, row.item.key)
      }
      Current(
        current.version,
        plan.kind.matches_intent(row, current),
        if plan.kind is ImportMembership(_) {
          row.retained_import_fields(current)
        } else {
          row.retained_matches(current, direct_tags=plan.kind is DirectTags(_))
        },
      )
    } catch {
      ClientError(f) if f.reason is NotFound => Absent
      ClientError(f) if !(f.reason is (InstanceChanged | LibraryMismatch)) =>
        CheckFailed(f)
      e => raise e
    }
    if plan.kind is DirectMembership(_) {
      observed.push((position, row, check))
    } else {
      self.apply_item_update_check(position, row, check)
    }
  }
  if plan.kind is DirectMembership(_) {
    self.confirm_membership_before_result()
    for (position, row, check) in observed {
      self.apply_item_update_check(position, row, check)
    }
  }
}

///|
fn ItemUpdateOperation::apply_item_update_check(
  self : ItemUpdateOperation,
  position : Int32,
  row : ItemUpdateRow,
  check : ItemUpdateCheck,
) -> Unit {
  self.checks[position] = check
  if !(self.plan.kind is ImportMembership(_)) &&
    check is Current(version, true, true) &&
    version.0 >= row.item.version.0 &&
    self.unchanged_receipts.contains(position) {
    self.outcomes[position] = Unchanged
  }
}
