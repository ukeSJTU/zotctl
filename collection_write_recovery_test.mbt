///|
async test "CollectionWriteOperation PUT recovery requires empty relations before reporting a match" {
  check_collection_put_recovery_relations(
    Some({ "dc:relation": "urn:fixture:retained" }),
    matches=false,
  )
}

///|
async test "CollectionWriteOperation PUT recovery does not treat omitted relations as proof of clearing" {
  check_collection_put_recovery_relations(None, matches=false)
}

///|
async test "CollectionWriteOperation PUT recovery matches explicit empty relations without confirming the write" {
  check_collection_put_recovery_relations(Some({}), matches=true)
}

///|
async fn check_collection_put_recovery_relations(
  relations : Json?,
  matches~ : Bool,
) -> Unit {
  let before = collection_row("AAAA2345", "Papers", kind="group", id=7)
  let current = collection_row(
    "AAAA2345",
    "Papers",
    kind="group",
    id=7,
    version=11,
  )
  let attempted = Ref(false)
  guard before is { "data": Object(original), .. } &&
    current is { "data": Object(readback), .. } else {
    fail("invalid fixture")
  }
  original["relations"] = { "dc:relation": "urn:fixture:retained" }
  if relations is Some(value) {
    readback["relations"] = value
  }
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [before])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          if attempted.val {
            send_collection_detail(conn, current, version="11")
          } else {
            send_collection_detail(conn, before)
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Put, "/api/groups/7/collections/AAAA2345") => {
          ignore(conn.read_all())
          attempted.val = true
          conn.send_response(500, "uncertain", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected PUT recovery request")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .put_or_create(
          @zotctl.CollectionKey::parse("AAAA2345"),
          AllowCollectionCreation,
          "Papers",
        )
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      guard report.entries[0].check is CurrentCollection(row) else {
        fail("expected current evidence")
      }
      assert_eq(row.version.0, 11L)
      assert_eq(row.matches, matches)
    },
  )
}

///|
async test "CollectionWriteOperation recovery does not report key absence when a group disappears" {
  check_group_recovery_after_key_404(visible=false)
}

///|
async test "CollectionWriteOperation recovery does not report key absence when the group list finds the key" {
  check_group_recovery_after_key_404(visible=true)
}

///|
async fn check_group_recovery_after_key_404(visible~ : Bool) -> Unit {
  let row = collection_row("AAAA2345", "Papers", kind="group", id=7)
  let attempted = Ref(false)
  let availability = Ref(0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [row])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          if attempted.val {
            conn.send_response(404, "not found", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          } else {
            send_collection_detail(conn, row)
          }
        (Get, "/api/groups/7/collections?start=0&limit=1") => {
          availability.val += 1
          if visible {
            send_collection_fixture(conn, [row])
          } else {
            conn.send_response(404, "not found", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          }
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/groups/7/collections") => {
          ignore(conn.read_all())
          attempted.val = true
          conn.send_response(500, "uncertain", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected recovery request")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .preview_update(Name("Papers"), name="After")
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[0].check is NoCollectionCheck)
      assert_eq(availability.val, 1)
    },
  )
}

///|
async test "CollectionWriteOperation::submit checks same-parent candidates after a token 412 without replaying" {
  let writes = Ref(0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          if writes.val == 0 {
            send_collection_fixture(conn, [])
          } else {
            send_collection_fixture(conn, [
              collection_row("AAAA2345", "Twin"),
              collection_row("BBBB2345", "Other"),
              collection_row("CCCC2345", "Twin", parent="BBBB2345"),
            ])
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          writes.val += 1
          ignore(conn.read_all())
          conn.send_response(412, "PRIVATE-BODY-MARKER", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected duplicate-token request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let op = coll.preview_create("Twin").operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is Unknown(f) && f.http_status == Some(412),
      )
      guard report.entries[0].check is CollectionCandidates(keys, true) else {
        fail("missing complete candidate scan")
      }
      assert_eq(keys.iter().map(key => key.0).to_array(), ["AAAA2345"])
      assert_eq(writes.val, 1)
    },
  )
}

///|
async test "CollectionWriteOperation::submit preserves current evidence for a version conflict" {
  let before = collection_row("AAAA2345", "Before", id=0)
  let current = collection_row(
    "AAAA2345",
    "Changed elsewhere",
    id=0,
    version=11,
  )
  let attempted = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [before])
        (Get, "/api/users/0/collections/AAAA2345") =>
          if attempted.val {
            send_collection_detail(conn, current, version="11")
          } else {
            send_collection_detail(conn, before)
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          assert_false(attempted.val)
          attempted.val = true
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": {},
            "success": {},
            "unchanged": {},
            "failed": {
              "0": { "key": "AAAA2345", "code": 412, "message": "private" },
            },
          })
        }
        _ => fail("unexpected recovery route")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let op = coll.preview_update(Name("Before"), name="Requested").operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is CollectionConflict(_))
      guard report.entries[0].check is CurrentCollection(row) else {
        fail("missing current version evidence")
      }
      assert_eq(row.name, "Changed elsewhere")
      assert_eq(row.version.0, 11L)
      assert_false(row.matches)
    },
  )
}

