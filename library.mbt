///|
pub enum LibraryEntry {
  Personal
  Group(Group)
}

///|
pub struct LibraryList {
  server_id : ServerId
  entries : Array[LibraryEntry]
  start : Int32
  total : Int32
  limit : Int32?
  next_start : Int32?
}

///|
const LIST_LIBRARIES = "libraries.list"

///|
/// Read selectable libraries on Zotero 10 / API v3. The personal library
/// occupies offset zero, before the locally visible groups in service order.
/// The default page is `start=0, limit=20`; pass `next_start` to continue.
/// With `all`, omit both bounds. The scan keeps the first group per ID and
/// reports the number of returned entries as its total.
/// Pages are not a snapshot: changes can cause skips or repeated groups.
/// Group metadata versions do not describe library contents or permissions.
///
/// ```mbt check
/// test {
///   let client = @zotctl.Client::new()
///   let read : async () -> @zotctl.LibraryList = () => {
///     client.list_libraries(limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Client::list_libraries(
  self : Client,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> LibraryList {
  if all {
    guard start is None && limit is None else {
      raise diagnostic(InputError, operation=LIST_LIBRARIES)
    }
    return self.scan_libraries()
  }
  let (start, limit) = (start.unwrap_or(0), limit.unwrap_or(20))
  guard start >= 0 && limit > 0 else {
    raise diagnostic(InputError, operation=LIST_LIBRARIES)
  }
  let (server_id, page) = self.read_group_page(
    (start - 1).max(0),
    if start == 0 {
      (limit - 1).max(1)
    } else {
      limit
    },
  )
  let total = library_total(page.total)
  let entries : Array[LibraryEntry] = if start == 0 { [Personal] } else { [] }
  if start != 0 || limit > 1 {
    for group in page.entries {
      entries.push(Group(group))
    }
  }
  let next = start + entries.length()
  {
    server_id,
    entries,
    start,
    total,
    limit: Some(limit),
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
  }
}

///|
fn library_total(group_total : Int32) -> Int32 raise ClientError {
  guard group_total < 2147483647 else {
    raise diagnostic(InvalidResponse, operation=LIST_LIBRARIES, status=200)
  }
  group_total + 1
}

///|
async fn Client::scan_libraries(self : Client) -> LibraryList {
  let entries : Array[LibraryEntry] = [Personal]
  let seen : Set[Int64] = Set([])
  for offset = 0, bound = 2147483647 {
    let (server_id, page) = self.read_group_page(
      offset,
      (bound - offset).min(100),
    )
    // Even a total outside the current scan bound must fit with personal.
    ignore(library_total(page.total))
    let bound = bound.min(page.total)
    for group in page.entries {
      if !seen.contains(group.id.0) {
        seen.insert(group.id.0)
        entries.push(Group(group))
      }
    }
    let next = offset + page.entries.length()
    if next >= bound {
      break {
        server_id,
        entries,
        start: 0,
        total: entries.length(),
        limit: None,
        next_start: None,
      }
    }
    continue next, bound
  }
}
