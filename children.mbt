///|
const ITEMS_CHILDREN = "items.children"

///|
/// Read the selected personal or group library's direct children of `parent`.
/// This does not fetch the parent, recurse, or make separate content requests.
/// Fields already in the response, such as inline note HTML, remain in
/// `Item.raw`. An empty page does not establish parent existence or that there
/// are no annotations: only annotations returned by the service are visible.
/// Without a response instance header, `server_id` records the request binding only.
/// `since` filters changed objects, not deletions. `all` keeps the first
/// occurrence of each key and is not a snapshot. Neither form is a cache for
/// `list_if_modified`.
///
/// ```mbt check
/// test {
///   let group = @zotctl.GroupId::parse("7")
///   let items = @zotctl.Client::new().group_library(group).items()
///   let read : async (@zotctl.ItemKey) -> @zotctl.Page[@zotctl.Item] = parent => {
///     items.children(parent, limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::children(
  self : Items,
  parent : ItemKey,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
  sort~ : String = "dateModified",
  direction? : String,
  since? : Int64,
) -> Page[Item] {
  let query = ItemQuery::new(sort~, direction?)
  self.list_pages(
    query,
    DirectChildren(parent),
    start,
    limit,
    all,
    since,
    ITEMS_CHILDREN,
  )
}
