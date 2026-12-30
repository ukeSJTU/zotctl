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
  if self.import_snapshot is Some(snapshot) {
    return self.reconcile_import_batch(
      snapshot, results, plan, prior_created, allowed,
    )
  }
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

///|
async fn CreateBatchOperation::reconcile_import_batch(
  self : CreateBatchOperation,
  snapshot : ImportSnapshot,
  results : Array[CreateOutcome],
  plan : CreateBatchPlan,
  prior_created : Set[String],
  allowed : (String) -> Bool,
) -> Unit {
  let user = self.import_user_id()
  guard !self.import_account_conflict &&
    !(snapshot.library is Personal && user is None) else {
    return
  }
  let client = self.batch_client()
  let info = client.discover_server(strict_instance=true)
  guard info.server_id.0 == snapshot.server_id.0 &&
    snapshot.schema is Some(previous) &&
    info.zotero_schema_version == previous.zotero_schema_version else {
    return
  }
  let library = { ..self.items.library, client, }
  let observed = library.items().scan_import_rechecked(user, Some(previous))
  let created = prior_created.copy()
  for outcome in results {
    if outcome is Created(key, _) {
      created.insert(key.0)
    }
  }
  for index, outcome in results {
    guard outcome is Unknown(evidence) &&
      !(evidence.failure.reason is InstanceChanged) else {
      continue
    }
    let candidates = []
    for row in observed.entries {
      let item = row.item
      let key = item.key.0
      guard allowed(key) &&
        !created.contains(key) &&
        !snapshot.versions.contains(key) else {
        continue
      }
      let candidate = if row.recycled &&
        item.raw is Object(raw) &&
        raw.get("data") is Some(Object(data)) {
        let raw = raw.copy()
        let data = data.copy()
        data.remove("deleted")
        raw["data"] = Json::object(data)
        { ..item, raw: Json::object(raw), }
      } else {
        item
      }
      if self.drafts[index].matches_create_candidate(
          candidate,
          plan.rows[index],
        ) {
        candidates.push(item.key)
      }
    }
    candidates.sort_by_key(key => key.0)
    results[index] = Unknown({ ..evidence, candidates, checked_complete: true, })
  }
}
