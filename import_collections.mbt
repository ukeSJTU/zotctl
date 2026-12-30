///|
/// Capture live collections from this import's exact library version and, if
/// specified, resolve one destination without falling back to the library.
///
/// ```mbt check
/// test {
///   let bind : async (@zotctl.ImportSnapshot) -> (
///     @zotctl.ImportSnapshot,
///     @zotctl.CollectionKey?,
///   ) = snapshot => snapshot.bind_collections(selector=Name("Papers"))
///   ignore(bind)
/// }
/// ```
pub async fn ImportSnapshot::bind_collections(
  self : ImportSnapshot,
  selector? : CollectionSelector,
) -> (ImportSnapshot, CollectionKey?) {
  let tree = self.read_import_collections(self.items)
  let key = if selector is Some(selector) {
    validate_collection_selector(selector, "items.import.collection")
    Some(tree.select_collection(selector, "items.import.collection").0.key)
  } else {
    None
  }
  let user = if self.library is Personal {
    tree.entries.get(0).map(row => row.collection.library_id)
  } else {
    None
  }
  let snapshot = if self.user_id is None && user is Some(_) {
    // The item listing was empty, but a live collection identified its account.
    let anchored = self.read_import_again(self.items, self.schema, user)
    guard anchored.version.0 == self.version.0 &&
      import_versions_equal(anchored.versions, self.versions) else {
      raise diagnostic(VersionConflict, operation="items.import.collection")
    }
    anchored
  } else {
    self
  }
  ({ ..snapshot, collections: Some(import_collection_proof(tree)), }, key)
}

///|
/// Check whether a collection was present in the captured live catalog.
///
/// ```mbt check
/// test {
///   let contains : (@zotctl.ImportSnapshot, @zotctl.CollectionKey) -> Bool = (
///     snapshot,
///     key,
///   ) => snapshot.contains_collection(key)
///   ignore(contains)
/// }
/// ```
pub fn ImportSnapshot::contains_collection(
  self : ImportSnapshot,
  key : CollectionKey,
) -> Bool {
  self.collections is Some(proof) && proof.contains(key.0)
}

///|
async fn ImportSnapshot::read_import_collections(
  self : ImportSnapshot,
  items : Items,
) -> CollectionTree {
  let operation = "items.import.collection"
  let tree = items.library
    .collections()
    .read_collection_tree(
      self.user_id,
      pin_personal=true,
      max_route_id=MAX_IMPORT_INTEGER,
      catalog_version?=self.schema.map(schema => schema.zotero_schema_version),
    )
  guard tree.server_id.0 == self.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~)
  }
  guard tree.version.0 == self.version.0 else {
    raise diagnostic(VersionConflict, operation~)
  }
  for node in tree.entries {
    guard node.collection.library_id <= MAX_IMPORT_INTEGER &&
      node.collection.version.0 <= tree.version.0 else {
      raise diagnostic(InvalidResponse, operation~)
    }
  }
  tree
}

///|
fn import_collection_proof(
  tree : CollectionTree,
) -> Map[String, (Int64, String, String?)] {
  let proof = Map([])
  for node in tree.entries {
    let row = node.collection
    proof[row.key.0] = (
      row.version.0,
      row.name,
      row.parent.map(parent => parent.0),
    )
  }
  proof
}

///|
async fn ImportSnapshot::check_import_collections(
  self : ImportSnapshot,
  items : Items,
  previous : ImportSnapshot,
) -> ImportSnapshot {
  match previous.collections {
    None => self
    Some(proof) => {
      let tree = self.read_import_collections(items)
      guard import_collection_proof(tree) == proof else {
        raise diagnostic(VersionConflict, operation="items.import.collection")
      }
      { ..self, collections: Some(proof), }
    }
  }
}
