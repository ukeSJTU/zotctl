///|
async fn with_update_preview(
  data : Json,
  run : async (@zotctl.Client, Array[String]) -> Unit,
  group~ : Bool = false,
) -> Unit {
  let (path, library) : (String, Json) = if group {
    ("groups/7", { "type": "group", "id": 7 })
  } else {
    ("users/0", { "type": "user", "id": 13 })
  }
  create_service(
    _ => fail("preview wrote an item"),
    (client, paths, _, _) => run(client, paths),
    get=(req, conn) => {
      if req.path == "/api/schema" {
        conn.send_response(200, "Schema", extra_headers={
          "Zotero-Server-ID": "writer",
          "Zotero-Schema-Version": "44",
        })
        let schema =
          #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"},{"field":"accessDate"}],"creatorTypes":[{"creatorType":"author"}]},{"itemType":"book","fields":[{"field":"title"},{"field":"ISBN"}],"creatorTypes":[]},{"itemType":"case","fields":[{"field":"caseName","baseField":"title"}],"creatorTypes":[{"creatorType":"author"}]}]}
        conn.text.write(schema)
      } else {
        assert_eq(req.path, "/api/\{path}/items/ABCD2345")
        conn.send_response(200, "Item", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "7",
        })
        conn.text.write(
          bibliography_fixture_record("ABCD2345", data, library~).stringify(),
        )
      }
    },
  )
}

///|
async test "Items::preview_update normalizes a case title in the selected group" {
  with_update_preview(
    { "itemType": "case", "caseName": "Old title" },
    group=true,
    (client, _) => {
      let group = @zotctl.GroupId::parse("7")
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"  Case\\r\\nName  \"}")
      let plan = client.group_library(group).items().preview_update(key, patch)
      assert_eq(plan.entries[0].changes, {
        "caseName": { "before": "Old title", "after": "Case Name" },
      })
    },
  )
}

///|
async test "Items::preview_update_many keeps the first input position of repeated keys" {
  with_update_preview({ "itemType": "journalArticle", "title": "Old title" }, (
    client,
    _,
  ) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    let patch = @zotctl.ItemPatch::parse("{\"title\":\"Revision\"}")
    let plan = client
      .personal_library()
      .items()
      .preview_update_many([key, key, key], patch)
    assert_eq(plan.entries.length(), 1)
    assert_eq(plan.entries[0].index, 0)
  })
}

///|
async test "Items::preview_update blocks a changed item whose Extra could migrate" {
  with_update_preview(
    { "itemType": "journalArticle", "title": "Original", "extra": "Type: book" },
    (client, paths) => {
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"Revision\"}")
      let plan = client
        .personal_library()
        .items()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
      guard plan.entries[0].failure is Some(failure) else {
        fail("unsafe Extra was not blocked")
      }
      assert_true(failure.reason is InputError)
      assert_false(paths.contains("/api/local/authorize"))
    },
  )
}

///|
async test "Items::preview_update blocks a title write that would replay an invalid old creator role" {
  with_update_preview(
    {
      "itemType": "journalArticle",
      "title": "Original",
      "extra": "",
      "creators": [{ "creatorType": "retiredRole", "lastName": "Writer" }],
    },
    (client, paths) => {
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"Revision\"}")
      let plan = client
        .personal_library()
        .items()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
      assert_false(paths.contains("/api/local/authorize"))
    },
  )
}

///|
async test "Items::preview_update refuses a title write when a known retained field would be discarded" {
  with_update_preview(
    {
      "itemType": "journalArticle",
      "title": "Original",
      "accessDate": "not a date",
    },
    (client, _) => {
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"Revision\"}")
      let plan = client
        .personal_library()
        .items()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
    },
  )
}

///|
async test "Items::preview_update reports an unsupported schema type as an update diagnostic for the original key" {
  with_update_preview({ "itemType": "dataset", "title": "Old" }, (client, _) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    let plan = client
      .personal_library()
      .items()
      .preview_update(key, @zotctl.ItemPatch::parse("{\"title\":\"New\"}"))
    guard plan.entries[0].failure is Some(f) else {
      fail("schema type was not blocked")
    }
    assert_true(f.reason is InputError)
    assert_eq(f.operation, "items.update.itemType")
    assert_eq(f.item_key.map(k => k.0), Some("ABCD2345"))
  })
}

///|
async test "Items::preview_update refuses to replay an ISBN whose Zotero formatting is unproven" {
  with_update_preview(
    { "itemType": "book", "title": "Old", "ISBN": "9780306406157" },
    (client, requests) => {
      let items = client.personal_library().items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"New\"}")
      let report = items
        .preview_update(key, patch)
        .operation()
        .submit(authorize=() => client.authorize("Fixture"))
      assert_true(
        report.entries[0].outcome is Rejected({ reason: InputError, .. }),
      )
      assert_false(report.dispatched)
      assert_false(requests.contains("/api/local/authorize"))
    },
  )
}

///|
async test "Items::preview_update blocks a write when replay would collapse duplicate retained collections" {
  with_update_preview(
    {
      "itemType": "journalArticle",
      "title": "Old",
      "collections": ["EFGH2345", "EFGH2345"],
    },
    (client, requests) => {
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"New\"}")
      let plan = client
        .personal_library()
        .items()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
      assert_false(requests.contains("/api/local/authorize"))
    },
  )
}

