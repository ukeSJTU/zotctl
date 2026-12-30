///|
/// A node in a complete collection tree; path components are literal names.
///
/// ```mbt check
/// test {
///   let path : (@zotctl.CollectionNode) -> Array[String] = node => node.path
///   ignore(path)
/// }
/// ```
pub struct CollectionNode {
  collection : Collection
  depth : Int32
  path : Array[String]
}

///|
/// A complete collection hierarchy in service-stable preorder.
///
/// ```mbt check
/// test {
///   let entries : (@zotctl.CollectionTree) -> Array[@zotctl.CollectionNode] = tree => {
///     tree.entries
///   }
///   ignore(entries)
/// }
/// ```
pub struct CollectionTree {
  entries : Array[CollectionNode]
  version : LibraryVersion
  server_id : ServerId
  priv by_key : Map[String, Collection]
}

///|
/// Load the whole forest. Reject incomplete or inconsistent hierarchies;
/// do not report nodes observed at different library versions as one tree.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let read : async () -> @zotctl.CollectionTree = () => collections.tree()
///   ignore(read)
/// }
/// ```
pub async fn Collections::tree(self : Collections) -> CollectionTree {
  self.read_collection_tree(None)
}

///|
async fn Collections::read_collection_tree(
  self : Collections,
  actual : Int64?,
  pin_personal~ : Bool = false,
  hide_delay? : (BigInt) -> Bool,
  catalog_version? : Int32,
  max_route_id? : Int64,
) -> CollectionTree {
  let operation = "collections.tree"
  async fn read(
    start : Int32,
    limit : Int32,
    route_id : Int64?,
  ) -> Page[Collection] {
    match
      self.read_collection_list(
        start,
        limit,
        false,
        None,
        None,
        "collections.list",
        write_library?=route_id,
        hide_delay?,
        catalog_version?,
      ) {
      Modified(page) => page
      NotModified => raise diagnostic(InvalidResponse, operation~, status=304)
    }
  }
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let records : Map[String, Collection] = Map([])
  let first = read(0, 100, actual)
  let route_id = if pin_personal &&
    actual is None &&
    self.library.target_id() is Personal {
    first.entries.get(0).map(row => row.library_id)
  } else {
    actual
  }
  if max_route_id is Some(maximum) && route_id is Some(id) && id > maximum {
    raise invalid
  }
  let mut actual = None
  for page = first {
    guard page.version.0 == first.version.0 else {
      raise diagnostic(VersionConflict, operation~, status=200)
    }
    guard page.total == first.total else { raise invalid }
    for row in page.entries {
      guard !records.contains(row.key.0) else { raise invalid }
      if actual is Some(id) && row.library_id != id {
        raise diagnostic(LibraryMismatch, operation~, status=200)
      }
      actual = Some(row.library_id)
      records[row.key.0] = row
    }
    guard page.next_start is Some(start) else { break }
    continue read(start, (page.total - start).min(100), route_id)
  }
  guard records.length() == first.total else { raise invalid }
  let children : Map[String, Array[Collection]] = Map([])
  for row in records.values() {
    let parent = match row.parent {
      Some(key) => {
        guard records.contains(key.0) else { raise invalid }
        key.0
      }
      None => ""
    }
    match children.get(parent) {
      Some(rows) => rows.push(row)
      None => children[parent] = [row]
    }
  }
  let entries = []
  let work : Array[(Collection, Array[String])] = []
  push_collection_nodes(work, children.get("").unwrap_or([]), [])
  while work.pop() is Some((collection, ancestors)) {
    let path = ancestors.copy()
    path.push(collection.name)
    entries.push({ collection, depth: ancestors.length(), path, })
    if children.get(collection.key.0) is Some(rows) {
      push_collection_nodes(work, rows, path)
    }
  }
  // A cycle has no root to reach it; it cannot be silently omitted.
  guard entries.length() == records.length() else { raise invalid }
  {
    entries,
    version: first.version,
    server_id: first.server_id,
    by_key: records,
  }
}

///|
fn push_collection_nodes(
  work : Array[(Collection, Array[String])],
  rows : Array[Collection],
  ancestors : Array[String],
) -> Unit {
  for i = rows.length() - 1; i >= 0; i = i - 1 {
    work.push((rows[i], ancestors))
  }
}

///|
/// The full set of candidates for a non-unique name or path.
///
/// ```mbt check
/// test {
///   let candidates : (Error) -> Array[@zotctl.CollectionNode] = error => {
///     match error {
///       @zotctl.AmbiguousCollections(nodes) => nodes
///       _ => []
///     }
///   }
///   ignore(candidates)
/// }
/// ```
pub suberror AmbiguousCollections {
  AmbiguousCollections(Array[CollectionNode])
}

///|
/// Resolve a selector in this library. Names and complete paths are exact,
/// with no case folding. Multiple matches raise `AmbiguousCollections`.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let read : async () -> @zotctl.Collection = () => {
///     collections.resolve(Path(["Research", "Papers"]))
///   }
///   ignore(read)
/// }
/// ```
pub async fn Collections::resolve(
  self : Collections,
  selector : CollectionSelector,
) -> Collection {
  self.collection_selection(selector, "collections.resolve").0
}

///|
async fn Collections::collection_selection(
  self : Collections,
  selector : CollectionSelector,
  operation : String,
) -> (Collection, Array[Collection]) {
  if selector is Key(key) {
    return (self.get(key), [])
  }
  validate_collection_selector(selector, operation)
  let (collection, ancestors) = self
    .tree()
    .select_collection(selector, operation)
  self.confirm_selection(collection, ancestors, operation)
  (collection, ancestors)
}

///|
fn validate_collection_selector(
  selector : CollectionSelector,
  operation : String,
) -> Unit raise ClientError {
  let valid = match selector {
    Key(_) => true
    Name(name) => !name.is_empty()
    Path(path) => !path.is_empty() && path.iter().all(name => !name.is_empty())
  }
  guard valid else { raise diagnostic(InputError, operation~) }
}

///|
fn CollectionTree::select_collection(
  self : CollectionTree,
  selector : CollectionSelector,
  operation : String,
) -> (Collection, Array[Collection]) raise {
  let candidates = self.entries.filter(node => {
    match selector {
      Key(key) => node.collection.key.0 == key.0
      Name(name) => node.collection.name == name
      Path(path) => node.path == path
    }
  })
  match candidates {
    [] => raise diagnostic(NotFound, operation~)
    [node] => (node.collection, self.collection_ancestors(node.collection))
    _ => raise AmbiguousCollections(candidates)
  }
}

///|
fn CollectionTree::collection_ancestors(
  self : CollectionTree,
  collection : Collection,
) -> Array[Collection] {
  let ancestors = []
  for parent = collection.parent {
    guard parent is Some(key) else { break }
    let ancestor = self.by_key[key.0]
    ancestors.push(ancestor)
    continue ancestor.parent
  }
  ancestors.rev()
}

///|
async fn Collections::confirm_selection(
  self : Collections,
  collection : Collection,
  ancestors : Array[Collection],
  operation : String,
) -> Unit {
  for ancestor in ancestors {
    self.confirm_collection(ancestor, operation)
  }
  self.confirm_collection(collection, operation)
}
