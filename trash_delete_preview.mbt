///|
const TRASH_DELETE = "items.delete"

///|
/// One original input, with its witnessed version and independently targeted
/// root. `index` and `duplicate_of` are zero-based. When `root` differs from
/// `key`, a selected ancestor covers this input.
///
/// ```mbt check
/// test {
///   let root = (row : @zotctl.TrashDeleteEntry) => row.root
///   ignore(root)
/// }
/// ```
pub struct TrashDeleteEntry {
  index : Int32
  key : ItemKey
  version : ObjectVersion
  root : ItemKey
  duplicate_of : Int32?
}

///|
/// One visible item that Zotero can erase, including items without a direct
/// trash flag. `root` names the selected key responsible for the cascade.
///
/// ```mbt check
/// test {
///   let is_direct = (row : @zotctl.TrashDeleteImpact) => row.directly_deleted
///   ignore(is_direct)
/// }
/// ```
pub struct TrashDeleteImpact {
  key : ItemKey
  item_type : String
  directly_deleted : Bool
  root : ItemKey
}

///|
/// A read-only preview of irreversible native item erasure. Visible impact
/// may be incomplete. Zotero can erase unmarked child notes, attachments,
/// annotations and embedded images, and remove storage directories, caches,
/// reading settings and collection memberships. It can remove incoming
/// relations and save those source items. Erasing a group file attachment may
/// also clear synced personal reading settings. Zotctl does not itself read
/// or write attachment files, remote paths or settings. This preview promises
/// neither rollback nor successful deletion from disk. An anonymous personal
/// library (`Some(0)`) is preview-only.
///
/// ```mbt check
/// test {
///   let impact = (plan : @zotctl.TrashDeletePreview) => plan.impact
///   ignore(impact)
/// }
/// ```
pub struct TrashDeletePreview {
  server_id : ServerId
  library : LibraryId
  personal_user_id : Int64?
  library_version : LibraryVersion
  batch : Bool
  entries : ReadOnlyArray[TrashDeleteEntry]
  roots : ReadOnlyArray[ItemKey]
  impact : ReadOnlyArray[TrashDeleteImpact]
  priv items : Items
  priv versions : Map[String, Int64]
  priv evidence : Map[String, TrashDeleteEvidence]
}

///|
/// Preview permanently erasing a directly trashed item. This read never
/// authorizes a write. Zotero may permanently erase children and storage.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let preview = async fn() { items.delete(key) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::delete(self : Items, key : ItemKey) -> TrashDeletePreview {
  self.preview_trash_delete([key], false)
}

///|
/// Preview one physical batch of 1–50 original keys. A duplicate or a key
/// covered by a selected ancestor is retained but not independently targeted.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let preview = async fn() { items.delete_many([key, key]) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::delete_many(
  self : Items,
  keys : Array[ItemKey],
) -> TrashDeletePreview {
  guard keys.length() >= 1 && keys.length() <= 50 else {
    raise diagnostic(InputError, operation=TRASH_DELETE)
  }
  self.preview_trash_delete(keys.copy(), true)
}