///|
async test "Items::preview_update clears creators with an empty ordered array" {
  let old : Json = [{ "creatorType": "author", "lastName": "One" }]
  with_update_preview({ "itemType": "journalArticle", "creators": old }, (
    client,
    _,
  ) => {
    let patch = @zotctl.ItemPatch::parse("{\"creators\":null}")
    let plan = client
      .personal_library()
      .items()
      .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
    assert_eq(plan.entries[0].changes, {
      "creators": { "before": old, "after": [] },
    })
  })
}

///|
async test "Items::preview_update sets a normalized ordered creator replacement" {
  with_update_preview({ "itemType": "journalArticle" }, (client, _) => {
    let input =
      #|{"creators":[{"creatorType":"author","lastName":"  Person  "},{"creatorType":"author","name":" Team "}]}
    let patch = @zotctl.ItemPatch::parse(input)
    let plan = client
      .personal_library()
      .items()
      .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
    assert_eq(plan.entries[0].changes, {
      "creators": {
        "before": null,
        "after": [
          { "creatorType": "author", "lastName": "Person" },
          { "creatorType": "author", "name": "Team" },
        ],
      },
    })
  })
}

///|
async test "Items::preview_update treats normalized title, access date and default creator firstName as unchanged" {
  let original : Json = {
    "itemType": "journalArticle",
    "title": "  Before\r\nAfter ",
    "accessDate": "2024-02-29T00:00:00Z",
    "creators": [
      { "creatorType": "author", "firstName": "", "lastName": "Doe" },
    ],
  }
  let input =
    #|{"title":"Before After","accessDate":"2024-02-29","creators":[{"creatorType":"author","lastName":"Doe"}]}
  with_update_preview(original, (client, _) => {
    let plan = client
      .personal_library()
      .items()
      .preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.ItemPatch::parse(input),
      )
    assert_eq(plan.entries[0].changes, {})
    assert_true(plan.entries[0].failure is None)
  })
}

///|
async test "Items::preview_update rejects colliding canonical and base field names" {
  with_update_preview(
    { "itemType": "case", "caseName": "Old title" },
    group=true,
    (client, _) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let patch = @zotctl.ItemPatch::parse(
        "{\"title\":\"New\",\"caseName\":null}",
      )
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .preview_update(key, patch)
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
    },
  )
}

///|
async test "ItemUpdateOperation posts only key, positive object version and changed fields to the fixed personal route" {
  let posts = Ref(0)
  let original : Json = {
    "itemType": "journalArticle",
    "title": "Original",
    "DOI": "10/test",
  }
  let updated : Json = {
    "itemType": "journalArticle",
    "title": "Original",
    "DOI": "",
  }
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => {
          conn.send_response(200, "Schema", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Zotero-Schema-Version": "44",
          })
          let schema =
            #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"}],"creatorTypes":[{"creatorType":"author"}]}]}
          conn.text.write(schema)
        }
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/13/items/ABCD2345") => {
          conn.send_response(200, "Item", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Last-Modified-Version": "7",
          })
          conn.text.write(
            bibliography_fixture_record("ABCD2345", original).stringify(),
          )
        }
        (Post, "/api/users/13/items") => {
          posts.val += 1
          assert_eq(@json.parse(@utf8.decode(body)), [
            { "key": "ABCD2345", "version": 7, "DOI": "" },
          ])
          assert_eq(req.headers.get("Zotero-API-Key"), Some("Secret1234"))
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), None)
          conn.send_response(200, "Receipt", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Last-Modified-Version": "9",
          })
          let receipt : Json = {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 8,
                "library": { "type": "user", "id": 13 },
                "data": updated,
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let patch = @zotctl.ItemPatch::parse(
        "{\"DOI\":null,\"title\":\"Original\"}",
      )
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = client.personal_library().items().preview_update(key, patch)
      let grant = client.authorize("SDK fixture")
      let report = plan.operation().submit(grant~)
      guard report.entries[0].outcome is Updated(version) else {
        fail("write not confirmed")
      }
      assert_eq(version.0, 8L)
      assert_eq(posts.val, 1)
    },
  )
}

///|
async fn update_schema_fixture(conn : @http.ServerConnection) -> Unit {
  conn.send_response(200, "Schema", extra_headers={
    "Zotero-Server-ID": "update-fixture",
    "Zotero-Schema-Version": "44",
  })
  let schema =
    #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"}],"creatorTypes":[{"creatorType":"author"}]}]}
  conn.text.write(schema)
}

///|
async test "ItemUpdateOperation rechecks an all-skipped preview without obtaining a grant and reports concurrent change" {
  let current = Ref("Original")
  let version = Ref(7L)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": Json::string(current.val) },
            version=version.val,
            instance=Some("update-fixture"),
          )
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"Original\"}")
      let plan = client
        .personal_library()
        .items()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), patch)
      assert_eq(plan.entries[0].changes, {})
      current.val = "Concurrent"
      version.val = 8L
      let report = plan.operation().submit()
      assert_true(report.entries[0].outcome is Conflict(_))
      guard report.entries[0].check is Current(observed, false, true) else {
        fail("missing observed same-library conflict evidence")
      }
      assert_eq(observed.0, 8L)
      assert_false(requests.iter().any(r => r.meth is Post))
    },
  )
}

