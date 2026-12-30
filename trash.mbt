///|
/// `Direct` means the item carries its own deletion marker. `Inherited`
/// names the directly deleted ancestor that explains an unmarked row. Neither
/// is evidence of permission to restore or delete.
///
/// ```mbt check
/// test {
///   let direct = (source : @zotctl.TrashSource) => source is Direct
///   ignore(direct)
/// }
/// ```
pub enum TrashSource {
  Direct
  Inherited(ItemKey)
}

///|
/// The original item and verified trash provenance.
///
/// ```mbt check
/// test {
///   let key = (entry : @zotctl.TrashEntry) => entry.item.key
///   ignore(key)
/// }
/// ```
pub struct TrashEntry {
  item : Item
  source : TrashSource
}

///|
const LIST_TRASH = "items.list_trash"

///|
/// Browse the selected library's trash. `top` excludes all child records,
/// including directly deleted children. Validation reads the complete scope at
/// one library version. Entries are sorted by object version descending and
/// key ascending before local pagination. No write authorization is requested.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let read : async () -> @zotctl.Page[@zotctl.TrashEntry] = () => {
///     items.list_trash(top=true, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::list_trash(
  self : Items,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
  top~ : Bool = false,
) -> Page[TrashEntry] {
  let (offset, size) = record_page_bounds(start, limit, all, LIST_TRASH)
  let (scan, entries) = self.scan_trash(top, LIST_TRASH)
  entries.sort_by((a, b) => {
    let version = b.item.version.0.compare(a.item.version.0)
    if version == 0 {
      a.item.key.0.lexical_compare(b.item.key.0)
    } else {
      version
    }
  })
  scan.page(entries, offset, size, all)
}

///|
async fn Items::scan_trash(
  self : Items,
  top : Bool,
  operation : String,
) -> (RecordScan, Array[TrashEntry]) {
  let route = trash_route(top)
  let client = self.library.client
  let library = self.library.target_id()
  let (server_id, headers) = client.bound_headers(strict_instance=true)
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard server_id.safe_for_report() else { raise invalid }
  let entries = []
  let by_key : Map[String, Item] = Map([])
  let mut personal_users = NoPersonalUser
  for start = 0, limit = 100, expected = None {
    let path = "\{route}?start=\{start}&limit=\{limit}&sort=dateModified&direction=desc"
    let request_url = client.url + library.api_path() + "/" + path
    let reply = client.read(
      {
        url: request_url,
        operation,
        headers,
        require_instance_on_success: true,
      },
      strict_instance=true,
    )
    let page = decode_page(
      path, library, reply, server_id, start, limit, operation,
    )
    if expected is Some((version, total)) {
      guard version == page.version.0 else {
        raise diagnostic(VersionConflict, operation~, status=200)
      }
      guard total == page.total else { raise invalid }
    }
    if reply.headers.get("Link") is Some(link) {
      check_item_page_link(
        link,
        request_url,
        page,
        "dateModified",
        strict_relations=true,
        operation~,
      )
    }
    personal_users = personal_users.merge(page.personal_users)
    guard !(personal_users is ConflictingPersonalUsers) else {
      raise diagnostic(LibraryMismatch, operation~, status=200)
    }
    for item in page.entries {
      guard item.version.0 <= page.version.0 && !by_key.contains(item.key.0) else {
        raise invalid
      }
      by_key[item.key.0] = item
      entries.push(item)
    }
    guard page.next_start is Some(next) else {
      let scan : RecordScan = {
        entries,
        server_id,
        version: page.version,
        personal_users,
      }
      let trash = entries.map(item => {
        let parent_key = item.parent_key(operation~)
        let child_type = item.item_type
          is ("attachment" | "note" | "annotation")
        guard ((!top && child_type) || parent_key is None) &&
          (
            (!item.trash_embedded_image() && item.item_type != "annotation") ||
            parent_key is Some(_)
          ) else {
          raise invalid
        }
        if parent_key is Some(key) && by_key.get(key.0) is Some(parent) {
          guard trash_child_parent_matches(item, parent) else { raise invalid }
        }
        let source = if item.has_direct_deletion_marker(operation) {
          Direct
        } else {
          guard parent_key is Some(key) && by_key.get(key.0) is Some(parent) else {
            raise invalid
          }
          if parent.has_direct_deletion_marker(operation) {
            Inherited(key)
          } else {
            // Only an annotation may inherit through an unmarked parent.
            guard item.item_type == "annotation" &&
              parent.parent_key(operation~) is Some(grandparent_key) &&
              by_key.get(grandparent_key.0) is Some(grandparent) &&
              trash_child_parent_matches(parent, grandparent) &&
              grandparent.has_direct_deletion_marker(operation) else {
              raise invalid
            }
            Inherited(grandparent_key)
          }
        }
        { item, source, }
      })
      break (scan, trash)
    }
    continue next,
      (page.total - next).min(100),
      Some((page.version.0, page.total))
  }
}

///|
fn Item::has_direct_deletion_marker(
  self : Item,
  operation : String,
) -> Bool raise ClientError {
  match self.raw {
    { "data": { "deleted": True, .. }, .. } => true
    { "data": { "deleted": False, .. }, .. } => false
    // Read the original token: rounding or underflow is not deletion evidence.
    { "data": { "deleted": Number(_, repr=Some(_)) as value, .. }, .. } if bibliography_tag_type(
        value,
      )
      is Some(flag) => flag == 1
    { "data": { "deleted": _, .. }, .. } =>
      raise diagnostic(InvalidResponse, operation~, status=200)
    _ => false
  }
}

///|
fn trash_route(top : Bool) -> String {
  if top {
    "items/trash/top"
  } else {
    "items/trash"
  }
}

///|
fn Item::trash_embedded_image(self : Item) -> Bool {
  self.item_type == "attachment" &&
  self.raw is { "data": { "linkMode": String("embedded_image"), .. }, .. }
}

///|
fn trash_child_parent_matches(child : Item, parent : Item) -> Bool {
  if child.item_type == "annotation" {
    guard parent.item_type == "attachment" &&
      parent.raw is { "data": Object(fields), .. } else {
      return false
    }
    fields.get("linkMode")
    is (None | Some(String("imported_file" | "imported_url" | "linked_file"))) &&
    fields.get("contentType")
    is (None
    | Some(String("application/pdf" | "application/epub+zip" | "text/html")))
  } else if child.item_type == "attachment" {
    guard child.raw is { "data": Object(fields), .. } else { return false }
    match fields.get("linkMode") {
      Some(String("embedded_image")) => parent.item_type == "note"
      None
      | Some(
        String("imported_file" | "imported_url" | "linked_file" | "linked_url"),
      ) => parent.data is Bibliography(_)
      _ => false
    }
  } else {
    parent.data is Bibliography(_)
  }
}
