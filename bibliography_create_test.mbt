///|
async fn bibliography_fixture_schema(conn : @http.ServerConnection) -> Unit {
  conn.send_response(200, "Schema", extra_headers={
    "Zotero-Server-ID": "writer",
    "Zotero-Schema-Version": "44",
  })
  let schema =
    #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"volume"},{"field":"accessDate"}],"creatorTypes":[{"creatorType":"author"}]},{"itemType":"book","fields":[{"field":"title"}],"creatorTypes":[]}]}
  conn.text.write(schema)
}

///|
fn bibliography_fixture_record(
  key : String,
  data : Json,
  library~ : Json = { "type": "user", "id": 13 },
) -> Json {
  { "key": key, "version": 7, "library": library, "data": data }
}

///|
async test "single bibliography creates an unkeyed personal item and reads it back" {
  let key = "EFGH2345"
  let data : Json = {
    "itemType": "journalArticle",
    "title": "Example",
    "volume": "12",
  }
  let record = bibliography_fixture_record(key, data)
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": record },
        "success": { "0": key },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, paths, tokens, payloads) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::journal_article({
        "title": "Example",
        "volume": "12",
      })
      let grant = client.authorize("Example")
      let op = items.create(draft)
      guard op.submit(grant) is Created(k, version) else {
        fail("bibliographic receipt was not confirmed")
      }
      assert_eq(k.0, key)
      assert_eq(version.0, 7L)
      let item = items.get(k)
      assert_true(item.data is Bibliography(_))
      assert_eq(item.item_type, "journalArticle")
      assert_eq(tokens.length(), 1)
      assert_eq(payloads, [Json::array([data])])
      assert_true(paths.contains("/api/schema"))
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_eq(req.path, "/api/users/0/items/" + key)
        conn.send_response(200, "Item", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "7",
        })
        conn.text.write(record.stringify())
      }
    },
  )
}

///|
async test "bibliography receipt accepts UTC midnight and unordered tags with default type" {
  let key = "EFGH2345"
  let record = bibliography_fixture_record(key, {
    "itemType": "journalArticle",
    "title": "Example",
    "accessDate": "2024-02-29T00:00:00Z",
    "tags": [{ "tag": "beta", "type": 1 }, { "tag": "alpha", "type": 0 }],
    "creators": [
      { "creatorType": "author", "firstName": "", "lastName": "Writer" },
    ],
    "volume": "",
  })
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": record },
        "success": { "0": key },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, _, _) => {
      let draft = @zotctl.NewItem::journal_article({
        "title": " Example ",
        "accessDate": "2024-02-29",
        "tags": [{ "tag": "alpha" }, { "tag": "beta", "type": 1 }],
        "creators": [{ "creatorType": "author", "lastName": "Writer" }],
      })
      let grant = client.authorize("Example")
      assert_true(
        client.personal_library().items().create(draft).submit(grant)
        is Created(_, _),
      )
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        conn.send_response(404, "No match", extra_headers={
          "Zotero-Server-ID": "writer",
        })
      }
    },
  )
}

///|
async test "bibliography missing explicit receipt content stays unknown with only matching candidates" {
  let key = "EFGH2345"
  let wrong = bibliography_fixture_record(key, {
    "itemType": "journalArticle",
    "title": "Example",
  })
  let matches = bibliography_fixture_record("AAAA2345", {
    "itemType": "journalArticle",
    "title": "Example",
    "volume": "12",
  })
  let other = bibliography_fixture_record("BBBB2345", {
    "itemType": "book",
    "title": "Example",
    "volume": "12",
  })
  let secret = bibliography_fixture_record("ABCD6789", {
    "itemType": "journalArticle",
    "title": "Example",
    "volume": "12",
  })
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": wrong },
        "success": { "0": key },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, tokens, _) => {
      let draft = @zotctl.NewItem::journal_article({
        "title": "Example",
        "volume": "12",
      })
      let grant = client.authorize("Example")
      let op = client.personal_library().items().create(draft)
      guard op.submit(grant) is Unknown(evidence) else {
        fail("contradictory receipt")
      }
      assert_eq(evidence.response_keys.map(k => k.0), [key])
      assert_eq(evidence.candidates.map(k => k.0), ["AAAA2345"])
      assert_true(evidence.checked_complete)
      evidence.candidates.clear()
      assert_true(
        op.outcome() is Some(Unknown(saved)) && saved.candidates.length() == 1,
      )
      assert_true(refused(op, grant).reason is InputError)
      assert_eq(tokens.length(), 1)
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.send_response(200, "Page", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
          "Total-Results": "4",
        })
        conn.text.write(
          Json::array([wrong, matches, other, secret]).stringify(),
        )
      }
    },
  )
}