///|
async fn update_receipt_fixture(
  conn : @http.ServerConnection,
  body : Json,
) -> Unit {
  conn.send_response(200, "Receipt", extra_headers={
    "Zotero-Server-ID": "update-fixture",
    "Last-Modified-Version": "9",
  })
  conn.text.write(body.stringify())
}

///|
async test "ItemUpdateOperation checks skipped identities after authorization but before any mixed-batch POST" {
  let authorized = Ref(false)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          let skip = key == "ABCD2345"
          let id = if skip && authorized.val { 78 } else { 77 }
          let data : Json = {
            "itemType": "journalArticle",
            "title": if skip {
              "New"
            } else {
              "Old"
            },
          }
          note_detail(
            conn,
            data,
            key~,
            library={ "type": "user", "id": Json::number(id.to_double()) },
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") =>
          conn.send_response(500, "Unexpected write", extra_headers={
            "Zotero-Server-ID": "update-fixture",
          })
        _ => fail("unexpected request")
      }
    },
    (client, requests, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let op = plan.operation()
      let result = Ok(
        op.submit(authorize=() => {
          let grant = client.authorize("Fixture")
          authorized.val = true
          grant
        }),
      ) catch {
        e => Err(e)
      }
      assert_true(
        result is Err(@zotctl.ClientError({ reason: LibraryMismatch, .. })),
      )
      assert_false(op.report().dispatched)
      assert_false(
        requests
        .iter()
        .any(req => req.meth is Post && req.path != "/api/local/authorize"),
      )
    },
  )
}

///|
async test "ItemUpdateOperation keeps an independent group success when a strictly versioned target is deleted during POST" {
  let library : Json = { "type": "group", "id": 7 }
  let posts = Ref(0)
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/groups/7/items/ABCD2345")
        | (Get, "/api/groups/7/items/EFGH2345") => {
          let key = if req.path.has_suffix("ABCD2345") {
            "ABCD2345"
          } else {
            "EFGH2345"
          }
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Original" },
            key~,
            library~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/groups/7/items") => {
          posts.val += 1
          assert_eq(@json.parse(@utf8.decode(body)), [
            { "key": "ABCD2345", "version": 7, "title": "New" },
            { "key": "EFGH2345", "version": 7, "title": "New" },
          ])
          update_receipt_fixture(conn, {
            "successful": {
              "1": {
                "key": "EFGH2345",
                "library": library,
                "version": 8,
                "data": { "itemType": "journalArticle", "title": "New" },
              },
            },
            "success": { "1": "EFGH2345" },
            "unchanged": {},
            "failed": {
              "0": {
                "key": "ABCD2345",
                "code": 404,
                "message": "SENSITIVE BODY",
              },
            },
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let first = @zotctl.ItemKey::parse("ABCD2345")
      let other = @zotctl.ItemKey::parse("EFGH2345")
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let plan = items.preview_update_many(
        [first, first, other],
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
      let grant = client.authorize("SDK fixture")
      let report = plan.operation().submit(grant~)
      assert_true(
        report.entries[0].outcome is Missing({ reason: NotFound, .. }),
      )
      assert_true(report.entries[1].outcome is Updated(_))
      assert_eq(report.entries.map(row => row.index), [0, 2])
      assert_eq(posts.val, 1)
    },
  )
}

///|
async test "Items::preview_update_many isolates a malformed bibliography whose individual identity is proven" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": 12 },
            instance=Some("update-fixture"),
          )
        (Get, "/api/users/0/items/EFGH2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key="EFGH2345",
            instance=Some("update-fixture"),
          )
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
      assert_true(plan.entries[1].failure is None)
    },
  )
}

///|
async test "Items::preview_update_many rejects a mixed actual personal account selection without writes" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            instance=Some("update-fixture"),
          )
        (Get, "/api/users/0/items/EFGH2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key="EFGH2345",
            library={ "type": "user", "id": 78 },
            instance=Some("update-fixture"),
          )
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let result = Ok(
        client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        ),
      ) catch {
        e => Err(e)
      }
      assert_true(
        result is Err(@zotctl.ClientError({ reason: LibraryMismatch, .. })),
      )
      assert_false(requests.iter().any(req => req.meth is Post))
    },
  )
}

///|
async test "Items::preview_update_many blocks a versionless item while keeping a separate valid target" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345") => {
          conn.send_response(200, "Item", extra_headers={
            "Zotero-Server-ID": "update-fixture",
          })
          conn.write(
            b"{\"key\":\"ABCD2345\",\"library\":{\"type\":\"user\",\"id\":77},\"data\":{\"itemType\":\"journalArticle\",\"title\":\"Old\"}}",
          )
        }
        (Get, "/api/users/0/items/EFGH2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key="EFGH2345",
            instance=Some("update-fixture"),
          )
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      assert_true(plan.entries[0].failure is Some({ reason: InputError, .. }))
      assert_true(plan.entries[1].failure is None)
      assert_eq(plan.entries[1].changes, {
        "title": { "before": "Old", "after": "New" },
      })
    },
  )
}

