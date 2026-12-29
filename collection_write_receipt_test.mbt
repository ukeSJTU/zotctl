///|
async test "CollectionWriteOperation rejects a 204 below the original object version" {
  check_collection_204_version("1", preview="10", preflight="10")
}

///|
async test "CollectionWriteOperation rejects a 204 below the preflight library version" {
  check_collection_204_version("11", preview="10", preflight="12")
}

///|
async test "CollectionWriteOperation rejects a 204 below the preview library version" {
  check_collection_204_version("11", preview="12", preflight="10")
}

///|
async fn check_collection_204_version(
  receipt : String,
  preview~ : String,
  preflight~ : String,
) -> Unit {
  let row = collection_row("AAAA2345", "Before", kind="group", id=7)
  let authorized = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(
            conn,
            [row],
            version=if authorized.val { preflight } else { preview },
          )
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_collection_detail(conn, row)
        (Post, "/api/local/authorize") => {
          authorized.val = true
          send_collection_write_grant(conn)
        }
        (Patch, "/api/groups/7/collections/AAAA2345") => {
          ignore(conn.read_all())
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": receipt,
          })
        }
        _ => fail("unexpected keyed receipt request")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .patch_or_create(
          @zotctl.CollectionKey::parse("AAAA2345"),
          AllowCollectionCreation,
          name="After",
        )
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is Unknown(f) &&
        f.reason is InvalidResponse &&
        f.http_status == Some(204),
      )
      assert_true(report.library_version is None)
    },
  )
}

///|
async test "CollectionWriteOperation does not apply an anchored library version bound to an anonymous 204" {
  let row = collection_row("AAAA2345", "Before", id=0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [row], version="12")
        (Get, "/api/users/0/collections/AAAA2345") =>
          send_collection_detail(conn, row)
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Patch, "/api/users/0/collections/AAAA2345") => {
          ignore(conn.read_all())
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected anonymous receipt request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let op = coll
        .patch_or_create(
          @zotctl.CollectionKey::parse("AAAA2345"),
          AllowCollectionCreation,
          name="After",
        )
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is CollectionSaved(_, None))
      assert_eq(report.library_version.map(v => v.0), Some(11L))
    },
  )
}

///|
async test "CollectionWriteOperation rejects a POST receipt below the anchored personal library version" {
  let existing = collection_row("BBBB2345", "Existing")
  let saved = collection_row("AAAA2345", "New", version=11)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [existing], version="12")
        (Get, "/api/users/47/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [existing])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/47/collections") => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": saved },
            "success": { "0": "AAAA2345" },
            "failed": {},
            "unchanged": {},
          })
        }
        _ => fail("unexpected personal receipt request")
      }
    },
    (client, _) => {
      let op = client
        .personal_library()
        .collections()
        .preview_create("New")
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is Unknown(f) &&
        f.reason is InvalidResponse &&
        f.http_status == Some(200),
      )
      assert_true(report.library_version is None)
    },
  )
}

