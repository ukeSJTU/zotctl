///|
/// Page through verified members of the selected live collection. By default
/// child items are included only if their top-level parent is a direct member.
/// `recursive` requires a consistent tree and scans its selected subtree
/// before applying page bounds to the deduplicated members.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("ABCD2345")
///   let read : async () -> @zotctl.Page[@zotctl.Item] = () => {
///     collections.items(Key(key), top=true)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Collections::items(
  self : Collections,
  selector : CollectionSelector,
  start? : Int32,
  limit? : Int32,
  top~ : Bool = false,
  recursive~ : Bool = false,
  all~ : Bool = false,
) -> Page[Item] {
  let operation = "collections.items"
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  if recursive {
    return self.recursive_collection_items(
      selector, offset, size, top, all, operation,
    )
  }
  let (collection, ancestors) = self.collection_selection(selector, operation)
  if all {
    return scan_live_collection_pages(
      (start, limit) => {
        if start != 0 {
          self.confirm_selection(collection, ancestors, operation)
        }
        self.collection_item_page(
          collection, ancestors, start, limit, top, operation,
        )
      },
      row => row.key.0,
    )
  }
  self.collection_item_page(collection, ancestors, offset, size, top, operation)
}

///|
async fn Collections::collection_item_page(
  self : Collections,
  collection : Collection,
  ancestors : Array[Collection],
  start : Int32,
  limit : Int32,
  top : Bool,
  operation : String,
  baseline? : LibraryVersion,
) -> Page[Item] {
  let route = collection_items_route(collection.key, top)
  let path = collection_page_path(route, start, limit, None, operation)
  let (id, reply) = self.collection_read(path, operation)
  self.confirm_selection(collection, ancestors, operation)
  reply.require_collection_success(operation)
  if baseline is Some(version) &&
    collection_version(reply, operation) != version.0 {
    raise diagnostic(VersionConflict, operation~, status=200)
  }
  let mut personal_users = NoPersonalUser
  let page = decode_collection_page(reply, id, start, limit, operation, raw => {
    let item = decode_item(raw, id, library=collection.library) catch {
      _ => raise diagnostic(InvalidResponse, operation~, status=200)
    }
    item.validate_collection_member(collection, operation)
    personal_users = personal_users.observe(item)
    item
  })
  let parents : Map[String, Item] = Map([])
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  for item in page.entries {
    if item.parent_key(operation~) is None {
      item.confirm_membership(collection.key, operation)
      parents[item.key.0] = item
    } else if top {
      raise invalid
    }
  }
  let mut read_parent = false
  for item in page.entries {
    if item.parent_key(operation~) is Some(parent_key) &&
      !parents.contains(parent_key.0) {
      let parent = self.library.items().read_record(parent_key, operation) catch {
          ClientError(f) if f.reason is NotFound => raise invalid
          e => raise e
        }
      parent.validate_collection_member(collection, operation)
      personal_users = personal_users.observe(parent)
      parent.confirm_membership(collection.key, operation)
      parents[parent_key.0] = parent
      read_parent = true
    }
  }
  // A parent detail read creates another window for the collection to change.
  if read_parent {
    self.confirm_selection(collection, ancestors, operation)
  }
  { ..page, personal_users, }
}

///|
fn collection_items_route(key : CollectionKey, top : Bool) -> String {
  let route = "collections/\{key.0}/items"
  if top {
    route + "/top"
  } else {
    route
  }
}

///|
fn Item::validate_collection_member(
  self : Item,
  collection : Collection,
  operation : String,
) -> Unit raise ClientError {
  guard self.server_id.0 == collection.server_id.0 else {
    raise diagnostic(InstanceChanged, operation~, status=200)
  }
  guard self.library.same_library(collection.library) &&
    self.record_library_id() == collection.library_id.to_string() else {
    raise diagnostic(LibraryMismatch, operation~, status=200)
  }
  guard self.item_type != "annotation" &&
    !(self.raw is { "data": { "deleted": value, .. }, .. } && !(value is False)) else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
}