///|
async test "ItemUpdateOperation does not dispatch a target that disappears before final preflight" {
  let removed = Ref(false)
  let posts = Ref(0)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          if removed.val {
            conn.send_response(404, "Not Found", extra_headers={
              "Zotero-Server-ID": "update-fixture",
            })
          } else {
            note_detail(
              conn,
              { "itemType": "journalArticle", "title": "Old" },
              instance=Some("update-fixture"),
            )
          }
        (Post, _) => posts.val += 1
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let grant = client.authorize("SDK fixture")
      removed.val = true
      let report = plan.operation().submit(grant~)
      assert_true(report.entries[0].outcome is Missing(_))
      assert_eq(posts.val, 0)
    },
  )
}

///|
async test "ItemUpdateOperation does not request authorization for a target already missing at execution entry" {
  let removed = Ref(false)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          if removed.val {
            conn.send_response(404, "Not Found", extra_headers={
              "Zotero-Server-ID": "update-fixture",
            })
          } else {
            note_detail(
              conn,
              { "itemType": "journalArticle", "title": "Old" },
              instance=Some("update-fixture"),
            )
          }
        _ => fail("unexpected write: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      removed.val = true
      let report = plan
        .operation()
        .submit(authorize=() => client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Missing(_))
      assert_false(requests.iter().any(r => r.meth is Post))
    },
  )
}

///|
async test "ItemUpdateOperation requests one fresh single-use grant per ordered physical batch of at most 50" {
  let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".to_array()
  let keys = Array::makei(51, i => {
    "ITEMAA\{alphabet[i / alphabet.length()]}\{alphabet[i % alphabet.length()]}"
  })
  let dispatched : Array[String] = []
  let counts : Array[Int32] = []
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          guard @json.parse(@utf8.decode(body)) is Array(rows) else {
            fail("expected array")
          }
          counts.push(rows.length())
          let successful : Map[String, Json] = Map([])
          let success : Map[String, Json] = Map([])
          for index, row in rows {
            guard row
              is { "key": String(key), "version": 7, "title": "New", .. } else {
              fail("unexpected payload")
            }
            dispatched.push(key)
            successful[index.to_string()] = {
              "key": key,
              "version": 8,
              "library": { "type": "user", "id": 77 },
              "data": { "itemType": "journalArticle", "title": "New" },
            }
            success[index.to_string()] = Json::string(key)
          }
          update_receipt_fixture(conn, {
            "successful": Json::object(successful),
            "success": Json::object(success),
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys.map(@zotctl.ItemKey::parse),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan
        .operation()
        .submit(authorize=() => client.authorize("SDK fixture"))
      assert_eq(counts, [50, 1])
      assert_eq(dispatched, keys)
      for row in report.entries {
        match row.outcome {
          Updated(_) => ()
          Unknown(f) => fail("\{row.index}: \{Repr(f)}")
          _ => fail("unconfirmed row \{row.index}")
        }
      }
      assert_eq(
        requests.iter().filter(r => r.path == "/api/local/authorize").count(),
        2,
      )
    },
  )
}

///|
async test "ItemUpdateOperation rechecks the original skip after the second grant without losing confirmed results" {
  for
    scenario in [
      "changed", "missing", "foreign", "pending-before-grant", "pending-after-grant",
    ] {
    let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".to_array()
    let keys = Array::makei(51, i => {
      @zotctl.ItemKey::parse(
        "ITEMAA\{alphabet[i / alphabet.length()]}\{alphabet[i % alphabet.length()]}",
      )
    })
    keys.push(@zotctl.ItemKey::parse("SKIP2345"))
    let grants = Ref(0)
    let posts = Ref(0)
    with_note_update_service(
      (req, body, conn) => {
        match (req.meth, req.path) {
          (Get, "/api/schema") => update_schema_fixture(conn)
          (Get, path) if path.has_prefix("/api/users/0/items/") ||
            path.has_prefix("/api/users/77/items/") => {
            let key = path[path.length() - 8:].to_owned()
            let skip = key == "SKIP2345"
            let affected = skip && grants.val == 2
            if affected && scenario == "missing" {
              conn.send_response(404, "Missing", extra_headers={
                "Zotero-Server-ID": "update-fixture",
              })
            } else {
              let title = if !skip {
                "Old"
              } else if affected && scenario == "changed" {
                "Concurrent"
              } else {
                "New"
              }
              let pending_mismatch = key == keys[50].0 &&
                posts.val == 1 &&
                (
                  scenario == "pending-before-grant" ||
                  (scenario == "pending-after-grant" && grants.val == 2)
                )
              let id = if (affected && scenario == "foreign") ||
                pending_mismatch {
                78
              } else {
                77
              }
              note_detail(
                conn,
                { "itemType": "journalArticle", "title": Json::string(title) },
                key~,
                version=if affected && scenario == "changed" { 8L } else { 7L },
                library={ "type": "user", "id": Json::number(id.to_double()) },
                instance=Some("update-fixture"),
              )
            }
          }
          (Post, "/api/users/77/items") => {
            posts.val += 1
            guard @json.parse(@utf8.decode(body)) is Array(rows) else {
              fail("missing batch")
            }
            assert_eq(rows.length(), if posts.val == 1 { 50 } else { 1 })
            let successful : Map[String, Json] = Map([])
            let success : Map[String, Json] = Map([])
            for index, row in rows {
              guard row is { "key": String(key), .. } && key != "SKIP2345" else {
                fail("wrong write target")
              }
              successful[index.to_string()] = {
                "key": key,
                "version": 8,
                "library": { "type": "user", "id": 77 },
                "data": { "itemType": "journalArticle", "title": "New" },
              }
              success[index.to_string()] = Json::string(key)
            }
            update_receipt_fixture(conn, {
              "successful": Json::object(successful),
              "success": Json::object(success),
              "unchanged": {},
              "failed": {},
            })
          }
          _ => fail("unexpected request")
        }
      },
      (client, _, _) => {
        let op = client
          .personal_library()
          .items()
          .preview_update_many(
            keys,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          )
          .operation()
        let result = Ok(
          op.submit(authorize=() => {
            let grant = client.authorize("Fixture")
            grants.val += 1
            grant
          }),
        ) catch {
          e => Err(e)
        }
        let rows = op.report().entries
        for index in 0..<50 {
          assert_true(rows[index].outcome is Updated(_))
        }
        assert_eq(
          grants.val,
          if scenario == "pending-before-grant" {
            1
          } else {
            2
          },
        )
        if scenario == "foreign" || scenario.has_prefix("pending-") {
          assert_true(
            result is Err(@zotctl.ClientError({ reason: LibraryMismatch, .. })),
          )
          assert_true(rows[50].outcome is NotAttempted)
          assert_true(rows[51].outcome is NotAttempted, msg=scenario)
          assert_true(rows[51].check is NotChecked, msg=scenario)
          assert_eq(posts.val, 1)
        } else {
          assert_true(result is Ok(_))
          assert_true(rows[50].outcome is Updated(_))
          assert_true(
            if scenario == "changed" {
              rows[51].outcome is Conflict(_)
            } else {
              rows[51].outcome is Missing(_)
            },
            msg=scenario,
          )
          assert_eq(posts.val, 2)
        }
      },
    )
  }
}

