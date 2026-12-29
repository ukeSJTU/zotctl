///|
const COLLECTION_WRITE = "collections.write"

///|
/// The proposed name and parent and, for an update, the original collection.
///
/// ```mbt check
/// test {
///   let name = (entry : @zotctl.CollectionWriteChange) => entry.name
///   ignore(name)
/// }
/// ```
pub struct CollectionWriteChange {
  key : CollectionKey?
  before : Collection?
  name : String
  parent : CollectionKey?
  clears_relations : Bool
}

///|
/// A collection write preview tied to the selected instance and library.
///
/// ```mbt check
/// test {
///   let target = (plan : @zotctl.CollectionWritePreview) => plan.library
///   ignore(target)
/// }
/// ```
pub struct CollectionWritePreview {
  server_id : ServerId
  library : LibraryId
  entries : ReadOnlyArray[CollectionWriteChange]
  priv collections : Collections
  priv actual_library : Int64?
  priv observed_library_version : LibraryVersion
  priv proof : Array[Collection]
  priv kind : CollectionWriteKind
}

///|
priv enum CollectionWriteKind {
  CollectionPost
  CollectionPut(CollectionKey, String?)
  CollectionPatch(CollectionKey, Bool)
}

///|
/// Preview the creation of a root or child collection. Names need not be unique.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let preview : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.preview_create("Papers")
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::preview_create(
  self : Collections,
  name : String,
  parent? : CollectionSelector,
) -> CollectionWritePreview {
  self.preview_create_many([{ name, parent, }])
}

///|
/// Input for a new collection. An absent parent means root.
///
/// ```mbt check
/// test {
///   let row : @zotctl.CollectionCreate = { name: "Papers", parent: None, }
///   assert_eq(row.name, "Papers")
/// }
/// ```
pub(all) struct CollectionCreate {
  name : String
  parent : CollectionSelector?
}

///|
/// Preview one physical batch of 1–50 creations in input order.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let preview : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.preview_create_many([{ name: "Papers", parent: None, }])
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::preview_create_many(
  self : Collections,
  rows : Array[CollectionCreate],
) -> CollectionWritePreview {
  require_collection_batch_size(rows.length())
  let rows = rows.map(row => {
    if row.parent is Some(selector) {
      validate_collection_selector(selector, COLLECTION_WRITE)
    }
    { ..row, name: collection_write_name(row.name), }
  })
  let tree = self.tree()
  let actual_library = tree.entries
    .get(0)
    .map(node => node.collection.library_id)
  let proof = []
  let entries = []
  for row in rows {
    let parent = match row.parent {
      None => None
      Some(selector) => {
        let (parent, ancestors) = tree.select_collection(
          selector,
          COLLECTION_WRITE,
        )
        proof.append(ancestors)
        proof.push(parent)
        Some(parent.key)
      }
    }
    entries.push({
      key: None,
      before: None,
      name: row.name,
      parent,
      clears_relations: false,
    })
  }
  self.confirm_collection_write(proof, actual_library)
  {
    collections: self,
    actual_library,
    proof,
    kind: CollectionPost,
    observed_library_version: tree.version,
    server_id: tree.server_id,
    library: self.library.target_id(),
    entries: ReadOnlyArray::from_array(entries),
  }
}

///|
fn require_collection_batch_size(size : Int32) -> Unit raise ClientError {
  guard size >= 1 && size <= 50 else {
    raise diagnostic(InputError, operation=COLLECTION_WRITE)
  }
}

///|
async fn Collections::confirm_collection_write(
  self : Collections,
  proof : Array[Collection],
  actual : Int64?,
) -> Unit {
  for expected in proof {
    guard expected.version.0 > 0L else {
      raise diagnostic(InvalidResponse, operation=COLLECTION_WRITE, status=200)
    }
    let current = self.read_collection_detail(
      expected.key,
      None,
      COLLECTION_WRITE,
      write_library?=actual,
    ) catch {
      ClientError(f) if f.reason is NotFound =>
        raise diagnostic(
          VersionConflict,
          operation=COLLECTION_WRITE,
          status=404,
        )
      e => raise e
    }
    guard current is Modified(row) && same_collection_snapshot(expected, row) else {
      raise diagnostic(VersionConflict, operation=COLLECTION_WRITE, status=200)
    }
  }
}

