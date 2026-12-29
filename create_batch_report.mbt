///|
fn has_valid_batch_indices(values : Map[String, Json], length : Int32) -> Bool {
  for key, _ in values {
    guard decimal(key) is Some(i) && i < length && i.to_string() == key else {
      return false
    }
  }
  true
}

///|
fn CreateBatchOperation::decode_batch(
  self : CreateBatchOperation,
  id : ServerId,
  parents : Map[String, ObjectVersion],
  reply : Reply,
  allowed : (String) -> Bool,
) -> Array[CreateOutcome] {
  let ClientError(invalid) = diagnostic(
    InvalidResponse,
    operation=CREATE_BATCH,
    status=200,
  )
  let library = self.items.library.target_id()
  let results = self.unconfirmed(id, parents, invalid)
  let doc = parse_creation_report(reply.body) catch { _ => return results }
  let owners : Map[String, Int32] = Map([])
  let shared : Set[String] = Set([])
  // Evidence is local to a position, even if the report fails global checks.
  for index, result in results {
    guard result is Unknown(u) else { continue }
    let pos = index.to_string()
    fn remember(value : String) -> Unit {
      guard allowed(value) && !u.response_keys.iter().any(key => key.0 == value) else {
        return
      }
      let key = ItemKey::parse(value) catch { _ => return }
      u.response_keys.push(key)
      match owners.get(value) {
        None => owners[value] = index
        Some(first) if first != index => shared.insert(value)
        _ => ()
      }
    }
    if doc is { "successful": Object(objects), .. } &&
      objects.get(pos) is Some({ "key": String(key), .. }) {
      remember(key)
    }
    if doc is { "success": Object(ids), .. } &&
      ids.get(pos) is Some(String(key)) {
      remember(key)
    }
  }
  let count = results.length()
  guard creation_report_maps(doc, reply)
    is Some(
      { successful: objects, success: ids, failed: errors, unchanged: same, },
    ) &&
    has_valid_batch_indices(objects, count) &&
    has_valid_batch_indices(ids, count) &&
    has_valid_batch_indices(errors, count) &&
    has_valid_batch_indices(same, count) else {
    return results
  }
  for index, draft in self.drafts {
    let pos = index.to_string()
    guard !same.contains(pos) else { continue }
    if errors.get(pos) is Some(error) {
      if !objects.contains(pos) &&
        !ids.contains(pos) &&
        error is { "key": "", "message": String(_), "code": code, .. } &&
        decimal(code.stringify()) is Some(n) &&
        n is (400..<600) {
        results[index] = Failed(n)
      }
    } else if objects.get(pos) is Some(obj) &&
      ids.get(pos) is Some(String(key)) &&
      !shared.contains(key) &&
      allowed(key) {
      let item = decode_item(obj, id, library~) catch { _ => continue }
      if item.key.0 == key && matches_note(item, draft.parent) {
        results[index] = Created(item.key, item.version)
      }
    }
  }
  results
}
