///|
/// A tag in a collection's member scope. `num_items` is the service's
/// library-wide count for this tag and type, not the collection's count.
///
/// ```mbt check
/// test {
///   let count : (@zotctl.CollectionTag) -> Int64 = tag => tag.num_items
///   ignore(count)
/// }
/// ```
pub struct CollectionTag {
  tag : String
  tag_type : Int64
  num_items : Int64
  raw : Json
}

///|
/// Read tags for one confirmed collection. `top` restricts the member scope
/// to top-level items; this operation does not recurse into subcollections.
///
/// ```mbt check
/// test {
///   let collections = @zotctl.Client::new().personal_library().collections()
///   let key = @zotctl.CollectionKey::parse("ABCD2345")
///   let read : async () -> @zotctl.Page[@zotctl.CollectionTag] = () => {
///     collections.tags(Key(key), top=true)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Collections::tags(
  self : Collections,
  selector : CollectionSelector,
  start~ : Int32 = 0,
  limit~ : Int32 = 20,
  top~ : Bool = false,
) -> Page[CollectionTag] {
  let operation = "collections.tags"
  ignore(collection_page_path("", start, limit, None, operation))
  let (collection, ancestors) = self.collection_selection(selector, operation)
  let route = collection_items_route(collection.key, top) + "/tags"
  let path = collection_page_path(route, start, limit, None, operation)
  let (id, reply) = self.collection_read(path, operation)
  self.confirm_selection(collection, ancestors, operation)
  decode_collection_page(reply, id, start, limit, operation, raw => {
    let invalid = diagnostic(InvalidResponse, operation~, status=200)
    guard raw
      is {
        "tag": String(tag),
        "meta": { "type": kind, "numItems": count, .. },
        ..
      } &&
      !tag.is_empty() else {
      raise invalid
    }
    let tag_type = nonnegative(kind) catch { _ => raise invalid }
    let num_items = nonnegative(count) catch { _ => raise invalid }
    { tag, tag_type, num_items, raw, }
  })
}
