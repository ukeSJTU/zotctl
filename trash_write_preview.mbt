///|
const TRASH_WRITE = "items.trash_write"

///|
/// Whether the operation will change the item's own deletion flag.
///
/// ```mbt check
/// test {
///   let writes = (reason : @zotctl.TrashDisposition) => reason is ChangeDirectFlag
///   ignore(writes)
/// }
/// ```
pub enum TrashDisposition {
  ChangeDirectFlag
  InheritedOnly
  AlreadySatisfied
}

///|
/// Safe preview of an original selection position; it contains no raw item data.
/// The parent's observed flag and its proposed flag (if selected) are separate
/// from the item's own flags. They do not predict final visibility.
///
/// ```mbt check
/// test {
///   let key = (entry : @zotctl.TrashWriteEntry) => entry.key
///   ignore(key)
/// }
/// ```
pub struct TrashWriteEntry {
  index : Int32
  key : ItemKey
  original_version : ObjectVersion
  item_type : String
  was_deleted : Bool
  will_be_deleted : Bool
  parent_key : ItemKey?
  parent_was_deleted : Bool
  parent_will_be_deleted : Bool?
  native_group_attachment_last_read_possible : Bool
  disposition : TrashDisposition
}

///|
/// A read-only preview bound to the observed instance and library. An empty
/// selection has no witnessed library version (`library_version` is zero).
///
/// Zotctl does not access attachment files. Zotero may inspect files or migrate
/// old paths even during reads. Supported attachments are linked URLs, stored
/// files with safe leaf filenames, and legal personal linked files. On writes,
/// Zotero may rebuild storage paths or convert linked paths. A changed linked
/// path without verified base-directory evidence leaves the result unknown.
/// Restore may remove
/// merge-tracking relations on other items. Group saves may update audit fields
/// and group stored-attachment saves may update or clear `lastRead` settings.
/// The preview cannot enumerate all such effects.
///
/// ```mbt check
/// test {
///   let count = (plan : @zotctl.TrashWritePreview) => plan.entries.length()
///   ignore(count)
/// }
/// ```
pub struct TrashWritePreview {
  server_id : ServerId
  library : LibraryId
  library_version : LibraryVersion
  entries : ReadOnlyArray[TrashWriteEntry]
  priv items : Items
  priv actual_library : Int64?
  priv schema_version : Int32
  priv snapshots : Map[String, Item]
}

///|
/// Preview setting the item's own deletion flag, without requesting permission.
/// Restoring its parent later will not clear this direct flag.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let preview = async fn() { items.trash(key) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::trash(self : Items, key : ItemKey) -> TrashWritePreview {
  self.trash_many([key])
}

///|
/// Preview clearing the item's own deletion flag, without requesting permission.
/// An inherited-only item has no direct flag to remove; its parent is not restored.
/// Clearing a direct flag does not promise that the item leaves the trash.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let key = @zotctl.ItemKey::parse("ABCD2345")
///   let preview = async fn() { items.restore(key) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::restore(self : Items, key : ItemKey) -> TrashWritePreview {
  self.restore_many([key])
}

///|
/// Preview trashing a same-library selection. Duplicate keys use the first index.
/// A supplied personal account must match the account observed by the service.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let keys = [@zotctl.ItemKey::parse("ABCD2345")]
///   let preview = async fn() { items.trash_many(keys, personal_user_id=7L) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::trash_many(
  self : Items,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> TrashWritePreview {
  self.preview_trash_flags(keys, true, personal_user_id)
}

///|
/// Preview restoration of a same-library selection, clearing only direct flags.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let keys = [@zotctl.ItemKey::parse("ABCD2345")]
///   let preview = async fn() { items.restore_many(keys) }
///   ignore(preview)
/// }
/// ```
pub async fn Items::restore_many(
  self : Items,
  keys : Array[ItemKey],
  personal_user_id? : Int64,
) -> TrashWritePreview {
  self.preview_trash_flags(keys, false, personal_user_id)
}

///|
async fn Items::read_trash_write_target(
  self : Items,
  key : ItemKey,
  actual : Int64?,
  catalog_version~ : Int32,
) -> Item {
  let item = self.read_bibliography_target(
    key,
    actual_library?=actual,
    operation=TRASH_WRITE,
    strict_instance=true,
    catalog_version~,
    check_bound_anonymous_identity=self.library.target_id() is Personal &&
      actual == Some(0L),
  )
  guard item.version.0 > 0L else {
    raise diagnostic(
      InvalidResponse,
      operation=TRASH_WRITE,
      status=200,
      item_key=key,
    )
  }
  item
}

///|
fn trash_write_parent(item : Item) -> ItemKey? raise ClientError {
  if item.raw is { "data": { "parentItem": False, .. }, .. } {
    None
  } else {
    item.parent_key(operation=TRASH_WRITE)
  }
}