///|
async test "CollectionWriteOperation::submit pins recovery to the positive user proven by a trusted sibling" {
  let a = collection_row("AAAA2345", "A", version=11)
  let b = collection_row("BBBB2345", "B", version=11)
  let posted = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") => {
          assert_false(posted.val)
          send_collection_fixture(conn, [])
        }
        (Get, "/api/users/47/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [b], version="11")
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          posted.val = true
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": a },
            "success": { "0": "AAAA2345" },
            "unchanged": {},
            "failed": {
              "1": { "key": "", "code": 400, "message": "save unknown" },
            },
          })
        }
        _ => fail("unexpected candidate route")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let plan = coll.preview_create_many([
        { name: "A", parent: None, },
        { name: "B", parent: None, },
      ])
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is CollectionSaved(_, _))
      assert_true(report.entries[1].outcome is Unknown(_))
      guard report.entries[1].check is CollectionCandidates(keys, true) else {
        fail("did not check pinned candidates")
      }
      assert_eq(keys.iter().map(key => key.0).to_array(), ["BBBB2345"])
    },
  )
}

///|
async test "CollectionWriteOperation::submit keeps candidate keys from a proven page when recovery is incomplete" {
  let attempted = Ref(false)
  let keys = Array::makei(100, i => {
    "AAAA22\{(65 + i / 10).unsafe_to_char()}\{(65 + i % 10).unsafe_to_char()}"
  })
  let rows = keys.mapi((i, key) => {
    collection_row(key, if i == 0 { "Twin" } else { "Other" })
  })
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          if attempted.val {
            send_collection_fixture(conn, rows, total=101)
          } else {
            send_collection_fixture(conn, [])
          }
        (Get, "/api/users/47/collections?start=100&limit=1") =>
          conn.send_response(400, "unavailable", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          attempted.val = true
          ignore(conn.read_all())
          conn.send_response(412, "duplicate token", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected scan page or identity fallback")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let plan = coll.preview_create("Twin")
      let result = plan.operation().submit(grant=client.authorize("fixture"))
      guard result.entries[0].check is CollectionCandidates(keys, false) else {
        fail("missing incomplete scan")
      }
      assert_eq(keys.iter().map(key => key.0).to_array(), ["AAAA22AA"])
    },
  )
}

///|
async test "CollectionWriteOperation recovery never exposes echoed grant or token substrings" {
  let row = collection_row("AAAA2345", "Before")
  let secret_echo = Ref(None)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100")
        | (Get, "/api/users/47/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [row])
        (Get, "/api/users/47/collections/AAAA2345") =>
          if secret_echo.val is Some(name) {
            send_collection_detail(
              conn,
              collection_row("AAAA2345", name, version=11),
              version="11",
            )
          } else {
            send_collection_detail(conn, row)
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/47/collections") => {
          ignore(conn.read_all())
          let token = req.headers.get("Zotero-Write-Token").unwrap()
          let grant = req.headers.get("Zotero-API-Key").unwrap()
          secret_echo.val = Some("echo: \{token} and \{grant}")
          conn.send_response(500, "uncertain", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected echo fixture request")
      }
    },
    (client, _) => {
      let op = client
        .personal_library()
        .collections()
        .preview_update(Name("Before"), name="After")
        .operation()
      let result = op.submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is Unknown(_))
      assert_true(result.entries[0].check is NoCollectionCheck)
      assert_true(secret_echo.val is Some(_))
    },
  )
}
