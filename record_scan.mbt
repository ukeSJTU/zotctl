///|
fn Request::requires_record_instance(self : Request) -> Bool {
  self.operation
  is (GET_ATTACHMENT
  | LIST_ATTACHMENTS
  | CHECK_ATTACHMENT_CREATE
  | ATTACHMENT_UPLOAD
  | FULLTEXT_CHANGES
  | FULLTEXT_ATTACHMENT
  | FULLTEXT_GET
  | GET_TAG
  | TAG_DELETE
  | LIST_TAGS
  | LIST_ITEM_TAGS
  | LIST_TRASH
  | LIST_TRASH_TAGS
  | TRASH_DELETE
  | SCAN_ACTIVE_BIBLIOGRAPHY
  | SCAN_IMPORT) ||
  is_reading_record_operation(self.operation) ||
  self.operation.has_prefix("collections.")
}

///|
fn valid_record_instance(id : String) -> Bool {
  // The HTTP parser folds duplicate values into a comma-separated string.
  !id.trim().is_empty() &&
  !id.contains(",") &&
  !id.iter().any(c => c is ('\u{0000}'..<='\u{001F}' | '\u{007F}'))
}

///|
fn ServerId::safe_for_report(id : ServerId) -> Bool {
  id.0
  .iter()
  .all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '-' | '_' | ':'))
}

///|
async fn Items::read_record(
  self : Items,
  key : ItemKey,
  operation : String,
) -> Item {
  match
    self.read_detail(key, None, operation, require_instance_on_success=true) {
    Modified(item) => item
    NotModified => raise diagnostic(InvalidResponse, operation~, status=304)
  }
}

///|
fn record_page_bounds(
  start : Int32?,
  limit : Int32?,
  all : Bool,
  operation : String,
) -> (Int32, Int32) raise ClientError {
  let (offset, size) = (start.unwrap_or(0), limit.unwrap_or(20))
  guard !(all && (start is Some(_) || limit is Some(_))) &&
    offset >= 0 &&
    size > 0 else {
    raise diagnostic(InputError, operation~)
  }
  (offset, size)
}

///|
priv struct RecordScan {
  personal_users : PersonalUsers
  entries : Array[Item]
  server_id : ServerId
  version : LibraryVersion
}

///|
async fn Items::scan_records(
  self : Items,
  scope : ItemPageScope,
  anchor : Item?,
  operation : String,
  validate~ : (Item) -> Unit raise ClientError = _ => (),
) -> RecordScan {
  let query = ItemQuery::new()
  let records : Map[String, Item] = Map([])
  let entries = []
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let mut library_id = anchor.map(item => item.record_library_id())
  let mut personal_users = match anchor {
    Some(item) => NoPersonalUser.observe(item)
    None => NoPersonalUser
  }
  for start = 0, limit = 100, expected = None {
    let page = self.fetch_page(query, scope, start, limit, None, operation)
    if expected is Some(identity) && identity != (page.total, page.version.0) {
      raise invalid
    }
    personal_users = personal_users.merge(page.personal_users)
    for item in page.entries {
      validate(item)
      let row_id = item.record_library_id()
      match library_id {
        None => library_id = Some(row_id)
        Some(id) => if row_id != id { raise invalid }
      }
      match records.get(item.key.0) {
        Some(previous) => if previous.raw != item.raw { raise invalid }
        None => {
          records[item.key.0] = item
          entries.push(item)
        }
      }
    }
    guard page.next_start is Some(next) else {
      guard records.length() == page.total else { raise invalid }
      break {
        entries,
        server_id: page.server_id,
        version: page.version,
        personal_users,
      }
    }
    continue next,
      (page.total - next).min(100),
      Some((page.total, page.version.0))
  }
}

///|
fn Item::record_library_id(self : Item) -> String {
  // The decoder requires an unsigned integer. Compare its preserved digits:
  // JSON equality compares numbers as Double, which can round distinct IDs.
  match self.raw {
    { "library": { "id": id, .. }, .. } => id.stringify()
    _ => abort("decoded item missing library id")
  }
}

///|
fn[T] RecordScan::page(
  self : RecordScan,
  matches : Array[T],
  offset : Int32,
  size : Int32,
  all : Bool,
) -> Page[T] {
  let total = matches.length()
  let first = offset.min(total)
  let length = if all { total } else { size.min(total - first) }
  let next = first + length
  {
    identity: None,
    personal_users: self.personal_users,
    entries: matches[first:next].to_owned(),
    total,
    next_start: if next < total {
      Some(next)
    } else {
      None
    },
    start: offset,
    limit: if all {
      None
    } else {
      Some(size)
    },
    server_id: self.server_id,
    version: self.version,
    sources: Map([]),
    warnings: [],
  }
}
