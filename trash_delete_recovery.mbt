///|
/// Current readback evidence, not attribution to the DELETE. `ItemAbsent`
/// requires both a matching detail 404 and a subsequent complete versions
/// response from the original library that omits the key.
///
/// ```mbt check
/// test {
///   let absent = (check : @zotctl.TrashDeleteCheck) => check is ItemAbsent
///   ignore(absent)
/// }
/// ```
pub enum TrashDeleteCheck {
  ItemNotVerified
  ItemPresent(ObjectVersion)
  ItemAbsent
}

///|
/// Evidence for the original input, even if it was not independently sent.
///
/// ```mbt check
/// test {
///   let original = (row : @zotctl.TrashDeleteUnknownEntry) => row.before
///   ignore(original)
/// }
/// ```
pub struct TrashDeleteUnknownEntry {
  before : TrashDeleteEntry
  check : TrashDeleteCheck
}

///|
async fn TrashDeleteOperation::check_trash_delete(
  self : TrashDeleteOperation,
  result : TrashDeleteReport,
  grant : Authorization,
  hide_delay : (BigInt) -> Bool,
) -> TrashDeleteReport {
  let plan = self.plan
  let items = plan.items
  let user = plan.personal_user_id
  let checks : Map[String, TrashDeleteCheck] = Map([])
  for row in result.unknown_entries {
    if @async.is_being_cancelled() {
      @async.pause()
    }
    let key = row.before.key
    if checks.contains(key.0) {
      continue
    }
    let check = try {
      let item = Some(items.read_delete_target(key, user, hide_delay~)) catch {
        ClientError({ reason: NotFound, .. }) => None
        e => raise e
      }
      match item {
        Some(item) if item.version.0 >= row.before.version.0 &&
          !item.version.0.to_string().contains(grant.key) =>
          ItemPresent(item.version)
        Some(_) => ItemNotVerified
        None => {
          if @async.is_being_cancelled() {
            @async.pause()
          }
          let (version, versions) = items.read_write_item_versions(
            user,
            TRASH_DELETE,
            hide_delay~,
          )
          if version >= plan.library_version.0 && !versions.contains(key.0) {
            ItemAbsent
          } else {
            ItemNotVerified
          }
        }
      }
    } catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        if e
          is ClientError(
            { reason: InstanceChanged | LibraryMismatch | InvalidResponse, .. },
          ) {
          break
        }
        ItemNotVerified
      }
    }
    checks[key.0] = check
    if !(check is ItemNotVerified) {
      self.result = Some({
        ..result,
        unknown_entries: ReadOnlyArray::from_iter(
          result.unknown_entries
          .iter()
          .map(entry => {
            ..entry,
            check: checks.get(entry.before.key.0).unwrap_or(ItemNotVerified),
          }),
        ),
      })
    }
  }
  self.result.unwrap_or(result)
}
