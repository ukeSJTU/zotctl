///|
async test "CollectionMembershipPreview rechecks the trusted schema before POST and rejects an invalidated creator role" {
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
          (Get, "/api/users/0/collections/ABCD2345")
          | (Get, "/api/users/77/collections/ABCD2345") => {
            conn.send_response(200, "Collection", extra_headers={
              "Last-Modified-Version": "8",
              "Zotero-Server-ID": "update-schema-live",
            })
            conn.text.write(
              collection_row("ABCD2345", "Reading", id=77).stringify(),
            )
          }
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
                "collections": [],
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
            conn.send_response(403, "Should not write", extra_headers={
              "Zotero-Server-ID": "update-schema-live",
            })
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
      .collections()
      .add_items(Key(@zotctl.CollectionKey::parse("ABCD2345")), [
        @zotctl.ItemKey::parse("ABCD2345"),
      ])
    assert_true(plan.entries[0].failure is None)
    let op = plan.operation()
    ignore(
      op.submit(authorize=() => {
        let grant = client.authorize("SDK fixture")
        version.val = "45"
        grant
      }),
    ) catch {
      _ => ()
    }
    assert_eq(posts.val, 0)
    let report = op.report()
    assert_true(
      report.entries[0].outcome is Rejected({ reason: InputError, .. }),
    )
  })
}

///|
async fn membership_test_item(
  conn : @http.ServerConnection,
  key : String,
  fields : Json,
  kind~ : String = "user",
  id~ : Int32 = 47,
) -> Unit {
  let row : Json = {
    "key": key,
    "version": 8,
    "library": { "type": kind, "id": id },
    "data": fields,
  }
  send_collection_detail(conn, row)
}

///|
async fn check_membership_skip_identity(after_authorization : Bool) -> Unit {
  let drift = Ref(false)
  let callbacks = Ref(0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (
          Get,
          "/api/users/0/collections/ABCD2345"
          | "/api/users/47/collections/ABCD2345",
        ) => send_collection_detail(conn, collection_row("ABCD2345", "Reading"))
        (Get, "/api/users/47/items/NATE2345") =>
          membership_test_item(conn, "NATE2345", {
            "itemType": "note",
            "note": "Fixture",
            "collections": [],
          })
        (Get, "/api/users/47/items/NATE2346") =>
          membership_test_item(
            conn,
            "NATE2346",
            {
              "itemType": "note",
              "note": "Fixture",
              "collections": ["ABCD2345"],
            },
            id=if drift.val { 48 } else { 47 },
          )
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .collections()
        .add_items(Key(@zotctl.CollectionKey::parse("ABCD2345")), [
          @zotctl.ItemKey::parse("NATE2345"),
          @zotctl.ItemKey::parse("NATE2346"),
        ])
        .operation()
      drift.val = !after_authorization
      let f = expect_failure(() => {
        ignore(
          op.submit(authorize=() => {
            callbacks.val += 1
            let grant = client.authorize("Fixture")
            drift.val = true
            grant
          }),
        )
      })
      assert_true(f.reason is LibraryMismatch)
      assert_eq(callbacks.val, if after_authorization { 1 } else { 0 })
      assert_eq(
        requests
        .iter()
        .filter(req => req.meth is Post)
        .map(req => req.path)
        .to_array(),
        if after_authorization {
          ["/api/local/authorize"]
        } else {
          []
        },
      )
    },
  )
}

///|
async test "CollectionMembershipPreview checks skipped item identity before asking for authorization" {
  check_membership_skip_identity(false)
}

///|
async test "CollectionMembershipPreview checks skipped item identity again after authorization" {
  check_membership_skip_identity(true)
}

///|
async fn with_membership_attachment(
  title : String,
  run : async (@zotctl.Client, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections/ABCD2345") =>
          send_collection_detail(
            conn,
            collection_row("ABCD2345", "Reading", kind="group", id=7),
          )
        (Get, "/api/groups/7/items/FILE2345") =>
          membership_test_item(
            conn,
            "FILE2345",
            {
              "itemType": "attachment",
              "linkMode": "linked_url",
              "url": "https://example.invalid/",
              "title": title,
              "collections": [],
            },
            kind="group",
            id=7,
          )
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/groups/7/items") => {
          ignore(conn.read_all())
          conn.send_response(403, "unexpected write", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected fixture request")
      }
    },
    run,
  )
}