///|
async test "ItemUpdateOperation refuses a later receipt with an anchored library version that regresses" {
  let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".to_array()
  let keys = Array::makei(51, i => {
    @zotctl.ItemKey::parse(
      "ITEMAA\{alphabet[i / alphabet.length()]}\{alphabet[i % alphabet.length()]}",
    )
  })
  let posts = Ref(0)
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          posts.val += 1
          guard @json.parse(@utf8.decode(body)) is Array(rows) else {
            fail("missing batch")
          }
          let successful : Map[String, Json] = Map([])
          let success : Map[String, Json] = Map([])
          for index, row in rows {
            guard row is { "key": String(key), .. } else { fail("missing key") }
            successful[index.to_string()] = {
              "key": key,
              "version": 8,
              "library": { "type": "user", "id": 77 },
              "data": { "itemType": "journalArticle", "title": "New" },
            }
            success[index.to_string()] = Json::string(key)
          }
          conn.send_response(200, "Receipt", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Last-Modified-Version": if posts.val == 1 {
              "20"
            } else {
              "9"
            },
          })
          let receipt : Json = {
            "successful": Json::object(successful),
            "success": Json::object(success),
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected request")
      }
    },
    (client, _, _) => {
      let op = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
        .operation()
      let result = Ok(op.submit(authorize=() => client.authorize("Fixture"))) catch {
        e => Err(e)
      }
      assert_true(
        result is Err(@zotctl.ClientError({ reason: InvalidResponse, .. })),
      )
      let report = op.report()
      assert_true(report.entries[0].outcome is Updated(_))
      assert_true(report.entries[49].outcome is Updated(_))
      assert_true(
        report.entries[50].outcome is Unknown({ reason: InvalidResponse, .. }),
      )
      assert_eq(posts.val, 2)
    },
  )
}

///|
async test "ItemUpdateOperation stops later batches after the service refuses the first batch grant" {
  let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".to_array()
  let keys = Array::makei(51, i => {
    @zotctl.ItemKey::parse(
      "ITEMAA\{alphabet[i / alphabet.length()]}\{alphabet[i % alphabet.length()]}",
    )
  })
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") =>
          conn.send_response(403, "Forbidden", extra_headers={
            "Zotero-Server-ID": "update-fixture",
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let operation = plan.operation()
      let result = Ok(
        operation.submit(authorize=() => client.authorize("SDK fixture")),
      ) catch {
        e => Err(e)
      }
      assert_true(result is Err(@zotctl.ClientError({ reason: ReadOnly, .. })))
      let rows = operation.report().entries
      assert_true(rows[0].outcome is Rejected({ reason: ReadOnly, .. }))
      assert_true(rows[50].outcome is NotAttempted)
      assert_eq(requests.iter().filter(r => r.meth is Post).count(), 2)
    },
  )
}

