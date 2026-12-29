///|
const GET_ATTACHMENT = "attachments.get"

///|
/// Read an attachment record in the selected library, preserving its raw data.
/// No file address or local file is read.
///
/// ```mbt check
/// test {
///   let attachments = @zotctl.Client::new().personal_library().attachments()
///   let key = @zotctl.ItemKey::parse("AAAA2345")
///   let read : async () -> @zotctl.Item = () => attachments.get(key)
///   ignore(read)
/// }
/// ```
pub async fn Attachments::get(self : Attachments, key : ItemKey) -> Item {
  let item = self.read_record(key, GET_ATTACHMENT)
  guard item.data is Attachment else {
    raise diagnostic(
      InputError,
      operation=GET_ATTACHMENT,
      status=200,
      item_key=key,
    )
  }
  ignore(item.parent_key(operation=GET_ATTACHMENT))
  item.check_attachment_metadata(GET_ATTACHMENT)
  item
}

///|
fn Item::check_attachment_metadata(
  self : Item,
  operation : String,
) -> Unit raise ClientError {
  guard self.data is Attachment && self.raw is { "data": Object(fields), .. } else {
    return
  }
  for name in ["linkMode", "contentType"] {
    if fields.get(name) is Some(value) && !(value is String(_)) {
      raise diagnostic(InvalidResponse, operation~, status=200)
    }
  }
}

///|
async fn Attachments::read_record(
  self : Attachments,
  key : ItemKey,
  operation : String,
) -> Item {
  match
    self.library
    .items()
    .read_detail(key, None, operation, require_instance_on_success=true) {
    Modified(item) => item
    NotModified => raise diagnostic(InvalidResponse, operation~, status=304)
  }
}

///|
fn Request::requires_attachment_instance(self : Request) -> Bool {
  self.operation == GET_ATTACHMENT || self.operation == LIST_ATTACHMENTS
}

///|
const LIST_ATTACHMENTS = "attachments.list"

///|
/// Read all direct children of a bibliographic parent in the selected library,
/// then apply pagination to attachment records only. No file addresses are read.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   let attachments = @zotctl.Client::new().group_library(group).attachments()
///   let parent = @zotctl.ItemKey::parse("PPPP2345")
///   let read : async () -> @zotctl.Page[@zotctl.Item] = () => {
///     attachments.list(parent, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Attachments::list(
  self : Attachments,
  parent : ItemKey,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
) -> Page[Item] {
  let operation = LIST_ATTACHMENTS
  if all && (start is Some(_) || limit is Some(_)) {
    raise diagnostic(InputError, operation~)
  }
  let (offset, size) = (start.unwrap_or(0), limit.unwrap_or(20))
  let query = ItemQuery::new()
  query.check_bounds(offset, size, None, operation)
  let parent_item = self.read_record(parent, operation)
  guard parent_item.data is Bibliography(_) else {
    raise diagnostic(InputError, operation~, status=200, item_key=parent)
  }
  ignore(parent_item.parent_key(operation~))
  let items = self.library.items()
  let records : Map[String, Item] = Map([])
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard parent_item.raw is { "library": { "id": parent_library_id, .. }, .. } else {
    raise invalid
  }
  let version = for page_start = 0, page_limit = 100, expected = None {
    let page = items.fetch_page(
      query,
      DirectChildren(parent),
      page_start,
      page_limit,
      None,
      operation,
    )
    if expected is Some(identity) && identity != (page.total, page.version.0) {
      raise invalid
    }
    for item in page.entries {
      item.check_attachment_metadata(operation)
      guard item.raw is { "library": { "id": child_library_id, .. }, .. } &&
        child_library_id == parent_library_id else {
        raise invalid
      }
      match records.get(item.key.0) {
        Some(previous) => if previous.raw != item.raw { raise invalid }
        None => records[item.key.0] = item
      }
    }
    guard page.next_start is Some(next) else {
      guard records.length() == page.total else { raise invalid }
      break page.version
    }
    continue next,
      if page.total - next < 100 {
        page.total - next
      } else {
        100
      },
      Some((page.total, page.version.0))
  }
  let attachments = records
    .values()
    .filter(item => item.data is Attachment)
    .to_array()
  let total = attachments.length()
  let entries = []
  let mut index = 0
  for item in attachments {
    if index >= offset && (all || entries.length() < size) {
      entries.push(item)
    }
    index += 1
  }
  let next = if offset < total && entries.length() < total - offset {
    Some(offset + entries.length())
  } else {
    None
  }
  {
    identity: None,
    entries,
    total,
    next_start: next,
    start: offset,
    limit: if all {
      None
    } else {
      Some(size)
    },
    server_id: parent_item.server_id,
    version,
    sources: Map([]),
    warnings: [],
  }
}