///|
async fn bibliography_fixture_collection(
  conn : @http.ServerConnection,
  version : Int32,
  key~ : String = "ABCD2345",
  library~ : Json = { "type": "user", "id": 13 },
  deleted~ : Bool = false,
) -> Unit {
  conn.send_response(200, "Collection", extra_headers={
    "Zotero-Server-ID": "writer",
    "Last-Modified-Version": version.to_string(),
  })
  let record : Json = {
    "key": key,
    "version": version,
    "library": library,
    "data": { "key": key, "version": version, "deleted": deleted },
  }
  conn.text.write(record.stringify())
}

///|
async test "bibliography preview verifies the named live collection in the selected library" {
  let mut mode = "live"
  create_service(
    _ => fail("preview wrote"),
    (client, paths, _, _) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      assert_eq(items.preview_create(draft).after, draft.to_json())
      for next in ["missing", "deleted", "wrong-key", "group", "zero-version"] {
        mode = next
        try items.preview_create(draft) catch {
          @zotctl.ClientError(f) =>
            assert_true(
              f.reason
              is (NotFound | InvalidResponse | InputError | LibraryMismatch),
            )
          e => raise e
        } noraise {
          _ => fail("unsafe collection was accepted")
        }
      }
      assert_false(paths.contains("/api/local/authorize"))
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
        return
      }
      assert_eq(req.path, "/api/users/0/collections/ABCD2345")
      match mode {
        "missing" =>
          conn.send_response(404, "Missing", extra_headers={
            "Zotero-Server-ID": "writer",
          })
        "deleted" => bibliography_fixture_collection(conn, 7, deleted=true)
        "wrong-key" => bibliography_fixture_collection(conn, 7, key="EFGH2345")
        "group" =>
          bibliography_fixture_collection(conn, 7, library={
            "type": "group",
            "id": 7,
          })
        "zero-version" => bibliography_fixture_collection(conn, 0)
        _ => bibliography_fixture_collection(conn, 7)
      }
    },
  )
}

///|
async test "single bibliography does not dispatch when collection version changes between preflight reads" {
  let mut reads = 0
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      let grant = client.authorize("Example")
      let op = items.create(draft)
      assert_eq(refused(op, grant).http_status, Some(412))
      assert_eq(reads, 2)
      assert_eq(tokens.length(), 0)
      assert_true(op.outcome() is None)
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_eq(req.path, "/api/users/0/collections/ABCD2345")
        reads += 1
        bibliography_fixture_collection(conn, reads)
      }
    },
  )
}