///|
async test "ItemUpdateOperation preserves unknown rows and does not start later batches after a global service failure" {
  let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".to_array()
  let keys = Array::makei(51, i => {
    @zotctl.ItemKey::parse(
      "ITEMAA\{alphabet[i / alphabet.length()]}\{alphabet[i % alphabet.length()]}",
    )
  })
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") =>
          conn.send_response(503, "Fixture failure", extra_headers={
            "Zotero-Server-ID": "update-fixture",
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let operation = plan.operation()
      let result = Ok(
        operation.submit(authorize=() => client.authorize("SDK fixture")),
      ) catch {
        e => Err(e)
      }
      assert_true(
        result
        is Err(
          @zotctl.ClientError({ reason: HttpError, http_status: Some(503), .. }),
        ),
      )
      let rows = operation.report().entries
      assert_true(rows[0].outcome is Unknown({ http_status: Some(503), .. }))
      assert_true(rows[0].check is Current(_, false, true))
      assert_true(rows[50].outcome is NotAttempted)
      assert_eq(requests.iter().filter(r => r.meth is Post).count(), 2)
    },
  )
}

///|
async test "ItemUpdateOperation rechecks the trusted schema before POST and rejects an invalidated creator role" {
  let version = Ref("44")
  let posts = Ref(0)
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        match (req.meth, req.path) {
          (Get, "/api/") =>
            conn.send_response(200, "Root", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": version.val,
              "Zotero-Server-ID": "update-schema-live",
            })
          (Get, "/api/schema") => {
            let role = if version.val == "44" { "author" } else { "editor" }
            conn.send_response(200, "Schema", extra_headers={
              "Zotero-Schema-Version": version.val,
              "Zotero-Server-ID": "update-schema-live",
            })
            let body =
              $|{"version":\{version.val},"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"}],"creatorTypes":[{"creatorType":"\{role}"}]}]}
            conn.text.write(body)
          }
          (Get, "/api/users/0/items/ABCD2345")
          | (Get, "/api/users/77/items/ABCD2345") =>
            note_detail(
              conn,
              {
                "itemType": "journalArticle",
                "title": "Old",
                "creators": [{ "creatorType": "author", "lastName": "Writer" }],
              },
              instance=Some("update-schema-live"),
            )
          (Post, "/api/local/authorize") => {
            ignore(conn.read_all())
            conn.send_response(200, "Grant", extra_headers={
              "Zotero-Server-ID": "update-schema-live",
            })
            conn.write(b"{\"key\":\"SyntheticGrant\",\"remember\":false}")
          }
          (Post, "/api/users/77/items") => {
            posts.val += 1
            ignore(conn.read_all())
            conn.send_response(403, "Should not write")
          }
          _ => fail("unexpected live-schema request: \{req.path}")
        }
        conn.end_response()
      })
    })
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
    )
    let plan = client
      .personal_library()
      .items()
      .preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
    assert_true(plan.entries[0].failure is None)
    let grant = client.authorize("SDK fixture")
    version.val = "45"
    let report = plan.operation().submit(grant~)
    assert_true(
      report.entries[0].outcome is Rejected({ reason: InputError, .. }),
    )
    assert_eq(posts.val, 0)
  })
}

///|
async test "ItemUpdateOperation cannot confirm a receipt that drops an unmodified extension field" {
  let old : Json = {
    "itemType": "journalArticle",
    "title": "Old",
    "extensionMarker": { "x": ["keep"] },
  }
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          note_detail(conn, old, instance=Some("update-fixture"))
        (Post, "/api/users/77/items") =>
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": { "type": "user", "id": 77 },
                "version": 8,
                "data": { "itemType": "journalArticle", "title": "New" },
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let items = client.personal_library().items()
      let plan = items.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
      let grant = client.authorize("SDK fixture")
      let report = plan.operation().submit(grant~)
      assert_true(
        report.entries[0].outcome is Unknown({ reason: InvalidResponse, .. }),
      )
    },
  )
}