///|
async test "Collections::add_items rejects an attachment title Zotero would normalize" {
  with_membership_attachment("Cafe\u0301", (client, requests) => {
    let collections = client
      .group_library(@zotctl.GroupId::parse("7"))
      .collections()
    let preview = collections.add_items(
      Key(@zotctl.CollectionKey::parse("ABCD2345")),
      [@zotctl.ItemKey::parse("FILE2345")],
    )
    let op = preview.operation()
    ignore(op.submit(authorize=() => client.authorize("Fixture"))) catch {
      _ => ()
    }
    assert_false(requests.iter().any(req => req.meth is Post))
    assert_true(
      op.report().entries[0].outcome is Rejected({ reason: InputError, .. }),
    )
  })
}

///|
async test "Collections::add_items admits stable Chinese attachment titles" {
  with_membership_attachment("中文论文", (client, requests) => {
    let collections = client
      .group_library(@zotctl.GroupId::parse("7"))
      .collections()
    let preview = collections.add_items(
      Key(@zotctl.CollectionKey::parse("ABCD2345")),
      [@zotctl.ItemKey::parse("FILE2345")],
    )
    assert_true(preview.entries[0].failure is None)
    assert_false(requests.iter().any(req => req.meth is Post))
  })
}

///|
async fn assert_membership_note_rejected(fields : Json) -> Unit {
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections/ABCD2345") =>
          send_collection_detail(
            conn,
            collection_row("ABCD2345", "Reading", kind="group", id=7),
          )
        (Get, "/api/groups/7/items/NATE2345") =>
          membership_test_item(conn, "NATE2345", fields, kind="group", id=7)
        _ => fail("ineligible row caused an unexpected request")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let report = collections
        .add_items(Key(@zotctl.CollectionKey::parse("ABCD2345")), [
          @zotctl.ItemKey::parse("NATE2345"),
        ])
        .operation()
        .submit(authorize=() => client.authorize("Fixture"))
      assert_true(
        report.entries[0].outcome is Rejected({ reason: InputError, .. }),
      )
      assert_false(report.dispatched)
      assert_false(requests.iter().any(req => req.meth is Post))
    },
  )
}

///|
async test "Collections::add_items does not dispatch for a child item or update its parent" {
  assert_membership_note_rejected({
    "itemType": "note",
    "note": "Fixture",
    "parentItem": "NATE2346",
    "collections": [],
  })
}

///|
async test "Collections::add_items does not dispatch for a trashed item" {
  assert_membership_note_rejected({
    "itemType": "note",
    "note": "Fixture",
    "deleted": true,
    "collections": [],
  })
}

///|
async test "CollectionMembershipPreview aborts when a path ancestor changes during authorization" {
  let ancestor = collection_row("AAAA2345", "Parent", kind="group", id=7)
  let moved = collection_row(
    "AAAA2345",
    "Renamed",
    kind="group",
    id=7,
    version=9,
  )
  let leaf = collection_row(
    "ABCD2345",
    "Child",
    parent="AAAA2345",
    kind="group",
    id=7,
  )
  let prompted = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [
            if prompted.val {
              moved
            } else {
              ancestor
            },
            leaf,
          ])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_collection_detail(conn, ancestor)
        (Get, "/api/groups/7/collections/ABCD2345") =>
          send_collection_detail(conn, leaf)
        (Get, "/api/groups/7/items/NATE2345") =>
          membership_test_item(
            conn,
            "NATE2345",
            { "itemType": "note", "note": "Fixture", "collections": [] },
            kind="group",
            id=7,
          )
        (Post, "/api/local/authorize") => {
          prompted.val = true
          send_collection_write_grant(conn)
        }
        _ => fail("path drift caused an unexpected request")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .add_items(Path(["Parent", "Child"]), [
          @zotctl.ItemKey::parse("NATE2345"),
        ])
        .operation()
      let failure = expect_failure(() => {
        ignore(op.submit(authorize=() => client.authorize("Fixture")))
      })
      assert_true(failure.reason is VersionConflict)
      assert_true(prompted.val)
      assert_false(op.report().dispatched)
      assert_eq(
        requests
        .iter()
        .filter(req => req.meth is Post)
        .map(req => req.path)
        .to_array(),
        ["/api/local/authorize"],
      )
    },
  )
}