///|
async test "group mixed create confirms bibliography and note in original index order" {
  let group : Json = { "type": "group", "id": 17 }
  let first = bibliography_fixture_record(
    "ABCD2345",
    { "itemType": "book", "title": "Example" },
    library=group,
  )
  let second = bibliography_fixture_record(
    "EFGH2345",
    { "itemType": "note", "note": "normalized" },
    library=group,
  )
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "1": second, "0": first },
        "success": { "1": "EFGH2345", "0": "ABCD2345" },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, paths, tokens, payloads) => {
      let items = client.group_library(@zotctl.GroupId::parse("17")).items()
      let book = @zotctl.NewItem::book({ "title": "Example" })
      let note = @zotctl.NewItem::note(Text("Note"))
      let grant = client.authorize("Example")
      let op = items.create_batch([book, note])
      guard op.submit(grant) is [Created(a, _), Created(b, _)] else {
        fail("mixed group batch not confirmed")
      }
      assert_eq([a.0, b.0], ["ABCD2345", "EFGH2345"])
      assert_eq(payloads, [Json::array([book.to_json(), note.to_json()])])
      assert_eq(tokens.length(), 1)
      assert_true(paths.contains("/api/schema"))
    },
    write_paths=["/api/groups/17/items"],
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        conn.send_response(404, "Missing", extra_headers={
          "Zotero-Server-ID": "writer",
        })
      }
    },
  )
}

///|
async test "mixed physical batch stops before POST when a preflight collection disappears" {
  let mut reads = 0
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      let items = client.personal_library().items()
      let grant = client.authorize("Example")
      let batch = items.create_batch([
        @zotctl.NewItem::note(Text("Note")),
        draft,
      ])
      try batch.submit(grant) catch {
        @zotctl.ClientError(f) => assert_eq(f.http_status, Some(412))
        e => raise e
      } noraise {
        _ => fail("batch sent despite missing collection")
      }
      assert_true(batch.outcomes() is None)
      assert_eq(reads, 2)
      assert_true(tokens.is_empty())
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_eq(req.path, "/api/users/0/collections/ABCD2345")
        reads += 1
        if reads == 1 {
          bibliography_fixture_collection(conn, 7)
        } else {
          conn.send_response(404, "Missing", extra_headers={
            "Zotero-Server-ID": "writer",
          })
        }
      }
    },
  )
}

///|
async test "mixed batch preserves trusted note and scans only uncertain bibliography positions" {
  let group : Json = { "type": "group", "id": 17 }
  let note = bibliography_fixture_record(
    "ABCD2345",
    { "itemType": "note", "note": "saved" },
    library=group,
  )
  let false_note = bibliography_fixture_record(
    "EFGH2345",
    { "itemType": "note", "note": "other" },
    library=group,
  )
  let candidates = [
    bibliography_fixture_record(
      "AAAA2345",
      { "itemType": "book", "title": "First" },
      library=group,
    ),
    bibliography_fixture_record(
      "BBBB2345",
      { "itemType": "book", "title": "Second" },
      library=group,
    ),
  ]
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": note, "1": false_note },
        "success": { "0": "ABCD2345", "1": "EFGH2345" },
        "failed": {
          "2": { "key": "", "code": 400, "message": "SENSITIVE-ERROR-BODY" },
        },
        "unchanged": {},
      })
    },
    (client, paths, tokens, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("17")).items()
      let grant = client.authorize("Example")
      let op = items.create_batch([
        @zotctl.NewItem::note(Text("Note")),
        @zotctl.NewItem::book({ "title": "First" }),
        @zotctl.NewItem::book({ "title": "Second" }),
      ])
      guard op.submit(grant)
        is [Created(key, _), Unknown(first), Unknown(second)] else {
        fail("invalid mixed batch classifications")
      }
      assert_eq(key.0, "ABCD2345")
      assert_eq(first.response_keys.map(k => k.0), ["EFGH2345"])
      assert_eq(first.candidates.map(k => k.0), ["AAAA2345"])
      assert_eq(second.candidates.map(k => k.0), ["BBBB2345"])
      assert_true(first.checked_complete && second.checked_complete)
      assert_eq([first.index, second.index], [1, 2])
      assert_eq(tokens.length(), 1)
      assert_eq(
        paths.filter(path => path.has_prefix("/api/groups/17/items?")).length(),
        1,
      )
    },
    write_paths=["/api/groups/17/items"],
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_true(req.path.has_prefix("/api/groups/17/items?"))
        conn.send_response(200, "Page", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
          "Total-Results": "2",
        })
        conn.text.write(Json::array(candidates).stringify())
      }
    },
  )
}