///|
async test "ItemUpdateOperation revalidates original item data without treating route-specific wrapper links as a conflict" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") => {
          conn.send_response(200, "Item", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Last-Modified-Version": "7",
          })
          let raw : Json = {
            "key": "ABCD2345",
            "library": { "type": "user", "id": 77 },
            "version": 7,
            "data": { "itemType": "journalArticle", "title": "Old" },
            "links": { "self": { "href": req.path } },
          }
          conn.text.write(raw.stringify())
        }
        (Post, "/api/users/77/items") =>
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": { "type": "user", "id": 77 },
                "version": 8,
                "data": { "itemType": "journalArticle", "title": "New" },
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan
        .operation()
        .submit(grant=client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation compares retained accessDate using the same UTC-midnight rule as explicit intent" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => {
          conn.send_response(200, "Schema", extra_headers={
            "Zotero-Server-ID": "update-fixture",
            "Zotero-Schema-Version": "44",
          })
          conn.write(
            b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"journalArticle\",\"fields\":[{\"field\":\"title\"},{\"field\":\"accessDate\"}],\"creatorTypes\":[]}]}",
          )
        }
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          note_detail(
            conn,
            {
              "itemType": "journalArticle",
              "title": "Old",
              "accessDate": "2024-02-29",
            },
            instance=Some("update-fixture"),
          )
        (Post, "/api/users/77/items") =>
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": { "type": "user", "id": 77 },
                "version": 8,
                "data": {
                  "itemType": "journalArticle",
                  "title": "New",
                  "accessDate": "2024-02-29T00:00:00Z",
                },
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan
        .operation()
        .submit(grant=client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation confirms a retained creator with the default firstName representation" {
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          note_detail(
            conn,
            {
              "itemType": "journalArticle",
              "title": "Old",
              "creators": [{ "creatorType": "author", "lastName": "Writer" }],
            },
            instance=Some("update-fixture"),
          )
        (Post, "/api/users/77/items") => {
          assert_eq(@json.parse(@utf8.decode(body)), [
            { "key": "ABCD2345", "version": 7, "title": "New" },
          ])
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": { "type": "user", "id": 77 },
                "version": 8,
                "data": {
                  "itemType": "journalArticle",
                  "title": "New",
                  "creators": [
                    {
                      "creatorType": "author",
                      "firstName": "",
                      "lastName": "Writer",
                    },
                  ],
                },
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan
        .operation()
        .submit(grant=client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation isolates mutable preview creator JSON from the submitted intent" {
  with_note_update_service(
    (req, body, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") =>
          note_detail(
            conn,
            { "itemType": "journalArticle" },
            instance=Some("update-fixture"),
          )
        (Post, "/api/users/77/items") => {
          let creators : Json = [{ "creatorType": "author", "name": "Team" }]
          assert_eq(@json.parse(@utf8.decode(body)), [
            { "key": "ABCD2345", "version": 7, "creators": creators },
          ])
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": { "type": "user", "id": 77 },
                "version": 8,
                "data": { "itemType": "journalArticle", "creators": creators },
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse(
            "{\"creators\":[{\"creatorType\":\"author\",\"name\":\"Team\"}]}",
          ),
        )
      guard plan.entries[0].changes
        is { "creators": { "after": Array([Object(creator)]), .. }, .. } else {
        fail("missing creator change")
      }
      creator["name"] = Json::string("Mutated")
      let report = plan
        .operation()
        .submit(grant=client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation ignores an out-of-range receipt claim without confirming its disputed key" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          let library : Json = { "type": "user", "id": 77 }
          let data : Json = { "itemType": "journalArticle", "title": "New" }
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "library": library,
                "version": 8,
                "data": data,
              },
              "1": {
                "key": "EFGH2345",
                "library": library,
                "version": 8,
                "data": data,
              },
            },
            "success": { "0": "ABCD2345", "1": "EFGH2345", "7": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan
        .operation()
        .submit(grant=client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[1].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation compares retained tags with multiplicity without discarding an independent success" {
  let left : Json = [{ "tag": "a" }, { "tag": "a" }, { "tag": "b" }]
  let right : Json = [{ "tag": "a" }, { "tag": "b" }, { "tag": "b" }]
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old", "tags": left },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          let library : Json = { "type": "user", "id": 77 }
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 8,
                "library": library,
                "data": {
                  "itemType": "journalArticle",
                  "title": "New",
                  "tags": right,
                },
              },
              "1": {
                "key": "EFGH2345",
                "version": 8,
                "library": library,
                "data": {
                  "itemType": "journalArticle",
                  "title": "New",
                  "tags": [
                    { "tag": "b", "type": 0 },
                    { "tag": "a" },
                    { "tag": "a" },
                  ],
                },
              },
            },
            "success": { "0": "ABCD2345", "1": "EFGH2345" },
            "failed": {},
            "unchanged": {},
          })
        }
        _ => fail("unexpected request")
      }
    },
    (client, _, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan.operation().submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[1].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation disputes both wrapper and data keys while preserving an independent receipt" {
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, path) if path.has_prefix("/api/users/0/items/") ||
          path.has_prefix("/api/users/77/items/") => {
          let key = path[path.length() - 8:].to_owned()
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            key~,
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          let library : Json = { "type": "user", "id": 77 }
          let data : Json = { "itemType": "journalArticle", "title": "New" }
          update_receipt_fixture(conn, {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 8,
                "library": library,
                "data": {
                  "itemType": "journalArticle",
                  "title": "New",
                  "key": "EFGH2345",
                },
              },
              "1": {
                "key": "EFGH2345",
                "version": 8,
                "library": library,
                "data": data,
              },
              "2": {
                "key": "JKLM2345",
                "version": 8,
                "library": library,
                "data": data,
              },
            },
            "success": { "0": "ABCD2345", "1": "EFGH2345", "2": "JKLM2345" },
            "failed": {},
            "unchanged": {},
          })
        }
        _ => fail("unexpected request")
      }
    },
    (client, _, _) => {
      let keys = ["ABCD2345", "EFGH2345", "JKLM2345"].map(
        @zotctl.ItemKey::parse,
      )
      let plan = client
        .personal_library()
        .items()
        .preview_update_many(
          keys,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let report = plan.operation().submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[1].outcome is Unknown(_))
      assert_true(report.entries[2].outcome is Updated(_))
    },
  )
}