///|
fn membership_matrix_note(
  key : String,
  kind : String,
  id : Int32,
  version : Int32,
  memberships : Array[String],
) -> Json {
  {
    "key": key,
    "version": version,
    "library": { "type": kind, "id": id },
    "data": {
      "itemType": "note",
      "note": "<p>Fixture body</p>",
      "collections": memberships,
    },
  }
}

///|
async fn check_membership_sdk_round_trip(group : Bool) -> Unit {
  let (root, bound, kind, id) = if group {
    ("/api/groups/7", "/api/groups/7", "group", 7)
  } else {
    ("/api/users/0", "/api/users/47", "user", 47)
  }
  let writes = Ref(0)
  let before = ["AAAA2345", "BBBB2345"]
  let added = ["AAAA2345", "BBBB2345", "ABCD2345"]
  let collection = collection_row("ABCD2345", "Parent", kind~, id~)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, path) if path == root + "/collections/ABCD2345" ||
          path == bound + "/collections/ABCD2345" =>
          send_collection_detail(conn, collection)
        (Get, path) if path == root + "/items/NATE2345" ||
          path == bound + "/items/NATE2345" => {
          assert_true(req.headers.get("Zotero-API-Key") is None)
          let version = 8 + writes.val
          let members = if writes.val == 1 { added } else { before }
          send_collection_detail(
            conn,
            membership_matrix_note("NATE2345", kind, id, version, members),
            version=version.to_string(),
          )
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, path) if path == bound + "/items" => {
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureCollectionGrant123"),
          )
          assert_true(req.headers.get("Zotero-Write-Token") is None)
          let members = if writes.val == 0 { added } else { before }
          let version = 8 + writes.val
          let body : Json = [
            { "key": "NATE2345", "version": version, "collections": members },
          ]
          assert_eq(@json.parse(conn.text.read_all()), body)
          writes.val += 1
          let row = membership_matrix_note(
            "NATE2345",
            kind,
            id,
            version + 1,
            members,
          )
          conn.send_response(200, "Saved", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": (version + 1).to_string(),
          })
          let receipt : Json = {
            "successful": { "0": row },
            "success": { "0": "NATE2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected membership round-trip request: \{req.path}")
      }
    },
    (client, requests) => {
      let library = if group {
        client.group_library(@zotctl.GroupId::parse("7"))
      } else {
        client.personal_library()
      }
      let collections = library.collections()
      let key = @zotctl.ItemKey::parse("NATE2345")
      let selector : @zotctl.CollectionSelector = Key(
        @zotctl.CollectionKey::parse("ABCD2345"),
      )
      let add = collections
        .add_items(selector, [key])
        .operation()
        .submit(authorize=() => client.authorize("Fixture"))
      assert_true(add.entries[0].outcome is Updated(version) && version.0 == 9L)
      let after_add = library.items().get(key)
      assert_eq(
        after_add.raw,
        membership_matrix_note("NATE2345", kind, id, 9, added),
      )
      let remove = collections
        .remove_items(selector, [key])
        .operation()
        .submit(authorize=() => client.authorize("Fixture"))
      assert_true(
        remove.entries[0].outcome is Updated(version) && version.0 == 10L,
      )
      let after_remove = library.items().get(key)
      assert_eq(
        after_remove.raw,
        membership_matrix_note("NATE2345", kind, id, 10, before),
      )
      assert_eq(
        requests
        .iter()
        .filter(req => req.meth is Post)
        .map(req => req.path)
        .to_array(),
        [
          "/api/local/authorize",
          bound + "/items",
          "/api/local/authorize",
          bound + "/items",
        ],
      )
    },
  )
}

///|
async test "Collections SDK adds and removes direct memberships in a personal library with readback" {
  check_membership_sdk_round_trip(false)
}

