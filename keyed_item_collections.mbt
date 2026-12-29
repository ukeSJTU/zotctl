///|
fn keyed_collection_changes(
  changes : Json,
) -> Array[CollectionKey] raise ClientError {
  guard changes
    is { "collections": { "before": before, "after": after, .. }, .. } else {
    return []
  }
  let old = if before is Null { [] } else { bibliography_collections(before) }
  let new = bibliography_collections(after)
  let old_names = Set(old.map(key => key.0))
  let new_names = Set(new.map(key => key.0))
  let keys = []
  for key in old {
    if !new_names.contains(key.0) {
      keys.push(CollectionKey::parse(key.0))
    }
  }
  for key in new {
    if !old_names.contains(key.0) {
      keys.push(CollectionKey::parse(key.0))
    }
  }
  keys
}

///|
async fn Items::read_keyed_collection(
  self : Items,
  key : CollectionKey,
  actual : Int64?,
) -> Collection {
  let row = self.library
    .collections()
    .read_collection_detail(
      key,
      None,
      KEYED_ITEM,
      write_library?=actual,
      strict_instance=true,
    )
  guard row is Modified(collection) && collection.version.0 > 0L else {
    raise diagnostic(InvalidResponse, operation=KEYED_ITEM)
  }
  collection
}
