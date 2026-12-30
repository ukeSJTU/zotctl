///|
/// Read-only evidence about the original key, not attribution to this DELETE.
/// A verified absence is absence from current reads of the original library.
///
/// ```mbt check
/// test {
///   let observed_absence = (check : @zotctl.CollectionDeleteCheck) => {
///     check is CollectionAbsent
///   }
///   ignore(observed_absence)
/// }
/// ```
pub enum CollectionDeleteCheck {
  NotVerified
  CollectionPresent(ObjectVersion)
  CollectionAbsent
}

///|
/// An unknown result for one original selector, including duplicate or
/// covered selectors that were not independently sent. `index` is zero-based.
///
/// ```mbt check
/// test {
///   let before = (row : @zotctl.CollectionDeleteUnknownEntry) => row.before
///   ignore(before)
/// }
/// ```
pub struct CollectionDeleteUnknownEntry {
  index : Int32
  before : CollectionDeleteEntry
  check : CollectionDeleteCheck
}

///|
async fn CollectionDeleteOperation::check_collection_delete(
  self : CollectionDeleteOperation,
  result : CollectionDeleteReport,
  grant : Authorization,
) -> CollectionDeleteReport {
  let plan = self.plan
  let hide_delay = (seconds : BigInt) => {
    grant.hides_collection_delete_delay(seconds)
  }
  let checks : Map[String, CollectionDeleteCheck] = Map([])
  let mut stop = false
  for row in result.unknown_entries {
    let key = row.before.key
    if stop {
      break
    }
    if checks.contains(key.0) {
      continue
    }
    let check = {
      let detail = plan.collections.read_collection_detail(
        key,
        None,
        COLLECTION_DELETE,
        write_library?=plan.personal_user_id,
        strict_instance=true,
        hide_delay~,
      ) catch {
        ClientError({ reason: NotFound, .. }) => NotModified
        e => {
          if @async.is_being_cancelled() {
            raise e
          }
          stop = stops_collection_delete_recovery(e)
          checks[key.0] = NotVerified
          continue
        }
      }
      match detail {
        Modified(current) =>
          if current.server_id.0 != plan.server_id.0 {
            stop = true
            NotVerified
          } else if current.version.0 >= row.before.version.0 &&
            !current.version.0.to_string().contains(grant.key) {
            CollectionPresent(current.version)
          } else {
            NotVerified
          }
        NotModified => {
          // A detail 404 may mean the library is unavailable. Verify the
          // original route after this 404, not after an earlier key's 404.
          let tree = Some(
            plan.collections.read_collection_tree(
              plan.personal_user_id,
              hide_delay~,
            ),
          ) catch {
            e => {
              if @async.is_being_cancelled() {
                raise e
              }
              stop = stops_collection_delete_recovery(e)
              None
            }
          }
          if tree is Some(current) &&
            current.server_id.0 == plan.server_id.0 &&
            current.version.0 >= plan.library_version.0 &&
            current.valid_collection_delete_tree() &&
            !current.by_key.contains(key.0) {
            CollectionAbsent
          } else {
            NotVerified
          }
        }
      }
    }
    checks[key.0] = check
    if !(check is NotVerified) {
      let rows = result.unknown_entries
        .iter()
        .map(entry => {
          ..entry,
          check: checks.get(entry.before.key.0).unwrap_or(NotVerified),
        })
      self.result = Some({
        ..result,
        unknown_entries: ReadOnlyArray::from_iter(rows),
      })
    }
  }
  self.result.unwrap_or(result)
}

///|
fn stops_collection_delete_recovery(error : Error) -> Bool {
  error
  is ClientError(
    { reason: InstanceChanged | LibraryMismatch | InvalidResponse, .. },
  )
}