///|
async test "CollectionWriteOperation isolates key ownership contradicted across POST result maps" {
  let first = collection_row("AAAA2345", "First", version=11)
  let duplicate = collection_row("AAAA2345", "Second", version=11)
  let unrelated = collection_row("CCCC2345", "Third", version=11)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": first, "1": duplicate, "2": unrelated },
            "success": { "0": "AAAA2345", "1": "BBBB2345", "2": "CCCC2345" },
            "failed": {},
            "unchanged": {},
          })
        }
        _ => fail("unexpected duplicate key receipt request")
      }
    },
    (client, _) => {
      let op = client
        .personal_library()
        .collections()
        .preview_create_many([
          { name: "First", parent: None, },
          { name: "Second", parent: None, },
          { name: "Third", parent: None, },
        ])
        .operation()
      let report = op.submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[1].outcome is Unknown(_))
      assert_true(
        report.entries[2].outcome is CollectionSaved(key, _) &&
        key.0 == "CCCC2345",
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit isolates same-version and above-library-version claims" {
  let keys = ["AAAA2345", "BBBB2345", "CCCC2345"]
  let rows = keys.map(key => collection_row(key, key, kind="group", id=7))
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_collection_fixture(conn, rows)
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/groups/7/collections" => {
          assert_true(req.meth is Post)
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": {
              "0": collection_row(keys[0], "New", kind="group", id=7, version=8),
              "1": collection_row(
                keys[1],
                "New",
                kind="group",
                id=7,
                version=12,
              ),
              "2": collection_row(
                keys[2],
                "New",
                kind="group",
                id=7,
                version=11,
              ),
            },
            "success": { "0": keys[0], "1": keys[1], "2": keys[2] },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => {
          let index = keys
            .search(
              req.path
              .strip_prefix("/api/groups/7/collections/")
              .unwrap()
              .to_owned(),
            )
            .unwrap()
          send_collection_detail(conn, rows[index])
        }
      }
    },
    (client, _) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let inputs = keys.map(key => {
        (
          { selector: Name(key), name: Some("New"), parent: KeepParent, } :
          @zotctl.CollectionUpdate)
      })
      let result = coll
        .preview_update_many(inputs)
        .operation()
        .submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is Unknown(_))
      assert_true(result.entries[1].outcome is Unknown(_))
      assert_true(
        result.entries[2].outcome is CollectionSaved(key, Some(v)) &&
        key.0 == "CCCC2345" &&
        v.0 == 11L,
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit distinguishes per-entry 404 and 412 from ambiguous 400" {
  let keys = ["AAAA2345", "BBBB2345", "CCCC2345"]
  let rows = keys.map(key => collection_row(key, key, kind="group", id=7))
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_collection_fixture(conn, rows)
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/groups/7/collections" => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": {},
            "success": {},
            "unchanged": {},
            "failed": {
              "0": {
                "key": keys[0],
                "code": 404,
                "message": "PRIVATE-BODY-MARKER",
              },
              "1": {
                "key": keys[1],
                "code": 412,
                "message": "PRIVATE-BODY-MARKER",
              },
              "2": {
                "key": keys[2],
                "code": 400,
                "message": "PRIVATE-BODY-MARKER",
              },
            },
          })
        }
        _ =>
          send_collection_detail(
            conn,
            rows[keys
            .search(
              req.path
              .strip_prefix("/api/groups/7/collections/")
              .unwrap()
              .to_owned(),
            )
            .unwrap()],
          )
      }
    },
    (client, _) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let inputs = keys.map(key => {
        (
          { selector: Name(key), name: Some("New"), parent: KeepParent, } :
          @zotctl.CollectionUpdate)
      })
      let report = coll
        .preview_update_many(inputs)
        .operation()
        .submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is CollectionRejected(f) &&
        f.reason is NotFound &&
        f.http_status == Some(404),
      )
      assert_true(
        report.entries[1].outcome is CollectionConflict(f) &&
        f.reason is VersionConflict &&
        f.http_status == Some(412),
      )
      assert_true(
        report.entries[2].outcome is Unknown(f) && f.http_status == Some(400),
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit rejects duplicate receipt keys without discarding unrelated success" {
  let shared = collection_row("AAAA2345", "Twin", version=11)
  let separate = collection_row("BBBB2345", "Separate", version=11)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [])
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/users/0/collections" => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": shared, "1": shared, "2": separate },
            "success": { "0": "AAAA2345", "1": "AAAA2345", "2": "BBBB2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected receipt request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let plan = coll.preview_create_many([
        { name: "Twin", parent: None, },
        { name: "Twin", parent: None, },
        { name: "Separate", parent: None, },
      ])
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[1].outcome is Unknown(_))
      assert_true(
        report.entries[2].outcome is CollectionSaved(key, _) &&
        key.0 == "BBBB2345",
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit isolates noncanonical duplicate receipt indexes" {
  let a = collection_row("AAAA2345", "A", version=11)
  let b = collection_row("BBBB2345", "B", version=11)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": a, "1": b },
            "success": { "0": "AAAA2345", "1": "BBBB2345" },
            "unchanged": {},
            "failed": {
              "00": { "key": "", "code": 400, "message": "ambiguous" },
            },
          })
        }
        _ => fail("unexpected index check request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let plan = coll.preview_create_many([
        { name: "A", parent: None, },
        { name: "B", parent: None, },
      ])
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(
        report.entries[1].outcome is CollectionSaved(k, _) && k.0 == "BBBB2345",
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit cannot confirm a first batch claiming two personal accounts" {
  let a = collection_row("AAAA2345", "A", id=47, version=11)
  let b = collection_row("BBBB2345", "B", id=48, version=11)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": a, "1": b },
            "success": { "0": "AAAA2345", "1": "BBBB2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected request after account contradiction")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let plan = coll.preview_create_many([
        { name: "A", parent: None, },
        { name: "B", parent: None, },
      ])
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      for entry in report.entries {
        assert_true(entry.outcome is Unknown(_))
      }
    },
  )
}

///|
async test "CollectionWriteOperation rejects an item-shaped success even if its fields resemble the collection" {
  let row = collection_row("AAAA2345", "Papers", version=11)
  guard row is { "data": Object(data), .. } else { fail("invalid fixture") }
  data["itemType"] = Json::string("book")
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          ignore(conn.read_all())
          send_collection_write_receipt(conn, {
            "successful": { "0": row },
            "success": { "0": "AAAA2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected wrong-type response")
      }
    },
    (client, _) => {
      let op = client
        .personal_library()
        .collections()
        .preview_create("Papers")
        .operation()
      let result = op.submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is Unknown(_))
    },
  )
}
