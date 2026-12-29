///|
/// A read-only check after an uncertain collection write. These keys are
/// candidates, never proof that the write created a particular collection.
/// The boolean reports whether the candidate scan was complete.
///
/// ```mbt check
/// test {
///   let complete = (check : @zotctl.CollectionWriteCheck) => {
///     check is CollectionCandidates(_, true)
///   }
///   ignore(complete)
/// }
/// ```
pub enum CollectionWriteCheck {
  NoCollectionCheck
  CollectionCandidates(ReadOnlyArray[CollectionKey], Bool)
  CurrentCollection(CollectionWriteObservation)
  CollectionKeyAbsent
}

///|
/// Safe current evidence for a known key. `matches` indicates that the
/// expected name and parent were observed with an applicable object version.
/// PUT also requires an explicit empty `relations` object. A match does not
/// attribute the observed state to this write.
///
/// ```mbt check
/// test {
///   let matches = (row : @zotctl.CollectionWriteObservation) => row.matches
///   ignore(matches)
/// }
/// ```
pub struct CollectionWriteObservation {
  key : CollectionKey
  name : String
  parent : CollectionKey?
  version : ObjectVersion
  matches : Bool
}

///|
async fn CollectionWriteOperation::check_collection_receipt(
  self : CollectionWriteOperation,
  report : CollectionWriteReport,
  grant : Authorization,
) -> CollectionWriteReport {
  let plan = self.plan
  let actual = match plan.actual_library {
    Some(_) => plan.actual_library
    None => self.receipt_library
  }
  let mut candidates : CollectionCandidateScan? = None
  let mut changed_instance = false
  let rows = []
  for i in 0..<report.entries.length() {
    let result = report.entries[i]
    let change = plan.entries[i]
    let uncertain = result.outcome is (Unknown(f) | CollectionConflict(f)) &&
      !(f.reason is InstanceChanged)
    let check = if changed_instance || !uncertain {
      NoCollectionCheck
    } else if change.key is None {
      let scan = match candidates {
        Some(scan) => scan
        None => {
          let scan = plan.scan_collection_candidates(actual)
          candidates = Some(scan)
          changed_instance = scan.instance_changed
          scan
        }
      }
      let keys = []
      let mut complete = scan.complete
      for row in scan.rows {
        if row.name == change.name &&
          row.parent.map(k => k.0) == change.parent.map(k => k.0) {
          if is_not_write_secret(row.key.0, grant, self.token) {
            keys.push(row.key)
          } else {
            complete = false
          }
        }
      }
      CollectionCandidates(ReadOnlyArray::from_array(keys), complete)
    } else {
      let key = change.key.unwrap()
      self.check_collection_key(change, key, grant) catch {
        e => {
          if @async.is_being_cancelled() {
            raise e
          }
          if e is ClientError(f) && f.reason is InstanceChanged {
            changed_instance = true
          }
          NoCollectionCheck
        }
      }
    }
    rows.push({ ..result, check, })
  }
  { ..report, entries: ReadOnlyArray::from_array(rows), }
}

///|
async fn CollectionWriteOperation::check_collection_key(
  self : CollectionWriteOperation,
  change : CollectionWriteChange,
  key : CollectionKey,
  grant : Authorization,
) -> CollectionWriteCheck {
  let plan = self.plan
  let row = plan.collections.collection_write_detail(key, plan.actual_library)
  guard row is Some(row) else {
    ignore(plan.collections.confirm_collection_group_absence(key))
    return CollectionKeyAbsent
  }
  guard row.server_id.0 == plan.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=COLLECTION_WRITE)
  }
  guard is_not_write_secret(row.key.0, grant, self.token) &&
    !row.name.contains(grant.key) &&
    !row.name.contains(self.token) &&
    (
      row.parent is None ||
      is_not_write_secret(row.parent.unwrap().0, grant, self.token)
    ) else {
    return NoCollectionCheck
  }
  let relations_match = if plan.kind is CollectionPut(_, _) {
    row.raw is { "data": { "relations": Object(relations), .. }, .. } &&
    relations.is_empty()
  } else {
    true
  }
  let matches = row.name == change.name &&
    row.parent.map(k => k.0) == change.parent.map(k => k.0) &&
    (change.before is None || row.version.0 > change.before.unwrap().version.0) &&
    relations_match
  CurrentCollection({
    key: row.key,
    name: row.name,
    parent: row.parent,
    version: row.version,
    matches,
  })
}

///|
priv struct CollectionCandidateScan {
  rows : Array[Collection]
  complete : Bool
  instance_changed : Bool
}

///|
async fn CollectionWritePreview::scan_collection_candidates(
  self : CollectionWritePreview,
  actual : Int64?,
) -> CollectionCandidateScan {
  let rows = []
  let seen = Set([])
  let mut actual = actual
  for offset = 0, limit = 100, previous = None {
    let result = self.collections.read_collection_list(
      offset,
      limit,
      false,
      None,
      None,
      COLLECTION_WRITE,
      write_library?=actual,
    ) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        return {
          rows,
          complete: false,
          instance_changed: e is ClientError(f) && f.reason is InstanceChanged,
        }
      }
    }
    guard result is Modified(page) else { break }
    if page.server_id.0 != self.server_id.0 {
      return { rows, complete: false, instance_changed: true, }
    }
    if previous is Some((version, total)) &&
      (page.version.0 != version || page.total != total) {
      break
    }
    for row in page.entries {
      if seen.contains(row.key.0) {
        return { rows, complete: false, instance_changed: false, }
      }
      seen.insert(row.key.0)
      rows.push(row)
    }
    if actual is None && page.entries is [first, ..] {
      actual = Some(first.library_id)
    }
    guard page.next_start is Some(next) else {
      return {
        rows,
        complete: rows.length() == page.total,
        instance_changed: false,
      }
    }
    continue next,
      (page.total - next).min(100),
      Some((page.version.0, page.total))
  }
  { rows, complete: false, instance_changed: false, }
}
