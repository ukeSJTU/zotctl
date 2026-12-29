///|
// A match is evidence only: another writer could have created the same note.
async fn CreateOperation::reconcile(
  self : CreateOperation,
  info : UnconfirmedCreate,
  grant : Authorization,
  plan : CreatePreview,
) -> Unit {
  let client = self.items.library.client
  let id = client.server_info().server_id
  guard id.0 == grant.server_id.0 else { return }
  let (_, headers) = client.bound_headers()
  let library = info.library

  let query = ItemQuery::new()
  let seen : Set[String] = Set([])
  let matched : Set[String] = Set([])
  let mut repeated = false
  let bibliography = self.draft.is_bibliography()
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
      if !item.matches_create_source(plan.actual_library_id) {
        repeated = true
        continue
      }
      repeated = repeated || seen.contains(key)
      seen.insert(key)
      let matches = self.draft.matches_create_candidate(item, plan.after)
      if matches &&
        is_not_write_secret(key, grant, self.token) &&
        !matched.contains(key) {
        matched.insert(key)
        info.candidates.push(item.key)
      }
    }
    let current = (page.total, page.version.0)
    if bounds is Some(previous) && current != previous {
      break
    }
    guard page.next_start is Some(next) else {
      if !bibliography || (!repeated && seen.length() == page.total) {
        self.result = Some(Unknown({ ..info, checked_complete: true, }))
      }
      break
    }
    continue next, Some(current)
  }
}

///|
fn NewItem::matches_create_candidate(
  self : NewItem,
  item : Item,
  submitted : Json,
) -> Bool {
  match self.content {
    BibliographyDraft(_) => matches_bibliography(item, submitted)
    NoteDraft(expected) =>
      matches_note(item, self.parent) &&
      item.raw is { "data": { "note": String(html), .. }, .. } &&
      html == expected
  }
}
