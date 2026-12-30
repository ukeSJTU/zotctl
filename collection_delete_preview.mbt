///|
const COLLECTION_DELETE = "collections.delete"

///|
/// The original key and object version resolved for one deletion input.
/// `root` is the selected topmost ancestor actually targeted (or `key`).
/// `duplicate_of` is the zero-based index of the first occurrence of `key`.
///
/// ```mbt check
/// test {
///   let original = (entry : @zotctl.CollectionDeleteEntry) => entry.version
///   ignore(original)
/// }
/// ```
pub struct CollectionDeleteEntry {
  key : CollectionKey
  version : ObjectVersion
  root : CollectionKey
  duplicate_of : Int32?
  priv selection : CollectionSelector
}

///|
/// Return the original selector. A path is copied so editing it cannot
/// alter the preview or a pending operation.
///
/// ```mbt check
/// test {
///   let selector = (entry : @zotctl.CollectionDeleteEntry) => entry.selector()
///   ignore(selector)
/// }
/// ```
pub fn CollectionDeleteEntry::selector(
  self : CollectionDeleteEntry,
) -> CollectionSelector {
  copy_collection_delete_selector(self.selection)
}

///|
fn copy_collection_delete_selector(
  selector : CollectionSelector,
) -> CollectionSelector {
  match selector {
    Path(path) => Path(path.copy())
    _ => selector
  }
}

///|
/// A visible collection that would be erased and the item keys whose direct
/// membership in it would be removed. The items themselves are not erased.
///
/// ```mbt check
/// test {
///   let keys = (row : @zotctl.CollectionDeleteImpact) => row.member_keys
///   ignore(keys)
/// }
/// ```
pub struct CollectionDeleteImpact {
  key : CollectionKey
  path : ReadOnlyArray[String]
  member_keys : ReadOnlyArray[ItemKey]
}

///|
/// A read-only preview of permanent deletion, bound to one instance and library.
/// The visible impact is always incomplete: deleting a collection can erase
/// hidden trashed descendants and their memberships. The final read and write
/// cannot be made atomic. `personal_user_id` is absent for groups and zero
/// for an anonymous personal library, which is preview-only.
///
/// ```mbt check
/// test {
///   let entries = (plan : @zotctl.CollectionDeletePreview) => plan.entries
///   ignore(entries)
/// }
/// ```
pub struct CollectionDeletePreview {
  server_id : ServerId
  library : LibraryId
  library_version : LibraryVersion
  entries : ReadOnlyArray[CollectionDeleteEntry]
  roots : ReadOnlyArray[CollectionKey]
  impact : ReadOnlyArray[CollectionDeleteImpact]
  batch : Bool
  incomplete : Bool
  personal_user_id : Int64?
  priv collections : Collections
  priv proof : Map[String, Collection]
  priv items : Map[String, Item]
}

///|
/// Preview permanent deletion of one collection by key, exact name or path.
/// This does not authorize or send a write.
///
/// ```mbt check
/// test {
///   let preview : async () -> @zotctl.CollectionDeletePreview = () => {
///     @zotctl.Client::new()
///     .personal_library()
///     .collections()
///     .delete(Name("Research"))
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::delete(
  self : Collections,
  selector : CollectionSelector,
) -> CollectionDeletePreview {
  self.preview_collection_delete([selector], false)
}

///|
/// Preview a single physical batch of 1–50 input selectors. Even when only
/// one root remains after deduplication, execution uses the batch endpoint.
///
/// ```mbt check
/// test {
///   let preview : async () -> @zotctl.CollectionDeletePreview = () => {
///     @zotctl.Client::new()
///     .personal_library()
///     .collections()
///     .delete_many([Name("Research")])
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::delete_many(
  self : Collections,
  selectors : Array[CollectionSelector],
) -> CollectionDeletePreview {
  guard selectors.length() >= 1 && selectors.length() <= 50 else {
    raise diagnostic(InputError, operation=COLLECTION_DELETE)
  }
  self.preview_collection_delete(selectors, true)
}