///|
fn collection_write_name(value : String) -> String raise ClientError {
  let name = value.trim(
    chars=" \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u202f\u205f\u3000\ufeff",
  )
  guard !name.is_empty() &&
    !value
    .iter()
    .any(c => {
      c
      is ('\u0000'..<='\u001f'
      | '\u007f'..<='\u009f'
      | '\u061c'
      | '\u200e'
      | '\u200f'
      | '\u2028'..<='\u202e'
      | '\u2066'..<='\u2069')
    }) else {
    raise diagnostic(InputError, operation=COLLECTION_WRITE)
  }
  name.to_owned()
}

///|
/// Preview a strict rename or move. The existing key and version are required; this
/// operation cannot create a replacement if Zotero has removed the collection.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let preview : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.preview_update(Name("Drafts"), name="Papers")
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::preview_update(
  self : Collections,
  selector : CollectionSelector,
  name? : String,
  parent~ : CollectionParentChange = KeepParent,
) -> CollectionWritePreview {
  self.preview_update_many([{ selector, name, parent, }])
}

///|
/// A strict update of one existing collection.
///
/// ```mbt check
/// test {
///   let update : @zotctl.CollectionUpdate = {
///     selector: Name("Papers"),
///     name: None,
///     parent: RootParent,
///   }
///   assert_true(update.parent is RootParent)
/// }
/// ```
pub(all) struct CollectionUpdate {
  selector : CollectionSelector
  name : String?
  parent : CollectionParentChange
}

///|
/// Preview one physical batch of 1–50 strict updates. A move cannot depend
/// on another move in the same batch; split dependent moves into separately
/// previewed writes.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let preview : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.preview_update_many([
///       {
///         selector: Name("Papers"),
///         name: Some("New Papers"),
///         parent: KeepParent,
///       },
///     ])
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Collections::preview_update_many(
  self : Collections,
  rows : Array[CollectionUpdate],
) -> CollectionWritePreview {
  require_collection_batch_size(rows.length())
  let rows = rows.map(row => {
    guard row.name is Some(_) || row.parent is (RootParent | SetParent(_)) else {
      raise diagnostic(InputError, operation=COLLECTION_WRITE)
    }
    let name = match row.name {
      Some(value) => Some(collection_write_name(value))
      None => None
    }
    validate_collection_selector(row.selector, COLLECTION_WRITE)
    if row.parent is SetParent(selector) {
      validate_collection_selector(selector, COLLECTION_WRITE)
    }
    { ..row, name, }
  })
  let tree = self.tree()
  let proof = []
  let entries = []
  let targets = Set([])
  for row in rows {
    let (before, ancestors) = tree.select_collection(
      row.selector,
      COLLECTION_WRITE,
    )
    guard !targets.contains(before.key.0) else {
      raise diagnostic(InputError, operation=COLLECTION_WRITE)
    }
    targets.insert(before.key.0)
    proof.append(ancestors)
    proof.push(before)
    let new_parent = match row.parent {
      KeepParent => before.parent
      RootParent => None
      SetParent(selector) => {
        let (parent, ancestors) = tree.select_collection(
          selector,
          COLLECTION_WRITE,
        )
        ancestors.push(parent)
        guard !ancestors.iter().any(row => row.key.0 == before.key.0) else {
          raise diagnostic(InputError, operation=COLLECTION_WRITE)
        }
        proof.append(ancestors)
        Some(parent.key)
      }
    }
    entries.push({
      key: Some(before.key),
      before: Some(before),
      name: row.name.unwrap_or(before.name),
      parent: new_parent,
      clears_relations: false,
    })
  }
  let moves = entries.filter(entry => {
    entry.before is Some(before) &&
    before.parent.map(k => k.0) != entry.parent.map(k => k.0)
  })
  let moving = Set(moves.map(entry => entry.before.unwrap().key.0))
  for entry in moves {
    if entry.parent is Some(key) {
      let parent = tree.by_key[key.0]
      guard !moving.contains(key.0) &&
        !tree
        .collection_ancestors(parent)
        .iter()
        .any(ancestor => moving.contains(ancestor.key.0)) else {
        raise diagnostic(InputError, operation=COLLECTION_WRITE)
      }
    }
  }
  let actual_library = tree.entries
    .get(0)
    .map(node => node.collection.library_id)
  self.confirm_collection_write(proof, actual_library)
  {
    collections: self,
    actual_library,
    proof,
    kind: CollectionPost,
    observed_library_version: tree.version,
    server_id: tree.server_id,
    library: self.library.target_id(),
    entries: ReadOnlyArray::from_array(entries),
  }
}

///|
/// Leave the parent unchanged, select a new one in the same library, or
/// move the collection to the root.
///
/// ```mbt check
/// test {
///   let root : @zotctl.CollectionParentChange = RootParent
///   assert_true(root is RootParent)
/// }
/// ```
pub(all) enum CollectionParentChange {
  KeepParent
  SetParent(CollectionSelector)
  RootParent
}