///|
async fn Items::preview_trash_delete(
  self : Items,
  keys : Array[ItemKey],
  batch : Bool,
  expected? : TrashDeletePreview,
  hide_delay? : (BigInt) -> Bool,
) -> TrashDeletePreview {
  let client = self.library.client
  let library = self.library.target_id()
  let (server_id, headers) = client.bound_headers(
    strict_instance=true,
    hide_delay?,
  )
  let invalid = diagnostic(InvalidResponse, operation=TRASH_DELETE, status=200)
  guard server_id.safe_for_report() else { raise invalid }
  let user = match expected {
    Some(plan) => {
      guard plan.server_id.0 == server_id.0 else {
        raise diagnostic(InstanceChanged, operation=TRASH_DELETE)
      }
      plan.personal_user_id
    }
    None if library is Personal =>
      Some(keyed_item_library(self.read_delete_target(keys[0], None)))
    None => None
  }
  let conflict = diagnostic(VersionConflict, operation=TRASH_DELETE)
  let (version, before) = self.read_write_item_versions(
    user,
    TRASH_DELETE,
    hide_delay?,
  )
  guard version > 0L else { raise invalid }
  if expected is Some(plan) {
    guard version == plan.library_version.0 &&
      import_versions_equal(before, plan.versions) else {
      raise conflict
    }
  }
  let rows = self.read_delete_items(
    user,
    server_id,
    headers,
    version,
    before,
    hide_delay?,
  )
  validate_delete_parent_links(rows)
  let first : Map[String, Int32] = Map([])
  for index, key in keys {
    if first.contains(key.0) {
      continue
    }
    first[key.0] = index
    let item = self.read_delete_target(key, user, hide_delay?)
    let directly_deleted = item.has_direct_deletion_marker(TRASH_DELETE)
    guard rows.get(key.0) is Some(row) &&
      row.delete_evidence() == item.delete_evidence() else {
      raise diagnostic(VersionConflict, operation=TRASH_DELETE, item_key=key)
    }
    guard directly_deleted &&
      item.data is (Bibliography(_) | Note | Attachment) &&
      !item.trash_embedded_image() else {
      raise diagnostic(InputError, operation=TRASH_DELETE, item_key=key)
    }
  }
  let (end, after) = self.read_write_item_versions(
    user,
    TRASH_DELETE,
    hide_delay?,
  )
  guard end == version && import_versions_equal(before, after) else {
    raise diagnostic(VersionConflict, operation=TRASH_DELETE)
  }
  if expected is Some(plan) {
    let proof = Map([])
    for key, original in plan.evidence {
      guard rows.get(key) is Some(row) && row.delete_evidence() == original else {
        raise conflict
      }
      proof[key] = original
    }
    // Re-observe impact under the original roots; never resolve a new plan.
    ignore(delete_impact(rows, plan.roots.iter().to_array(), proof))
    guard proof.length() == plan.evidence.length() else { raise conflict }
    return plan
  }
  let roots = []
  let entries = []
  let evidence = Map([])
  for index, key in keys {
    let root = delete_selected_root(rows, first, key, evidence)
    let duplicate_of = if first[key.0] == index {
      None
    } else {
      Some(first[key.0])
    }
    if duplicate_of is None && root.0 == key.0 {
      roots.push(root)
    }
    entries.push({
      index,
      key,
      version: rows[key.0].version,
      root,
      duplicate_of,
    })
  }
  let impact = delete_impact(rows, roots, evidence)
  {
    server_id,
    library,
    personal_user_id: user,
    library_version: LibraryVersion(version),
    batch,
    entries: ReadOnlyArray::from_array(entries),
    roots: ReadOnlyArray::from_array(roots),
    impact,
    items: self,
    versions: before,
    evidence,
  }
}

///|
fn delete_selected_root(
  rows : Map[String, Item],
  selected : Map[String, Int32],
  key : ItemKey,
  proof : Map[String, TrashDeleteEvidence],
) -> ItemKey raise ClientError {
  let invalid = diagnostic(
    InvalidResponse,
    operation=TRASH_DELETE,
    status=200,
    item_key=key,
  )
  let seen = Set([key.0])
  for item = rows[key.0], root = key {
    let evidence = item.delete_evidence()
    proof[item.key.0] = evidence
    guard evidence.parent is Some(parent) else { break root }
    guard seen.insert_and_check(parent) && rows.get(parent) is Some(row) else {
      raise invalid
    }
    continue row, if selected.contains(parent) { row.key } else { root }
  }
}

///|
fn validate_delete_parent_links(
  rows : Map[String, Item],
) -> Unit raise ClientError {
  for item in rows.values() {
    if item.item_type == "attachment" {
      ignore(item.delete_attachment_link_mode())
    }
    if item.delete_parent() is Some(parent) {
      // Legal edges lead to a bibliography, or to a note or ordinary file
      // that can only lead to a bibliography. A cycle cannot have legal edges.
      guard rows.get(parent.0) is Some(row) &&
        item.data is (Note | Attachment | Annotation) &&
        trash_child_parent_matches(item, row) else {
        raise diagnostic(
          InvalidResponse,
          operation=TRASH_DELETE,
          status=200,
          item_key=item.key,
        )
      }
    }
  }
}

///|
fn delete_impact(
  rows : Map[String, Item],
  roots : Array[ItemKey],
  proof : Map[String, TrashDeleteEvidence],
) -> ReadOnlyArray[TrashDeleteImpact] raise ClientError {
  let children : Map[String, Array[Item]] = Map([])
  for item in rows.values() {
    if item.parent_key(operation=TRASH_DELETE) is Some(parent) {
      if children.get(parent.0) is Some(list) {
        list.push(item)
      } else {
        children[parent.0] = [item]
      }
    }
  }
  let impact = []
  let seen = Set([])
  for root in roots {
    let pending = [rows[root.0]]
    for index = 0; index < pending.length(); index = index + 1 {
      let item = pending[index]
      guard seen.insert_and_check(item.key.0) else {
        raise diagnostic(InvalidResponse, operation=TRASH_DELETE, status=200)
      }
      let evidence = item.delete_evidence()
      proof[item.key.0] = evidence
      impact.push({
        key: item.key,
        item_type: item.item_type,
        directly_deleted: evidence.directly_deleted,
        root,
      })
      if children.get(item.key.0) is Some(list) {
        list.sort_by((a, b) => a.key.0.lexical_compare(b.key.0))
        pending.append(list)
      }
    }
  }
  ReadOnlyArray::from_array(impact)
}

