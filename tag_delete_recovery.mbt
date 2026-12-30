///|
/// Current read-only evidence from the original library, not attribution to
/// the DELETE. `TagNotListed` means absent from a verified complete catalogue.
///
/// ```mbt check
/// test {
///   let observed = (check : @zotctl.TagDeleteCheck) => check is TagNotListed
///   ignore(observed)
/// }
/// ```
pub enum TagDeleteCheck {
  TagNotVerified
  TagPresent(ReadOnlyArray[TagDeleteStatistic])
  TagNotListed
}

///|
async fn TagDeleteOperation::check_tag_delete(
  self : TagDeleteOperation,
  result : TagDeleteReport,
  grant : Authorization,
) -> TagDeleteReport {
  let plan = self.plan
  let (scan, user, rows) = plan.tags.library.read_tag_delete_catalog(
    expected_user?=plan.personal_user_id,
    grant~,
  ) catch {
    e => {
      if @async.is_being_cancelled() {
        raise e
      }
      return result
    }
  }
  guard scan.server_id.0 == plan.server_id.0 &&
    user == plan.personal_user_id &&
    scan.version.0 >= plan.library_version.0 &&
    !scan.version.0.to_string().contains(grant.key) else {
    return result
  }
  let snapshot = {
    ..result,
    checked_library_version: Some(scan.version),
    unknown_entries: ReadOnlyArray::from_iter(
      result.unknown_entries
      .iter()
      .map(entry => {
        let matches = rows.filter(row => row.tag == entry.before.name)
        let check = if matches.is_empty() {
          TagNotListed
        } else if matches
          .iter()
          .any(row => {
            row.tag_type.to_string().contains(grant.key) ||
            row.num_items.to_string().contains(grant.key)
          }) {
          TagNotVerified
        } else {
          TagPresent(tag_delete_statistics(matches))
        }
        { ..entry, check, }
      }),
    ),
  }
  self.result = Some(snapshot)
  snapshot
}
