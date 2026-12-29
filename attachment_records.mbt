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
  let item = self.library.items().read_record(key, GET_ATTACHMENT)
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
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  let items = self.library.items()
  let parent_item = items.read_record(parent, operation)
  guard parent_item.data is Bibliography(_) else {
    raise diagnostic(InputError, operation~, status=200, item_key=parent)
  }
  ignore(parent_item.parent_key(operation~))
  let scan = items.scan_records(
    DirectChildren(parent),
    Some(parent_item),
    operation,
    validate=item => item.check_attachment_metadata(operation),
  )
  scan.page(
    scan.entries.filter(item => item.data is Attachment),
    offset,
    size,
    all,
  )
}