///|
#derive(Eq)
priv struct TrashDeleteEvidence {
  version : Int64
  item_type : String
  directly_deleted : Bool
  parent : String?
  mode : String?
  annotation_eligible : Bool
}

///|
fn Item::delete_evidence(self : Item) -> TrashDeleteEvidence raise ClientError {
  let operation = TRASH_DELETE
  let invalid = diagnostic(
    InvalidResponse,
    operation~,
    status=200,
    item_key=self.key,
  )
  let parent = self.delete_parent().map(key => key.0)
  let mode = if self.item_type == "attachment" {
    Some(self.delete_attachment_link_mode())
  } else {
    None
  }
  guard !(self.data is Bibliography(_)) || parent is None else { raise invalid }
  {
    version: self.version.0,
    item_type: self.item_type,
    directly_deleted: self.has_direct_deletion_marker(operation),
    parent,
    mode,
    annotation_eligible: self.raw
    is {
      "data": {
        "contentType": String(
          "application/pdf"
          | "application/epub+zip"
          | "text/html",
        ),
        ..
      },
      ..
    },
  }
}

///|
fn Item::delete_attachment_link_mode(self : Item) -> String raise ClientError {
  guard self.raw is { "data": { "linkMode": String(mode), .. }, .. } &&
    mode
    is ("imported_file"
    | "imported_url"
    | "linked_file"
    | "linked_url"
    | "embedded_image") &&
    !(mode == "linked_file" && self.library is Group(_)) else {
    raise diagnostic(
      InvalidResponse,
      operation=TRASH_DELETE,
      status=200,
      item_key=self.key,
    )
  }
  mode
}

///|
fn Item::delete_parent(self : Item) -> ItemKey? raise ClientError {
  let operation = TRASH_DELETE
  let parent = self.parent_key(operation~)
  guard parent is Some(_) ||
    !(self.item_type == "annotation" || self.trash_embedded_image()) else {
    raise diagnostic(InvalidResponse, operation~, status=200, item_key=self.key)
  }
  parent
}

///|
async fn Items::read_delete_target(
  self : Items,
  key : ItemKey,
  user : Int64?,
  hide_delay? : (BigInt) -> Bool,
) -> Item {
  let item = self.read_bibliography_target(
    key,
    actual_library?=user,
    operation=TRASH_DELETE,
    strict_instance=true,
    hide_delay?,
  )
  guard item.version.0 > 0L else {
    raise diagnostic(
      InvalidResponse,
      operation=TRASH_DELETE,
      status=200,
      item_key=key,
    )
  }
  item
}

///|
async fn Items::read_delete_items(
  self : Items,
  user : Int64?,
  server_id : ServerId,
  headers : Map[@http.CaseInsensitiveString, String],
  version : Int64,
  versions : Map[String, Int64],
  hide_delay? : (BigInt) -> Bool,
) -> Map[String, Item] {
  let operation = TRASH_DELETE
  let client = self.library.client
  let library = self.library.target_id()
  let route = library.collection_api_path(user)
  let query = ItemQuery::new()
  let rows = Map([])
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let conflict = diagnostic(VersionConflict, operation~, status=200)
  for start = 0, limit = 100 {
    let path = query.page_path(LibraryItems, start, limit, None) +
      "&includeTrashed=1"
    let url = client.url + route + "/" + path
    let reply = client.read(
      { url, headers, operation, require_instance_on_success: true, },
      strict_instance=true,
      hide_delay?,
    )
    if reply.status != 200 {
      let reason : Reason = match reply.status {
        400 if user.unwrap_or(0L) > 0L => LibraryMismatch
        403 => ReadOnly
        404 if reply.headers.get("Zotero-Server-ID") == Some(server_id.0) =>
          NotFound
        _ => HttpError
      }
      if !(reason is HttpError) {
        raise diagnostic(reason, operation~, status=reply.status)
      }
    }
    let page = decode_page(
      path, library, reply, server_id, start, limit, operation,
    )
    guard page.version.0 == version && page.total == versions.length() else {
      raise conflict
    }
    if reply.headers.get("Link") is Some(link) {
      check_item_page_link(
        link,
        url,
        page,
        query.sort,
        include_trashed=true,
        strict_relations=true,
        operation~,
      )
    }
    for item in page.entries {
      if user is Some(id) && keyed_item_library(item) != id {
        raise diagnostic(LibraryMismatch, operation~, status=200)
      }
      guard !rows.contains(item.key.0) else { raise invalid }
      guard versions.get(item.key.0) == Some(item.version.0) else {
        raise conflict
      }
      rows[item.key.0] = item
    }
    guard page.next_start is Some(next) else {
      guard rows.length() == versions.length() else { raise conflict }
      break rows
    }
    continue next, (page.total - next).min(100)
  }
}
