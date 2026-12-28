///|
// A match is evidence only: another writer could have created the same note.
async fn CreateOperation::reconcile(
  self : CreateOperation,
  info : UnconfirmedCreate,
  grant : Authorization,
) -> Unit {
  let client = self.items.library.client
  let id = client.server_info().server_id
  let (_, headers) = client.bound_headers()
  let library : LibraryId = Personal

  let query = ItemQuery::new()
  let seen : Set[String] = Set([])
  for start = 0, bounds = None {
    let path = query.page_path(LibraryItems, start, 100, None)
    let operation = "items.create.check"
    let reply = client.read({
      url: client.url + library.api_path() + "/" + path,
      headers,
      operation,
      require_instance_on_success: false,
    })
    guard reply.headers.get("Zotero-Server-ID") == Some(id.0) else { break }
    let page = decode_page(path, library, reply, id, start, 100, operation)
    for item in page.entries {
      let key = item.key.0
      if is_not_write_secret(key, grant, self.token) &&
        !seen.contains(key) &&
        matches_note(item, info.parent) &&
        item.raw is { "data": { "note": String(html), .. }, .. } &&
        html == self.draft.html {
        seen.insert(key)
        info.candidates.push(item.key)
      }
    }
    let current = (page.total, page.version.0)
    if bounds is Some(previous) && current != previous {
      break
    }
    guard page.next_start is Some(next) else {
      self.result = Some(Unknown({ ..info, checked_complete: true, }))
      break
    }
    continue next, Some(current)
  }
}