///|
async fn Collections::preview_collection_delete(
  self : Collections,
  selectors : Array[CollectionSelector],
  batch : Bool,
  expected? : CollectionDeletePreview,
  hide_delay? : (BigInt) -> Bool,
) -> CollectionDeletePreview {
  let operation = COLLECTION_DELETE
  let selectors = selectors.map(selector => {
    validate_collection_selector(selector, operation)
    copy_collection_delete_selector(selector)
  })
  let tree = self.read_collection_tree(
    expected.bind(plan => plan.personal_user_id),
    pin_personal=true,
    hide_delay?,
  )
  guard tree.valid_collection_delete_tree() else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  if expected is Some(plan) {
    guard tree.server_id.0 == plan.server_id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    guard tree.version.0 == plan.library_version.0 else {
      raise diagnostic(VersionConflict, operation~)
    }
  }
  let selected : Map[String, Int32] = Map([])
  let ancestors : Set[String] = Set([])
  let resolved = []
  for i, selector in selectors {
    let (row, parents) = tree.select_collection(selector, operation)
    for parent in parents {
      ancestors.insert(parent.key.0)
    }
    let duplicate_of = selected.get(row.key.0)
    if duplicate_of is None {
      selected[row.key.0] = i
    }
    resolved.push((row, duplicate_of))
  }
  let covered : Map[String, CollectionKey] = Map([])
  let proof = Map([])
  let affected = []
  for node in tree.entries {
    let row = node.collection
    let inherited = row.parent.bind(parent => covered.get(parent.0))
    let root = if inherited is None && selected.contains(row.key.0) {
      Some(row.key)
    } else {
      inherited
    }
    if root is Some(key) {
      covered[row.key.0] = key
      proof[row.key.0] = row
      affected.push(node)
    } else if ancestors.contains(row.key.0) {
      proof[row.key.0] = row
    }
  }
  // Do not use changed selector or subtree keys in URLs, even for reads.
  if expected is Some(plan) {
    guard plan.proof.length() == proof.length() &&
      resolved.length() == plan.entries.length() else {
      raise diagnostic(VersionConflict, operation~)
    }
    for i, entry in resolved {
      guard plan.entries[i].key.0 == entry.0.key.0 else {
        raise diagnostic(VersionConflict, operation~)
      }
    }
    for key, row in plan.proof {
      guard proof.get(key) is Some(now) &&
        now.same_collection_delete_version(row) else {
        raise diagnostic(VersionConflict, operation~)
      }
    }
  }
  for row in proof.values() {
    self.confirm_collection_delete_detail(row, tree.version, hide_delay?)
  }
  let items : Map[String, Item] = Map([])
  let impact = []
  for node in affected {
    let row = node.collection
    let direct = self.read_collection_delete_members(
      row,
      tree.version,
      items,
      hide_delay?,
    )
    impact.push({
      key: row.key,
      path: ReadOnlyArray::from_array(node.path),
      member_keys: ReadOnlyArray::from_array(direct.map(item => item.key)),
    })
  }
  let by_collection = Map::from_iter(
    impact
    .iter()
    .map(row => {
      (row.key.0, Set::from_iter(row.member_keys.iter().map(key => key.0)))
    }),
  )
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  for item in items.values() {
    for key in item.collection_delete_memberships() {
      if by_collection.get(key) is Some(members) &&
        !members.contains(item.key.0) {
        raise invalid
      }
    }
  }
  // A vanished collection can turn its member endpoint into a library-wide
  // listing, including an empty one. Check the collection proof again.
  for row in proof.values() {
    self.confirm_collection_delete_detail(row, tree.version, hide_delay?)
  }
  let roots = []
  let entries = []
  for i, entry in resolved {
    let (row, duplicate_of) = entry
    let root = covered[row.key.0]
    if duplicate_of is None && root.0 == row.key.0 {
      roots.push(root)
    }
    entries.push({
      key: row.key,
      version: row.version,
      root,
      duplicate_of,
      selection: selectors[i],
    })
  }
  let library = self.library.target_id()
  let personal_user_id = match (library, resolved[0].0.library_id) {
    (Personal, id) => Some(id)
    _ => None
  }
  {
    server_id: tree.server_id,
    library,
    library_version: tree.version,
    entries: ReadOnlyArray::from_array(entries),
    roots: ReadOnlyArray::from_array(roots),
    impact: ReadOnlyArray::from_array(impact),
    batch,
    incomplete: true,
    personal_user_id,
    collections: self,
    proof,
    items,
  }
}

