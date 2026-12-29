///|
async fn check_collection_disappears_after_prompt(missing_key : String) -> Unit {
  let parent = collection_row("AAAA2345", "Parent", kind="group", id=7)
  let child = collection_row(
    "BBBB2345",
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
          send_collection_fixture(conn, [parent, child])
        (
          Get,
          "/api/groups/7/collections/AAAA2345"
          | "/api/groups/7/collections/BBBB2345",
        ) =>
          if prompted.val && req.path.has_suffix(missing_key) {
            conn.send_response(404, "missing", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          } else {
            send_collection_detail(
              conn,
              if req.path.has_suffix("AAAA2345") {
                parent
              } else {
                child
              },
            )
          }
        (Post, "/api/local/authorize") => {
          prompted.val = true
          send_collection_write_grant(conn)
        }
        _ => fail("unexpected collection dispatch")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let op = collections
        .preview_update(Path(["Parent", "Child"]), name="After")
        .operation()
      let failure = expect_failure(() => {
        ignore(op.submit(grant=client.authorize("fixture")))
      })
      assert_true(
        failure.reason is VersionConflict && failure.http_status == Some(404),
      )
      assert_true(op.report() is None)
      assert_true(prompted.val)
      assert_false(
        requests
        .iter()
        .any(req => req.meth is Post && req.path == "/api/groups/7/collections"),
      )
    },
  )
}

///|
async test "CollectionWriteOperation stops when the target disappears after authorization" {
  check_collection_disappears_after_prompt("BBBB2345")
}

///|
async test "CollectionWriteOperation stops when an ancestor disappears after authorization" {
  check_collection_disappears_after_prompt("AAAA2345")
}

///|
async test "CollectionWriteOperation::submit refuses positive personal identity drift without falling back to users zero" {
  let authorized = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") => {
          assert_false(authorized.val)
          send_collection_fixture(conn, [collection_row("AAAA2345", "Existing")])
        }
        (Post, "/api/local/authorize") => {
          authorized.val = true
          send_collection_write_grant(conn)
        }
        (Get, "/api/users/47/collections?start=0&limit=100") =>
          conn.send_response(400, "not-current-user", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        _ => fail("fell back or wrote after identity drift")
      }
    },
    (client, requests) => {
      let coll = client.personal_library().collections()
      let op = coll.preview_create("Papers").operation()
      let f = expect_failure(() => {
        ignore(op.submit(grant=client.authorize("fixture")))
      })
      assert_true(f.reason is VersionConflict)
      assert_true(op.report() is None)
      assert_eq(
        requests
        .iter()
        .filter(req => req.path == "/api/users/0/collections?start=0&limit=100")
        .count(),
        1,
      )
    },
  )
}

///|
async test "CollectionWriteOperation::submit rejects contradictory ancestor state after authorization" {
  let parent = collection_row("AAAA2345", "Parent")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345")
  let changed = collection_row("AAAA2345", "Changed", version=9)
  let authorized = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [parent, child])
        (Get, "/api/users/47/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [changed, child], version="11")
        (Get, "/api/users/47/collections/AAAA2345") =>
          send_collection_detail(conn, parent)
        (Get, "/api/users/47/collections/BBBB2345") =>
          send_collection_detail(conn, child)
        (Post, "/api/local/authorize") => {
          authorized.val = true
          send_collection_write_grant(conn)
        }
        (Post, "/api/users/47/collections") => {
          ignore(conn.read_all())
          conn.send_response(412, "would have written", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected ancestor revalidation route")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_update(Path(["Parent", "Child"]), name="New")
      let op = plan.operation()
      let f = expect_failure(() => {
        ignore(op.submit(grant=client.authorize("fixture")))
      })
      assert_true(authorized.val && f.reason is VersionConflict)
      assert_true(op.report() is None)
      assert_false(
        requests
        .iter()
        .any(req => req.meth is Post && req.path != "/api/local/authorize"),
      )
    },
  )
}