///|
async test "ItemUpdateOperation records matching recovery evidence without upgrading a conflict or an uncertain 400" {
  for code in [412, 400] {
    let posted = Ref(false)
    with_note_update_service(
      (req, _, conn) => {
        match (req.meth, req.path) {
          (Get, "/api/schema") => update_schema_fixture(conn)
          (Get, "/api/users/0/items/ABCD2345")
          | (Get, "/api/users/77/items/ABCD2345") => {
            if posted.val {
              assert_eq(req.path, "/api/users/77/items/ABCD2345")
            }
            let version = if posted.val { 8L } else { 7L }
            let title = if posted.val { "New" } else { "Old" }
            note_detail(
              conn,
              { "itemType": "journalArticle", "title": Json::string(title) },
              version~,
              instance=Some("update-fixture"),
            )
          }
          (Post, "/api/users/77/items") => {
            assert_false(posted.val)
            posted.val = true
            update_receipt_fixture(conn, {
              "successful": {},
              "success": {},
              "unchanged": {},
              "failed": {
                "0": {
                  "key": "ABCD2345",
                  "code": Json::number(code.to_double()),
                  "message": "DO NOT REFLECT",
                },
              },
            })
          }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, _, _) => {
        let plan = client
          .personal_library()
          .items()
          .preview_update(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          )
        let report = plan
          .operation()
          .submit(grant=client.authorize("SDK fixture"))
        let row = report.entries[0]
        assert_true(
          if code == 412 {
            row.outcome is Conflict(_)
          } else {
            row.outcome is Unknown(_)
          },
        )
        guard row.check is Current(version, true, true) else {
          fail("expected matching, non-attributable evidence")
        }
        assert_eq(version.0, 8L)
      },
    )
  }
}

///|
async test "ItemUpdateOperation reports a cancelled dispatched request without starting recovery or replay" {
  let entered = @async.Semaphore(1, initial_value=0)
  let dispatched = Ref(false)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") => {
          assert_false(dispatched.val)
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Old" },
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          assert_false(dispatched.val)
          dispatched.val = true
          update_receipt_fixture(conn, {})
          conn.flush_partial_data()
          entered.release()
          @async.sleep(10000)
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .items()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let grant = client.authorize("SDK fixture")
      let operation = plan.operation()
      @async.with_timeout(2000, () => {
        @async.with_task_group(tasks => {
          let pending = tasks.spawn(() => operation.submit(grant~))
          entered.acquire()
          while !(operation.report().entries[0].outcome
                is Unknown({ http_status: Some(200), .. })) {
            @async.sleep(1)
          }
          pending.cancel()
          let result = Ok(pending.wait()) catch { e => Err(e) }
          assert_true(result is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      let report = operation.report()
      assert_true(report.dispatched)
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[0].check is NotChecked)
      assert_eq(requests.last().map(r => r.path), Some("/api/users/77/items"))
      let replay = Ok(operation.submit(grant~)) catch { e => Err(e) }
      assert_true(
        replay is Err(@zotctl.ClientError({ reason: InputError, .. })),
      )
    },
  )
}

///|
async test "ItemUpdateOperation leaves an NFC-normalized unchanged reply unknown after one read-only check" {
  let posts = Ref(0)
  let recovery_reads = Ref(0)
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/schema") => update_schema_fixture(conn)
        (Get, "/api/users/0/items/ABCD2345")
        | (Get, "/api/users/77/items/ABCD2345") => {
          if posts.val > 0 {
            assert_eq(req.path, "/api/users/77/items/ABCD2345")
            recovery_reads.val += 1
          }
          note_detail(
            conn,
            { "itemType": "journalArticle", "title": "Caf\u00e9" },
            instance=Some("update-fixture"),
          )
        }
        (Post, "/api/users/77/items") => {
          posts.val += 1
          update_receipt_fixture(conn, {
            "successful": {},
            "success": {},
            "unchanged": { "0": "ABCD2345" },
            "failed": {},
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"Cafe\u0301\"}")
      let plan = client.personal_library().items().preview_update(key, patch)
      let report = plan
        .operation()
        .submit(authorize=() => client.authorize("SDK fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      guard report.entries[0].check is Current(version, false, true) else {
        fail("missing fixed-route read-only intent evidence")
      }
      assert_eq(version.0, 7L)
      assert_eq(posts.val, 1)
      assert_eq(
        requests.iter().filter(r => r.path == "/api/local/authorize").count(),
        1,
      )
      assert_eq(recovery_reads.val, 1)
    },
  )
}

///|
async test "Items::preview_update previews clearing an existing DOI without authorization" {
  create_service(
    _ => fail("preview wrote an item"),
    (client, paths, _, _) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let patch = @zotctl.ItemPatch::parse("{\"doi\":null}")
      let preview = client.personal_library().items().preview_update(key, patch)
      assert_eq(preview.entries.length(), 1)
      let entry = preview.entries[0]
      assert_eq(entry.key.0, "ABCD2345")
      assert_eq(entry.changes, { "DOI": { "before": "10/test", "after": "" } })
      assert_false(paths.contains("/api/local/authorize"))
    },
    get=(req, conn) => {
      if req.path == "/api/schema" {
        conn.send_response(200, "Schema", extra_headers={
          "Zotero-Server-ID": "writer",
          "Zotero-Schema-Version": "44",
        })
        let schema =
          #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"}],"creatorTypes":[{"creatorType":"author"}]}]}
        conn.text.write(schema)
      } else {
        assert_eq(req.path, "/api/users/0/items/ABCD2345")
        conn.send_response(200, "Item", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "7",
        })
        conn.text.write(
          bibliography_fixture_record("ABCD2345", {
            "itemType": "journalArticle",
            "title": "A title",
            "DOI": "10/test",
          }).stringify(),
        )
      }
    },
  )
}