///|
/// Whether at least one entry requires a write and a grant.
///
/// ```mbt check
/// test {
///   let requires_grant = (plan : @zotctl.CollectionWritePreview) => {
///     plan.needs_write()
///   }
///   ignore(requires_grant)
/// }
/// ```
pub fn CollectionWritePreview::needs_write(
  self : CollectionWritePreview,
) -> Bool {
  self.entries.iter().any(change => change.collection_change_needed())
}

///|
fn CollectionWriteChange::collection_change_needed(
  self : CollectionWriteChange,
) -> Bool {
  match self.before {
    None => true
    Some(before) =>
      self.clears_relations ||
      before.name != self.name ||
      before.parent.map(k => k.0) != self.parent.map(k => k.0)
  }
}

///|
async fn CollectionWritePreview::revalidate_collection_write(
  self : CollectionWritePreview,
) -> LibraryVersion {
  let tree = self.collections.read_collection_tree(self.actual_library) catch {
    ClientError(f) if self.library is Personal &&
      self.actual_library is Some(id) &&
      id > 0L &&
      f.http_status == Some(400) =>
      raise diagnostic(VersionConflict, operation=COLLECTION_WRITE, status=400)
    e => raise e
  }
  guard tree.server_id.0 == self.server_id.0 else {
    raise diagnostic(InstanceChanged, operation=COLLECTION_WRITE)
  }
  guard tree.entries.get(0).map(node => node.collection.library_id) ==
    self.actual_library else {
    raise diagnostic(VersionConflict, operation=COLLECTION_WRITE)
  }
  for row in self.proof {
    check_collection_write_target(Some(row), tree.by_key.get(row.key.0))
  }
  self.collections.confirm_collection_write(self.proof, self.actual_library)
  if self.kind is (CollectionPut(key, _) | CollectionPatch(key, _)) {
    let before = self.entries[0].before
    check_collection_write_target(before, tree.by_key.get(key.0))
    let current = self.collections.collection_write_detail(
      key,
      self.actual_library,
    )
    check_collection_write_target(before, current)
    if self.kind is CollectionPut(_, relations) &&
      current is Some(row) &&
      collection_relations(row) != relations {
      raise diagnostic(VersionConflict, operation=COLLECTION_WRITE, status=200)
    }
    if current is None {
      if self.collections.confirm_collection_group_absence(key) is Some(version) {
        return LibraryVersion(tree.version.0.max(version.0))
      }
    }
  }
  tree.version
}

///|
/// Explicit consent to creating the selected key if it is missing at save time.
///
/// ```mbt check
/// test {
///   let consent : @zotctl.CollectionCreationConsent = AllowCollectionCreation
///   assert_true(consent is AllowCollectionCreation)
/// }
/// ```
pub(all) enum CollectionCreationConsent {
  AllowCollectionCreation
}

///|
/// Prepare a full replacement at a selected key. Omitted relations may be
/// cleared. Zotero may create the key if it disappears after the final read.
/// Submit the bound preview explicitly to perform the PUT.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("AAAA2345")
///   let prepare : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.put_or_create(key, AllowCollectionCreation, "Papers")
///   }
///   ignore(prepare)
/// }
/// ```
pub async fn Collections::put_or_create(
  self : Collections,
  key : CollectionKey,
  consent : CollectionCreationConsent,
  name : String,
  parent? : CollectionSelector,
) -> CollectionWritePreview {
  let AllowCollectionCreation = consent
  let parent = match parent {
    Some(selector) => SetParent(selector)
    None => RootParent
  }
  self.preview_collection_keyed(key, Some(name), parent, true)
}

///|
/// Prepare a partial update or keyed creation. An existing collection keeps
/// omitted fields; a missing collection requires a name. Zotero may recreate
/// a key that disappears after the final read.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("AAAA2345")
///   let prepare : async () -> @zotctl.CollectionWritePreview = () => {
///     collections.patch_or_create(key, AllowCollectionCreation, parent=RootParent)
///   }
///   ignore(prepare)
/// }
/// ```
pub async fn Collections::patch_or_create(
  self : Collections,
  key : CollectionKey,
  consent : CollectionCreationConsent,
  name? : String,
  parent~ : CollectionParentChange = KeepParent,
) -> CollectionWritePreview {
  let AllowCollectionCreation = consent
  guard name is Some(_) || parent is (SetParent(_) | RootParent) else {
    raise diagnostic(InputError, operation=COLLECTION_WRITE)
  }
  self.preview_collection_keyed(key, name, parent, false)
}