///|
fn Item::confirm_membership(
  self : Item,
  key : CollectionKey,
  operation : String,
) -> Unit raise ClientError {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  guard self.parent_key(operation~) is None &&
    self.raw is { "data": { "collections": Array(keys), .. }, .. } else {
    raise invalid
  }
  let mut found = false
  for value in keys {
    guard value is String(value) else { raise invalid }
    let collection = CollectionKey::parse(value) catch { _ => raise invalid }
    if collection.0 == key.0 {
      found = true
    }
  }
  guard found else { raise invalid }
}

///|
async fn Collections::recursive_collection_items(
  self : Collections,
  selector : CollectionSelector,
  start : Int32,
  limit : Int32,
  top : Bool,
  all : Bool,
  operation : String,
) -> Page[Item] {
  validate_collection_selector(selector, operation)
  let tree = self.tree()
  let (root, _) = tree.select_collection(selector, operation)
  let merged : Map[String, Item] = Map([])
  let mut depth = None
  let mut personal_users = NoPersonalUser
  for node in tree.entries {
    match depth {
      None if node.collection.key.0 != root.key.0 => continue
      None => depth = Some(node.depth)
      Some(root_depth) if node.depth <= root_depth => break
      _ => ()
    }
    let ancestors = tree.collection_ancestors(node.collection)
    personal_users = personal_users.merge(
      self.scan_collection_members(
        node.collection,
        ancestors,
        tree.version,
        top,
        merged,
        operation,
      ),
    )
  }
  let entries = merged.values().to_array()
  let scan : RecordScan = {
    entries,
    server_id: tree.server_id,
    version: tree.version,
    personal_users,
  }
  scan.page(entries, start, limit, all)
}

///|
async fn Collections::scan_collection_members(
  self : Collections,
  collection : Collection,
  ancestors : Array[Collection],
  baseline : LibraryVersion,
  top : Bool,
  merged : Map[String, Item],
  operation : String,
) -> PersonalUsers {
  let invalid = diagnostic(InvalidResponse, operation~, status=200)
  let seen : Set[String] = Set([])
  let mut personal_users = NoPersonalUser
  for start = 0, limit = 100, expected = None {
    self.confirm_selection(collection, ancestors, operation)
    let page = self.collection_item_page(
      collection,
      ancestors,
      start,
      limit,
      top,
      operation,
      baseline~,
    )
    guard expected is None || expected == Some(page.total) else {
      raise invalid
    }
    personal_users = personal_users.merge(page.personal_users)
    for item in page.entries {
      guard !seen.contains(item.key.0) else { raise invalid }
      seen.insert(item.key.0)
      match merged.get(item.key.0) {
        None => merged[item.key.0] = item
        Some(first) => {
          guard first.version.0 == item.version.0 &&
            same_collection_member_json(first.raw, item.raw) else {
            raise invalid
          }
        }
      }
    }
    guard page.next_start is Some(next) else {
      guard seen.length() == page.total else { raise invalid }
      break personal_users
    }
    continue next, (page.total - next).min(100), Some(page.total)
  }
}

///|
fn same_collection_member_json(first : Json, second : Json) -> Bool {
  match (first, second) {
    (Number(_), Number(_)) =>
      // The decoder preserves number tokens; Json equality rounds to Double.
      first.stringify() == second.stringify()
    (Object(left), Object(right)) => {
      guard left.length() == right.length() else { return false }
      for key, value in left {
        guard right.get(key) is Some(other) &&
          same_collection_member_json(value, other) else {
          return false
        }
      }
      true
    }
    (Array(left), Array(right)) => {
      guard left.length() == right.length() else { return false }
      for index, value in left {
        guard same_collection_member_json(value, right[index]) else {
          return false
        }
      }
      true
    }
    _ => first == second
  }
}