///|
async fn Collections::confirm_collection_delete_detail(
  self : Collections,
  before : Collection,
  baseline : LibraryVersion,
  hide_delay? : (BigInt) -> Bool,
) -> Unit {
  let operation = COLLECTION_DELETE
  guard before.version.0 > 0L && before.version.0 <= baseline.0 else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  let current = self.read_collection_detail(
    before.key,
    None,
    operation,
    write_library=before.library_id,
    strict_instance=true,
    hide_delay?,
  ) catch {
    ClientError({ reason: NotFound, .. }) =>
      raise diagnostic(VersionConflict, operation~, status=404)
    e => raise e
  }
  guard current is Modified(after) else {
    raise diagnostic(InvalidResponse, operation~)
  }
  guard after.server_id.0 == before.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard after.same_collection_delete_version(before) else {
    raise diagnostic(VersionConflict, operation~, status=200)
  }
}

///|
async fn Collections::read_collection_delete_members(
  self : Collections,
  row : Collection,
  baseline : LibraryVersion,
  observed : Map[String, Item],
  hide_delay? : (BigInt) -> Bool,
) -> Array[Item] {
  let operation = COLLECTION_DELETE
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let seen : Set[String] = Set([])
  let direct = []
  let direct_keys : Set[String] = Set([])
  let parents : Set[String] = Set([])
  for start = 0, limit = 100, expected = None {
    let route = collection_items_route(row.key, false)
    let path = collection_page_path(route, start, limit, None, operation) +
      "&includeTrashed=1"
    let (id, reply) = self.collection_read(
      path,
      operation,
      actual_library=row.library_id,
      strict_instance=true,
      hide_delay?,
    )
    guard id.0 == row.server_id.0 else {
      raise diagnostic(InstanceChanged, operation~)
    }
    let page = decode_collection_page(reply, id, start, limit, operation, raw => {
      let item = decode_item(raw, id, library=row.library) catch {
        _ => raise invalid
      }
      guard item.record_library_id() == row.library_id.to_string() else {
        raise diagnostic(LibraryMismatch, operation~, status=200)
      }
      guard item.version.0 > 0L && item.version.0 <= baseline.0 else {
        raise invalid
      }
      item
    })
    guard page.version.0 == baseline.0 else {
      raise diagnostic(VersionConflict, operation~, status=200)
    }
    guard expected is None || expected == Some(page.total) else {
      raise invalid
    }
    for item in page.entries {
      guard !seen.contains(item.key.0) else { raise invalid }
      seen.insert(item.key.0)
      match observed.get(item.key.0) {
        Some(previous) if !same_collection_member_json(previous.raw, item.raw) =>
          raise invalid
        Some(_) => ()
        None => observed[item.key.0] = item
      }
      let memberships = item.collection_delete_memberships()
      if item.parent_key(operation~) is Some(parent) {
        parents.insert(parent.0)
      } else {
        guard memberships.contains(row.key.0) else { raise invalid }
        direct_keys.insert(item.key.0)
        direct.push(item)
      }
    }
    guard page.next_start is Some(next) else {
      guard seen.length() == page.total &&
        parents.iter().all(key => direct_keys.contains(key)) else {
        raise invalid
      }
      break direct
    }
    continue next, (page.total - next).min(100), Some(page.total)
  }
}

///|
fn Item::collection_delete_memberships(
  self : Item,
) -> Set[String] raise ClientError {
  let operation = COLLECTION_DELETE
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard self.item_type != "annotation" &&
    self.raw is { "data": Object(data), .. } else {
    raise invalid
  }
  let memberships = Set([])
  match (self.parent_key(operation~), data.get("collections")) {
    (Some(_), None | Some(Array([]))) => ()
    (None, Some(Array(keys))) =>
      for key in keys {
        guard key is String(key) && !memberships.contains(key) else {
          raise invalid
        }
        ignore(CollectionKey::parse(key) catch { _ => raise invalid })
        memberships.insert(key)
      }
    _ => raise invalid
  }
  memberships
}

///|
fn Collection::same_collection_delete_version(
  self : Collection,
  other : Collection,
) -> Bool {
  self.version.0 == other.version.0 &&
  self.name == other.name &&
  self.parent.map(key => key.0) == other.parent.map(key => key.0)
}

///|
fn CollectionTree::valid_collection_delete_tree(self : CollectionTree) -> Bool {
  self.version.0 > 0L &&
  self.entries.iter().all(node => node.collection.version.0 <= self.version.0)
}