///|
async test "mixed personal batch rejects conflicting known library IDs before POST" {
  let parent = bibliography_fixture_record(
    "EFGH2345",
    { "itemType": "book", "title": "Parent" },
    library={ "type": "user", "id": 21 },
  )
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let items = client.personal_library().items()
      let grant = client.authorize("Example")
      let batch = items.create_batch([
        @zotctl.NewItem::note(
          Text("Note"),
          parent=@zotctl.ItemKey::parse("EFGH2345"),
        ),
        @zotctl.NewItem::book({
          "title": "Example",
          "collections": ["ABCD2345"],
        }),
      ])
      try batch.submit(grant) catch {
        @zotctl.ClientError(f) => assert_true(f.reason is LibraryMismatch)
        e => raise e
      } noraise {
        _ => fail("contradictory personal library identities dispatched")
      }
      assert_true(batch.outcomes() is None && tokens.is_empty())
    },
    get=(req, conn) => {
      match req.path {
        "/api/schema" => bibliography_fixture_schema(conn)
        "/api/users/0/collections/ABCD2345" =>
          bibliography_fixture_collection(conn, 7)
        "/api/users/0/items/EFGH2345" => {
          conn.send_response(200, "Parent", extra_headers={
            "Zotero-Server-ID": "writer",
            "Last-Modified-Version": "7",
          })
          conn.text.write(parent.stringify())
        }
        _ =>
          conn.send_response(404, "Missing", extra_headers={
            "Zotero-Server-ID": "writer",
          })
      }
    },
  )
}

///|
async test "bibliography cannot disclose a grant value through a collection key" {
  create_service(
    _ => fail("credential collision dispatched"),
    (client, paths, tokens, _) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      let grant = client.authorize("Example")
      paths.clear()
      let op = items.create(draft)
      assert_true(refused(op, grant).reason is InputError)
      assert_true(op.outcome() is None && paths.is_empty() && tokens.is_empty())
    },
    key="ABCD2345",
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        bibliography_fixture_collection(conn, 7)
      }
    },
  )
}

///|
async test "bibliography retries its preflight when another same-instance write crosses it" {
  let during_recheck = @async.Semaphore(1, initial_value=0)
  let resume_recheck = @async.Semaphore(1, initial_value=0)
  let mut version = 7
  let mut reads = 0
  create_service(
    conn => {
      version = 8
      send_created(conn, created_document())
    },
    (client, _, tokens, payloads) => {
      let items = client.personal_library().items()
      let book = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      let grant = client.authorize("Example")
      let op = items.create(book)
      @async.with_timeout(5000, () => {
        @async.with_task_group(group => {
          let attempt = group.spawn(() => refused(op, grant))
          during_recheck.acquire()
          assert_true(
            items
            .create(@zotctl.NewItem::note(Text("Other writer")))
            .submit(grant)
            is Created(_, _),
          )
          resume_recheck.release()
          assert_eq(attempt.wait().http_status, Some(412))
        })
      })
      assert_true(op.outcome() is None)
      assert_eq(reads, 3)
      assert_eq(tokens.length(), 1)
      assert_true(payloads is [[{ "itemType": "note", .. }]])
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_eq(req.path, "/api/users/0/collections/ABCD2345")
        reads += 1
        let observed = version
        if reads == 2 {
          during_recheck.release()
          resume_recheck.acquire()
        }
        bibliography_fixture_collection(conn, observed)
      }
    },
  )
}

