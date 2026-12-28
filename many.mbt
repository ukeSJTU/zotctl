///|
pub enum LookupResult {
  Found(Item)
  InvalidKey
  Missing
}

///|
pub struct Lookup {
  index : Int32
  key : String
  result : LookupResult
}

///|
pub struct LookupReport {
  entries : Array[Lookup]
  server_id : ServerId?
  version : LibraryVersion?
  warnings : Array[String]
}

///|
/// Fetch explicit keys from the selected personal or group library. Each
/// distinct input gets one result at its first zero-based index. Children are
/// returned only when explicitly selected; a child does not select its parent.
/// `Missing` means no match was found in a successful scan of that key's batch.
/// A request or protocol failure aborts the entire lookup without a report.
/// Traversal is not a snapshot: check `warnings` for library version changes.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(group).items()
///   let read : async () -> @zotctl.LookupReport = () => {
///     items.get_many(["ABCD2345", "EFGH5678", "ABCD2345"])
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::get_many(
  self : Items,
  keys : Array[String],
) -> LookupReport {
  guard !keys.is_empty() else {
    raise diagnostic(InputError, operation="items.get_many")
  }
  let first : Map[String, Int32] = Map([])
  let valid : Array[ItemKey] = []
  for index, key in keys {
    if first.contains(key) {
      continue
    }
    first[key] = index
    let parsed = ItemKey::parse(key) catch { _ => continue }
    valid.push(parsed)
  }
  let results : Map[String, LookupResult] = Map([])
  let mut version : LibraryVersion? = None
  let mut server_id = None
  let mut changed = false
  for start = 0; start < valid.length(); start = start + 50 {
    let end = if valid.length() - start < 50 {
      valid.length()
    } else {
      start + 50
    }
    let batch = valid[start:end]
    let page = self.scan_pages(
      ItemQuery::new(),
      false,
      None,
      "items.get_many",
      keys=batch.to_owned(),
    )
    if !page.warnings.is_empty() ||
      (version is Some(v) && v.0 != page.version.0) {
      changed = true
    }
    version = Some(page.version)
    server_id = Some(page.server_id)
    for key in batch {
      results[key.0] = if page.records.get(key.0) is Some(item) {
        Found(item)
      } else {
        Missing
      }
    }
  }
  let entries : Array[Lookup] = []
  for key, index in first {
    entries.push({ key, index, result: results.get(key).unwrap_or(InvalidKey), })
  }
  {
    entries,
    server_id,
    version,
    warnings: if changed {
      ["LIBRARY_CHANGED"]
    } else {
      []
    },
  }
}