///|
async fn Items::preview_trash_flags(
  self : Items,
  keys : Array[ItemKey],
  deleted : Bool,
  user : Int64?,
) -> TrashWritePreview {
  let library = self.library.target_id()
  guard user is None || (library is Personal && user.unwrap_or(-1L) >= 0L) else {
    raise diagnostic(InputError, operation=TRASH_WRITE)
  }
  let keys = keys.copy()
  let info = self.library.client.attachment_write_server()
  guard info.server_id.safe_for_report() else {
    raise diagnostic(InvalidResponse, operation=TRASH_WRITE, status=200)
  }
  let catalog_version = info.zotero_schema_version
  let actual = match library {
    Group(group) => Some(group.0)
    Personal =>
      match (user, keys.get(0)) {
        (None, Some(key)) =>
          Some(
            keyed_item_library(
              self.read_trash_write_target(key, None, catalog_version~),
            ),
          )
        _ => user
      }
  }
  let (version, versions) = if keys.is_empty() {
    (0L, Map([]))
  } else {
    self.read_write_item_versions(actual, TRASH_WRITE, catalog_version~)
  }
  let snapshots : Map[String, Item] = Map([])
  let entries = []
  let seen : Set[String] = Set([])
  for index, key in keys {
    if seen.contains(key.0) {
      continue
    }
    seen.insert(key.0)
    let item = self.read_trash_write_snapshot(
      key,
      actual,
      snapshots,
      versions,
      catalog_version~,
    )
    let invalid = diagnostic(InputError, operation=TRASH_WRITE, item_key=key)
    guard item.raw is { "data": Object(fields), .. } &&
      (
        item.item_type is ("note" | "attachment") ||
        item.data is Bibliography(_)
      ) else {
      raise invalid
    }
    let attachment_mode = if item.item_type == "attachment" {
      Some(trash_attachment_mode(item, fields, invalid))
    } else {
      None
    }
    let was_deleted = item.has_direct_deletion_marker(TRASH_WRITE)
    let parent_key = trash_write_parent(item)
    guard !(item.data is Bibliography(_)) || parent_key is None else {
      raise invalid
    }
    let parent_was_deleted = match parent_key {
      None => false
      Some(parent_key) => {
        guard parent_key.0 != key.0 else { raise invalid }
        let parent = self.read_trash_write_snapshot(
          parent_key,
          actual,
          snapshots,
          versions,
          catalog_version~,
        )
        guard parent.data is Bibliography(_) &&
          trash_write_parent(parent) is None else {
          raise invalid
        }
        parent.has_direct_deletion_marker(TRASH_WRITE)
      }
    }
    let disposition = if was_deleted != deleted {
      validate_trash_metadata(item, fields, parent_key, invalid)
      if item.data is Bibliography(_) {
        let schema = self.library.client.schema_at(info)
        validate_tag_bibliography_replay(item, schema, invalid)
        guard fields.get("creators") is Some(Array(_)) else { raise invalid }
      } else if attachment_mode is Some(mode) {
        validate_trash_attachment(item, fields, mode, invalid)
      } else {
        // Default Zotero serialization omits empty note HTML; replay sets it to "".
        let note_fields = if fields.contains("note") {
          fields
        } else {
          let filled = fields.copy()
          filled["note"] = Json::string("")
          filled
        }
        guard membership_note_or_link_replay(item, note_fields) else {
          raise invalid
        }
      }
      ChangeDirectFlag
    } else if !deleted && parent_was_deleted {
      InheritedOnly
    } else {
      AlreadySatisfied
    }
    entries.push({
      index,
      key,
      original_version: item.version,
      item_type: item.item_type,
      was_deleted,
      will_be_deleted: deleted,
      parent_key,
      parent_was_deleted,
      parent_will_be_deleted: None,
      native_group_attachment_last_read_possible: library is Group(_) &&
      disposition is ChangeDirectFlag &&
      attachment_mode is Some("imported_file" | "imported_url"),
      disposition,
    })
  }
  if !keys.is_empty() {
    let (end_version, end_versions) = self.read_write_item_versions(
      actual,
      TRASH_WRITE,
      catalog_version~,
    )
    guard version == end_version &&
      snapshots
      .values()
      .all(item => end_versions.get(item.key.0) == Some(item.version.0)) else {
      raise diagnostic(VersionConflict, operation=TRASH_WRITE)
    }
  }
  let entries = entries.map(entry => {
    if entry.parent_key is Some(parent) && seen.contains(parent.0) {
      { ..entry, parent_will_be_deleted: Some(deleted), }
    } else {
      entry
    }
  })
  {
    server_id: info.server_id,
    library,
    library_version: LibraryVersion(version),
    entries: ReadOnlyArray::from_array(entries),
    items: self,
    actual_library: actual,
    schema_version: info.zotero_schema_version,
    snapshots,
  }
}

///|
fn validate_trash_metadata(
  item : Item,
  fields : Map[String, Json],
  parent : ItemKey?,
  invalid : ClientError,
) -> Unit raise ClientError {
  guard fields.get("tags") is Some(tags) &&
    membership_tags_replay(tags) &&
    fields.get("relations") is Some(Object(relations)) &&
    relations.values().all(replay_relation) else {
    raise invalid
  }
  match (parent, fields.get("collections")) {
    (None, Some(collections)) =>
      ignore(bibliography_collections(collections)) catch {
        _ => raise invalid
      }
    (Some(_), None | Some(Array([]))) => ()
    _ => raise invalid
  }
  if fields.get("inPublications") is Some(True) {
    guard item.library is Personal &&
      (item.data is Bibliography(_) || parent is Some(_)) &&
      fields.get("linkMode") != Some(Json::string("linked_file")) else {
      raise invalid
    }
  }
}

///|
async fn Items::read_trash_write_snapshot(
  self : Items,
  key : ItemKey,
  actual : Int64?,
  snapshots : Map[String, Item],
  versions : Map[String, Int64],
  catalog_version~ : Int32,
) -> Item {
  if snapshots.get(key.0) is Some(item) {
    return item
  }
  let item = self.read_trash_write_target(key, actual, catalog_version~)
  guard versions.get(key.0) == Some(item.version.0) else {
    raise diagnostic(VersionConflict, operation=TRASH_WRITE, item_key=key)
  }
  snapshots[key.0] = item
  item
}