///|
async test "create many keeps mixed drafts ordered across 50 and preserves global unknown index" {
  let mut posts = 0
  let keys = Array::makei(50, i => "KEYS22\{i / 8 + 2}\{i % 8 + 2}")
  let book_data : Json = { "itemType": "book", "title": "Example" }
  create_service(
    conn => {
      posts += 1
      if posts == 1 {
        let rows : Map[String, Json] = Map([])
        let ids : Map[String, Json] = Map([])
        for i, key in keys {
          rows[i.to_string()] = bibliography_fixture_record(key, {
            "itemType": "note",
            "note": "normalized",
          })
          ids[i.to_string()] = Json::string(key)
        }
        send_created(conn, {
          "successful": Json::object(rows),
          "success": Json::object(ids),
          "failed": {},
          "unchanged": {},
        })
      } else {
        conn.send_response(412, "Duplicate token", extra_headers={
          "Zotero-Server-ID": "writer",
        })
      }
    },
    (client, _, tokens, payloads) => {
      let items = client.personal_library().items()
      let grant = client.authorize("Example")
      let note = @zotctl.NewItem::note(Text("Note"))
      let drafts = Array::make(50, note)
      drafts.push(@zotctl.NewItem::book({ "title": "Example" }))
      let many = items.create_many(drafts)
      many.submit_next(grant)
      assert_eq(many.next_index(), Some(50))
      many.submit_next(grant)
      let outcome = many.outcomes()
      for i in 0..<50 {
        assert_true(outcome[i] is Some(Created(key, _)) && key.0 == keys[i])
      }
      guard outcome[50] is Some(Unknown(u)) else {
        fail("missing uncertain tail")
      }
      assert_eq(u.index, 50)
      assert_eq(u.failure.http_status, Some(412))
      assert_eq(u.candidates.map(k => k.0), ["AAAA2345"])
      assert_true(u.library is Personal && u.checked_complete)
      assert_true(many.next_index() is None)
      assert_true(tokens is [a, b] && a != b)
      assert_true(
        payloads is [Array(head), [last]] &&
        head.length() == 50 &&
        last == book_data,
      )
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.send_response(200, "Page", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
          "Total-Results": "2",
        })
        conn.text.write(
          Json::array([
            bibliography_fixture_record(keys[0], book_data),
            bibliography_fixture_record("AAAA2345", book_data),
          ]).stringify(),
        )
      }
    },
  )
}

///|
async test "bibliography must not dispatch on an ambiguous instance identity" {
  let id = "writer,writer"
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::book({ "title": "Example" })
      let grant = client.authorize("Example")
      let op = items.create(draft)
      assert_true(refused(op, grant).reason is InvalidResponse)
      assert_true(tokens.is_empty() && op.outcome() is None)
    },
    id~,
    get=(req, conn) => {
      if req.path == "/api/schema" {
        conn.send_response(200, "Schema", extra_headers={
          "Zotero-Server-ID": id,
          "Zotero-Schema-Version": "44",
        })
        conn.write(
          b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else {
        conn.send_response(404, "Missing", extra_headers={
          "Zotero-Server-ID": id,
        })
      }
    },
  )
}

///|
async test "bibliography does not confirm an unkeyed receipt from a different actual personal library" {
  let data : Json = {
    "itemType": "book",
    "title": "Example",
    "collections": ["ABCD2345"],
  }
  let foreign = bibliography_fixture_record("EFGH2345", data, library={
    "type": "user",
    "id": 14,
  })
  let expected = bibliography_fixture_record("AAAA2345", data)
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": foreign },
        "success": { "0": "EFGH2345" },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, tokens, _) => {
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "collections": ["ABCD2345"],
      })
      let grant = client.authorize("Example")
      guard client.personal_library().items().create(draft).submit(grant)
        is Unknown(evidence) else {
        fail("unexpected confirmation from another personal library")
      }
      assert_eq(evidence.response_keys.map(k => k.0), ["EFGH2345"])
      assert_eq(evidence.candidates.map(k => k.0), ["AAAA2345"])
      assert_false(evidence.checked_complete)
      assert_eq(tokens.length(), 1)
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else if req.path == "/api/users/0/collections/ABCD2345" {
        bibliography_fixture_collection(conn, 7)
      } else {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.send_response(200, "Page", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
          "Total-Results": "2",
        })
        conn.text.write(Json::array([foreign, expected]).stringify())
      }
    },
  )
}

