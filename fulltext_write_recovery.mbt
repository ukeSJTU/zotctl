///|
/// Read-only evidence following an uncertain write or library conflict.
/// `Matches` includes the exact content and every statistic explicitly sent;
/// it does not establish who wrote the matching value or when.
///
/// ```mbt check
/// test {
///   let matches = (check : @zotctl.FulltextWriteCheck) => check is Matches
///   ignore(matches)
/// }
/// ```
pub enum FulltextWriteCheck {
  NotChecked
  Matches
  Differs
  Unconfirmed
}

///|
async fn FulltextWriteOperation::check_fulltext_write(
  self : FulltextWriteOperation,
  report : FulltextWriteReport,
) -> FulltextWriteReport {
  let plan = self.plan
  let mut latest = report
  let mut changed_instance = false
  for index, row in report.entries {
    if @async.is_being_cancelled() {
      @async.pause()
    }
    if changed_instance || !(row.outcome is (Unknown(_) | VersionConflict(_))) {
      continue
    }
    let original = plan.rows[index]
    let check = try {
      let current = plan.fulltext.fulltext_write_read(original.update, accept_target=now => {
        original.library_id == Some(now.record_library_id()) &&
        original.observed is Some((old, _)) &&
        same_fulltext_write_target(old, now)
      })
      if current.observed is None {
        Unconfirmed
      } else if current.disposition is Identical {
        Matches
      } else {
        Differs
      }
    } catch {
      ClientError(failure) if failure.reason is InstanceChanged => {
        changed_instance = true
        Unconfirmed
      }
      e => raise e
    }
    latest = {
      ..latest,
      entries: latest.entries.mapi((position, entry) => {
        if position == index {
          { ..entry, check, }
        } else {
          entry
        }
      }),
    }
    self.result = Some(latest)
  }
  latest
}
