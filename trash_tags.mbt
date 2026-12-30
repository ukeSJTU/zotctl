///|
const LIST_TRASH_TAGS = "items.trash_tags"

///|
/// Browse tags in the selected library's trash, or only its top-level trash.
/// Names and types must match the scope's direct item tags at the same
/// library version. Missing item tag arrays or lost name/type pairs fail the
/// read. Counts are the service's reported values, not counts in the scope
/// or page.
///
/// ```mbt check
/// test {
///   let items = @zotctl.Client::new().personal_library().items()
///   let read : async () -> @zotctl.Page[@zotctl.Tag] = () => {
///     items.trash_tags(limit=10)
///   }
///   ignore(read)
/// }
/// ```
pub async fn Items::trash_tags(
  self : Items,
  start? : Int32,
  limit? : Int32,
  all~ : Bool = false,
  top~ : Bool = false,
) -> Page[Tag] {
  let operation = LIST_TRASH_TAGS
  let (offset, size) = record_page_bounds(start, limit, all, operation)
  let path = trash_route(top) + "/tags"
  let (server_id, reply) = self.library.read_tag_resource(path, operation)
  let (catalog, tags) = self.library.decode_tag_catalog(
    server_id, reply, operation,
  )
  if reply.headers.get("Link") is Some(link) {
    let url = self.library.client.url +
      self.library.target_id().api_path() +
      "/" +
      path
    check_item_page_link(
      link,
      url,
      catalog.page(tags, 0, 0, true),
      "",
      strict_relations=true,
      operation~,
    )
  }
  let (scan, _) = self.scan_trash(top, operation)
  guard scan.version.0 == catalog.version.0 else {
    raise diagnostic(VersionConflict, operation~, status=200)
  }
  let personal_users = scan.personal_users.merge(catalog.personal_users)
  guard !(personal_users is ConflictingPersonalUsers) else {
    raise diagnostic(LibraryMismatch, operation~, status=200)
  }
  let direct : Set[(String, Int64)] = Set([])
  for item in scan.entries {
    guard item.direct_tag_pairs(operation) is Some(pairs) else {
      raise diagnostic(
        InvalidResponse,
        operation="tags.membership_unavailable",
        status=200,
      )
    }
    for pair in pairs {
      direct.insert(pair)
    }
  }
  guard direct.length() == tags.length() &&
    tags.iter().all(tag => direct.contains((tag.tag, tag.tag_type))) else {
    raise diagnostic(InvalidResponse, operation~, status=200)
  }
  { ..scan, personal_users, }.page(tags, offset, size, all)
}