///|
async test "bibliography cancellation after dispatch preserves unknown and spends the single-use grant" {
  let posted = @async.Semaphore(1, initial_value=0)
  create_service(
    _ => {
      posted.release()
      @async.sleep(60000)
    },
    (client, paths, tokens, _) => {
      let items = client.personal_library().items()
      let grant = client.authorize("Example")
      let draft = @zotctl.NewItem::book({ "title": "Example" })
      let operation = items.create(draft)
      @async.with_timeout(4000, () => {
        @async.with_task_group(group => {
          let task = group.spawn(
            () => operation.submit(grant),
            allow_failure=true,
          )
          posted.acquire()
          task.cancel()
          try task.wait() catch {
            @async.WaitedTaskAlreadyCancelled => ()
            e => raise e
          } noraise {
            _ => fail("expected cancellation")
          }
          assert_true(
            operation.outcome() is Some(Unknown(evidence)) &&
            !evidence.checked_complete,
          )
          assert_true(refused(operation, grant).reason is InputError)
          assert_true(
            refused(items.create(draft), grant).reason is AuthRequired,
          )
          assert_eq(tokens.length(), 1)
          assert_false(
            paths.iter().any(path => path.has_prefix("/api/users/0/items?")),
          )
        })
      })
    },
    remember=false,
    get=(req, conn) => {
      assert_eq(req.path, "/api/schema")
      bibliography_fixture_schema(conn)
    },
  )
}

///|
async test "bibliography instance change at response is unknown without inspecting another instance" {
  create_service(
    conn => {
      conn.send_response(412, "Replaced", extra_headers={
        "Zotero-Server-ID": "other-instance",
      })
    },
    (client, paths, tokens, _) => {
      let items = client.personal_library().items()
      let grant = client.authorize("Example")
      let op = items.create(@zotctl.NewItem::book({ "title": "Example" }))
      guard op.submit(grant) is Unknown(info) else {
        fail("possibly dispatched write was not kept unknown")
      }
      assert_true(
        info.failure.reason is InstanceChanged && info.server_id.0 == "writer",
      )
      assert_false(info.checked_complete)
      assert_eq(tokens.length(), 1)
      assert_false(
        paths.iter().any(path => path.has_prefix("/api/users/0/items?")),
      )
    },
    get=(req, conn) => {
      assert_eq(req.path, "/api/schema")
      bibliography_fixture_schema(conn)
    },
  )
}

///|
async test "mutation of bibliography input and preview JSON cannot change the submitted value" {
  let data : Json = { "itemType": "book", "title": "Original" }
  let record = bibliography_fixture_record("ABCD2345", data)
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": record },
        "success": { "0": "ABCD2345" },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, _, payloads) => {
      let fields : Map[String, Json] = { "title": "Original" }
      let draft = @zotctl.NewItem::book(Json::object(fields))
      fields["title"] = "Changed original"
      let items = client.personal_library().items()
      let plan = items.preview_create(draft)
      guard plan.after is Object(copy) else { fail("missing preview") }
      copy["title"] = "Changed preview"
      let grant = client.authorize("Example")
      assert_true(items.create(draft).submit(grant) is Created(_, _))
      assert_eq(payloads, [Json::array([data])])
    },
    get=(req, conn) => {
      assert_eq(req.path, "/api/schema")
      bibliography_fixture_schema(conn)
    },
  )
}