///|
async test "Collections SDK adds and removes direct memberships in a group library with readback" {
  check_membership_sdk_round_trip(true)
}

///|
async fn check_membership_sdk_headerless_401(
  after_confirmed_batch : Bool,
) -> Unit {
  let keys = Array::makei(if after_confirmed_batch { 101 } else { 51 }, i => {
    let alphabet = "ABCDEFGHIJKLMNPQRSTUVWXYZ"
    "KKKK22\{alphabet[i / 25].to_char().unwrap()}\{alphabet[i % 25].to_char().unwrap()}"
  })
  let posts = Ref(0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections/ABCD2345") =>
          send_collection_detail(
            conn,
            collection_row("ABCD2345", "Reading", kind="group", id=7),
          )
        (Get, path) if path.strip_prefix("/api/groups/7/items/") is Some(view) => {
          let key = view.to_owned()
          assert_true(keys.contains(key))
          send_collection_detail(
            conn,
            membership_matrix_note(key, "group", 7, 8, []),
          )
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/groups/7/items") => {
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureCollectionGrant123"),
          )
          let start = posts.val * 50
          let batch = keys[start:start + 50]
          let wanted : Json = Json::array(
            batch
            .to_owned()
            .map(key => {
              "key": key,
              "version": 8,
              "collections": ["ABCD2345"],
            }),
          )
          assert_eq(@json.parse(conn.text.read_all()), wanted)
          posts.val += 1
          if after_confirmed_batch && posts.val == 1 {
            let successful : Map[String, Json] = Map([])
            let success : Map[String, Json] = Map([])
            for index, key in batch {
              successful[index.to_string()] = membership_matrix_note(
                key,
                "group",
                7,
                9,
                ["ABCD2345"],
              )
              success[index.to_string()] = Json::string(key)
            }
            send_collection_write_receipt(conn, {
              "successful": Json::object(successful),
              "success": Json::object(success),
              "unchanged": {},
              "failed": {},
            })
          } else {
            conn.send_response(401, "Unauthorized")
          }
        }
        _ => fail("unexpected headerless 401 request: \{req.path}")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .add_items(
          Key(@zotctl.CollectionKey::parse("ABCD2345")),
          keys.map(@zotctl.ItemKey::parse),
        )
        .operation()
      let f = expect_failure(() => {
        ignore(op.submit(authorize=() => client.authorize("Fixture")))
      })
      assert_true(f.reason is AuthRequired)
      assert_eq(f.http_status, Some(401))
      let report = op.report()
      assert_true(report.dispatched)
      assert_eq(report.has_batch_results, after_confirmed_batch)
      assert_eq(report.entries.length(), keys.length())
      let confirmed = if after_confirmed_batch { 50 } else { 0 }
      for index in 0..<keys.length() {
        let row = report.entries[index]
        assert_eq(row.key.0, keys[index])
        assert_true(row.check is NotChecked)
        if index < confirmed {
          assert_true(row.outcome is Updated(version) && version.0 == 9L)
        } else if index < confirmed + 50 {
          assert_true(
            row.outcome
            is Rejected({ reason: AuthRequired, http_status: Some(401), .. }),
          )
        } else {
          assert_true(row.outcome is NotAttempted)
        }
      }
      let pair = ["/api/local/authorize", "/api/groups/7/items"]
      let wanted = if after_confirmed_batch { [..pair, ..pair] } else { pair }
      assert_eq(
        requests
        .iter()
        .filter(req => req.meth is Post)
        .map(req => req.path)
        .to_array(),
        wanted,
      )
      // Refusal is terminal: even a read-only reconciliation request would appear here.
      assert_true(
        requests.last() is Some(req) &&
        req.meth is Post &&
        req.path == "/api/groups/7/items",
      )
    },
  )
}

///|
async test "CollectionMembershipPreview first headerless 401 refuses the SDK batch without recovery or retry" {
  check_membership_sdk_headerless_401(false)
}

///|
async test "CollectionMembershipPreview later headerless 401 preserves the confirmed SDK batch and stops dispatch" {
  check_membership_sdk_headerless_401(true)
}