///|
async fn Collections::preview_collection_keyed(
  self : Collections,
  key : CollectionKey,
  name : String?,
  parent : CollectionParentChange,
  replace : Bool,
) -> CollectionWritePreview {
  let name = match name {
    Some(value) => Some(collection_write_name(value))
    None => None
  }
  if parent is SetParent(selector) {
    validate_collection_selector(selector, COLLECTION_WRITE)
  }
  let tree = self.tree()
  let actual_library = tree.entries
    .get(0)
    .map(node => node.collection.library_id)
  let before = self.collection_write_detail(key, actual_library)
  check_collection_write_target(tree.by_key.get(key.0), before)
  let availability = if before is None {
    self.confirm_collection_group_absence(key)
  } else {
    None
  }
  let proof = match before {
    Some(row) => tree.collection_ancestors(row)
    None => []
  }
  let name = match (name, before) {
    (Some(value), _) => value
    (None, Some(row)) => row.name
    _ => raise diagnostic(InputError, operation=COLLECTION_WRITE)
  }
  let new_parent = match parent {
    KeepParent => before.bind(row => row.parent)
    RootParent => None
    SetParent(selector) => {
      let (selected, ancestors) = tree.select_collection(
        selector,
        COLLECTION_WRITE,
      )
      ancestors.push(selected)
      guard !ancestors.iter().any(row => row.key.0 == key.0) else {
        raise diagnostic(InputError, operation=COLLECTION_WRITE)
      }
      proof.append(ancestors)
      Some(selected.key)
    }
  }
  self.confirm_collection_write(proof, actual_library)
  let relations = match (replace, before) {
    (true, Some(row)) => collection_relations(row)
    _ => None
  }
  {
    collections: self,
    actual_library,
    proof,
    observed_library_version: LibraryVersion(
      tree.version.0.max(availability.map(v => v.0).unwrap_or(0L)),
    ),
    kind: if replace {
      CollectionPut(key, relations)
    } else {
      CollectionPatch(key, !(parent is KeepParent))
    },
    server_id: tree.server_id,
    library: self.library.target_id(),
    entries: ReadOnlyArray::from_array([
      {
        key: Some(key),
        before,
        name,
        parent: new_parent,
        clears_relations: relations is Some(_),
      },
    ]),
  }
}

///|
async fn Collections::collection_write_detail(
  self : Collections,
  key : CollectionKey,
  actual : Int64?,
) -> Collection? {
  let current = self.read_collection_detail(
    key,
    None,
    COLLECTION_WRITE,
    write_library?=actual,
  ) catch {
    ClientError(failure) if failure.reason is NotFound => return None
    e => raise e
  }
  match current {
    Modified(row) if row.version.0 > 0L => Some(row)
    _ =>
      raise diagnostic(InvalidResponse, operation=COLLECTION_WRITE, status=200)
  }
}

///|
fn check_collection_write_target(
  expected : Collection?,
  current : Collection?,
) -> Unit raise ClientError {
  let same = match (expected, current) {
    (None, None) => true
    (Some(before), Some(now)) => same_collection_snapshot(before, now)
    _ => false
  }
  guard same else {
    raise diagnostic(VersionConflict, operation=COLLECTION_WRITE)
  }
}

///|
fn same_collection_snapshot(before : Collection, now : Collection) -> Bool {
  before.key.0 == now.key.0 &&
  before.server_id.0 == now.server_id.0 &&
  before.library_id == now.library_id &&
  before.version.0 == now.version.0 &&
  before.name == now.name &&
  before.parent.map(k => k.0) == now.parent.map(k => k.0)
}

///|
async fn Collections::confirm_collection_group_absence(
  self : Collections,
  key : CollectionKey,
) -> LibraryVersion? {
  guard self.library.target_id() is Group(_) else { return None }
  let page = self.list(limit=1)
  if page.entries.iter().any(row => row.key.0 == key.0) {
    raise diagnostic(VersionConflict, operation=COLLECTION_WRITE, status=200)
  }
  Some(page.version)
}

///|
fn collection_relations(row : Collection) -> String? raise ClientError {
  match row.raw {
    { "data": { "relations": Object(relations) as value, .. }, .. } =>
      if relations.is_empty() {
        None
      } else {
        Some(value.stringify())
      }
    { "data": { "relations": _, .. }, .. } =>
      raise diagnostic(InvalidResponse, operation=COLLECTION_WRITE, status=200)
    _ => None
  }
}