///|
async test "runtime bibliography cannot submit upstream-skipped names or their aliases" {
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let grant = client.authorize("Example")
      let schema = client.schema()
      let items = client.personal_library().items()
      for
        name in [
          "md5", "mtime", "checksum", "lastRead", "linkMode", "filename", "contentType",
          "charset", "path", "annotationType", "annotationAuthorName", "annotationText",
          "annotationComment", "annotationColor", "annotationPageLabel", "annotationSortIndex",
          "annotationPosition",
        ] {
        let input = "{\"itemType\":\"book\",\"title\":\"Example\",\"\{name}\":\"SensitiveMarker\"}"
        let draft = schema.new_item(input) catch {
          @zotctl.ClientError(f) => {
            assert_true(f.reason is InputError)
            continue
          }
        }
        ignore(items.create(draft).submit(grant))
        fail("upstream-skipped field accepted")
      }
      assert_true(tokens.is_empty())
    },
    get=(req, conn) => {
      assert_eq(req.path, "/api/schema")
      conn.send_response(200, "Schema", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
      })
      let fields : Array[Json] = [
        { "field": "md5", "baseField": "checksum" },
        { "field": "storageNote", "baseField": "path" },
      ]
      for
        field in [
          "title", "mtime", "lastRead", "linkMode", "filename", "contentType", "charset",
          "annotationType", "annotationAuthorName", "annotationText", "annotationComment",
          "annotationColor", "annotationPageLabel", "annotationSortIndex", "annotationPosition",
        ] {
        fields.push({ "field": field })
      }
      let schema : Json = {
        "version": 44,
        "itemTypes": [
          {
            "itemType": "book",
            "fields": Json::array(fields),
            "creatorTypes": [],
          },
        ],
      }
      conn.text.write(schema.stringify())
    },
  )
}

///|
async test "rounded receipt tags are unknown and rounded candidate tags never match" {
  let bad = @json.parse(
    "{\"itemType\":\"book\",\"title\":\"Example\",\"tags\":[{\"tag\":\"one\",\"type\":1.00000000000000001}]}",
    preserve_number_repr=true,
  )
  let good = @json.parse(
    "{\"itemType\":\"book\",\"title\":\"Example\",\"tags\":[{\"tag\":\"one\",\"type\":10e-1}]}",
    preserve_number_repr=true,
  )
  let receipt = bibliography_fixture_record("ABCD2345", bad)
  let candidate = bibliography_fixture_record("EFGH2345", good)
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": receipt },
        "success": { "0": "ABCD2345" },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, tokens, _) => {
      let draft = @zotctl.NewItem::book({
        "title": "Example",
        "tags": [{ "tag": "one", "type": 1 }],
      })
      let grant = client.authorize("Example")
      let items = client.personal_library().items()
      guard items.create(draft).submit(grant) is Unknown(info) else {
        fail("rounded receipt tag was confirmed")
      }
      assert_eq(info.candidates.map(k => k.0), ["EFGH2345"])
      assert_true(info.checked_complete)
      assert_eq(tokens.length(), 1)
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.send_response(200, "Page", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
          "Total-Results": "2",
        })
        conn.text.write(Json::array([receipt, candidate]).stringify())
      }
    },
  )
}

///|
async test "mixed batch keeps a zero-version note unknown without losing a valid book" {
  let book = bibliography_fixture_record("ABCD2345", {
    "itemType": "book",
    "title": "Example",
  })
  let note : Json = {
    "key": "EFGH2345",
    "version": 0,
    "library": { "type": "user", "id": 13 },
    "data": { "itemType": "note", "note": "saved" },
  }
  create_service(
    conn => {
      send_created(conn, {
        "successful": { "0": book, "1": note },
        "success": { "0": "ABCD2345", "1": "EFGH2345" },
        "failed": {},
        "unchanged": {},
      })
    },
    (client, _, tokens, _) => {
      let items = client.personal_library().items()
      let op = items.create_batch([
        @zotctl.NewItem::book({ "title": "Example" }),
        @zotctl.NewItem::note(Text("Note")),
      ])
      let grant = client.authorize("Example")
      guard op.submit(grant) is [Created(book, version), Unknown(note)] else {
        fail("mixed batch confirmed a zero-version note")
      }
      assert_eq(book.0, "ABCD2345")
      assert_eq(version.0, 7L)
      assert_eq(note.index, 1)
      assert_eq(note.response_keys.map(k => k.0), ["EFGH2345"])
      assert_eq(tokens.length(), 1)
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        bibliography_fixture_schema(conn)
      } else {
        conn.send_response(404, "Missing", extra_headers={
          "Zotero-Server-ID": "writer",
        })
      }
    },
  )
}
