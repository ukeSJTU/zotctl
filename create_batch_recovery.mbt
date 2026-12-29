///|
// A single scan supplies evidence to every uncertain position; it never
// changes Unknown to Created or replaces the original dispatch failure.
async fn CreateBatchOperation::reconcile_batch(
  self : CreateBatchOperation,
  grant : Authorization,
  results : Array[CreateOutcome],
  plan : CreateBatchPlan,
  prior_created : Set[String],
  allowed : (String) -> Bool,
) -> Unit {
  let client = self.items.library.client
  let id = client.server_info().server_id
  guard id.0 == grant.server_id.0 else { return }
  let (_, headers) = client.bound_headers()
  let created : Set[String] = Set([])
  let unknown : Array[UnconfirmedCreate] = []
  for result in results {
    match result {
      Created(key, _) => created.insert(key.0)
      Unknown(u) if u.failure.reason != InstanceChanged => unknown.push(u)
      _ => ()
    }
  }
  let seen : Set[String] = Set([])
  let mut repeated = false
  let library = self.items.library.target_id()

  let query = ItemQuery::new()
  for start = 0, bounds = None {
    let path = query.page_path(LibraryItems, start, 100, None)
    let operation = "items.create_batch.check"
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
      if !item.matches_create_source(plan.library_id) {
        repeated = true
        continue
      }
      let duplicate = seen.contains(key)
      if duplicate {
        repeated = true
      }
      seen.insert(key)
      guard allowed(key) &&
        !created.contains(key) &&
        !prior_created.contains(key) else {
        continue
      }
      for u in unknown {
        let draft = self.drafts[u.index]
        let matches = draft.matches_create_candidate(item, plan.rows[u.index])
        if matches && (!duplicate || !u.candidates.iter().any(k => k.0 == key)) {
          u.candidates.push(item.key)
        }
      }
    }
    let current = (page.total, page.version.0)
    if bounds is Some(previous) && current != previous {
      break
    }
    guard page.next_start is Some(next) else {
      if !repeated && seen.length() == page.total {
        for u in unknown {
          results[u.index] = Unknown({ ..u, checked_complete: true, })
        }
      }
      break
    }
    continue next, Some(current)
  }
}
