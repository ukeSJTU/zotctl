///|
async test "Collections::put_or_create previews relation replacement and validates a keyed 204 receipt" {
  let before = collection_row("AAAA2345", "A", kind="group", id=7)
  guard before is { "data": Object(data), .. } else {
    fail("invalid fixture row")
  }
  data["relations"] = { "dc:relation": "urn:fixture:related" }
  let wrote = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [before])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          if wrote.val {
            let afterward = collection_row(
              "AAAA2345",
              "A",
              kind="group",
              id=7,
              version=11,
            )
            guard afterward is { "data": Object(values), .. } else {
              fail("invalid readback row")
            }
            values["relations"] = {}
            send_collection_detail(conn, afterward, version="11")
          } else {
            send_collection_detail(conn, before)
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Put, "/api/groups/7/collections/AAAA2345") => {
          assert_true(req.headers.get("Zotero-Write-Token") is None)
          assert_eq(@json.parse(conn.text.read_all()), {
            "name": "A",
            "parentCollection": false,
            "version": 8,
          })
          wrote.val = true
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected keyed PUT route")
      }
    },
    (client, _) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let plan = coll.put_or_create(key, AllowCollectionCreation, "A")
      assert_true(plan.entries[0].clears_relations)
      assert_true(plan.needs_write())
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is CollectionSaved(k, None) && k.0 == key.0,
      )
      assert_eq(report.library_version.map(v => v.0), Some(11L))
      assert_true(
        coll.get(key).raw is { "data": { "relations": Object(rels), .. }, .. } &&
        rels.is_empty(),
      )
    },
  )
}

///|
async test "Collections::put_or_create refuses a preview when the group list contradicts a detail 404" {
  let row = collection_row("AAAA2345", "Appeared", kind="group", id=7)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Get, "/api/groups/7/collections?start=0&limit=1") =>
          send_collection_fixture(conn, [row])
        _ => fail("unexpected request while checking missing-key preview")
      }
    },
    (client, requests) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let err = expect_failure(() => {
        ignore(coll.put_or_create(key, AllowCollectionCreation, "New"))
      })
      assert_true(err.reason is VersionConflict)
      assert_true(requests.iter().all(req => req.meth is Get))
    },
  )
}

///|
async test "CollectionWriteOperation stops a missing-key group write when the preflight availability list finds the key" {
  let row = collection_row("AAAA2345", "Appeared", kind="group", id=7)
  let authorized = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Get, "/api/groups/7/collections?start=0&limit=1") =>
          send_collection_fixture(conn, if authorized.val { [row] } else { [] })
        (Post, "/api/local/authorize") => {
          authorized.val = true
          send_collection_write_grant(conn)
        }
        (Put, "/api/groups/7/collections/AAAA2345") => {
          ignore(conn.read_all())
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected request while checking missing-key dispatch")
      }
    },
    (client, requests) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let op = coll
        .put_or_create(key, AllowCollectionCreation, "New")
        .operation()
      let err = expect_failure(() => {
        ignore(op.submit(grant=client.authorize("fixture")))
      })
      assert_true(err.reason is VersionConflict)
      assert_true(op.report() is None)
      assert_false(requests.iter().any(req => req.meth is Put))
    },
  )
}

///|
async test "CollectionWriteOperation rejects a 204 below the group availability check version" {
  check_missing_group_write_version("10", "12")
}

///|
async test "CollectionWriteOperation rejects a 204 below the preview group availability version" {
  check_missing_group_write_version("12", "10")
}

///|
async fn check_missing_group_write_version(
  preview : String,
  preflight : String,
) -> Unit {
  let authorized = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Get, "/api/groups/7/collections?start=0&limit=1") =>
          send_collection_fixture(
            conn,
            [],
            version=if authorized.val { preflight } else { preview },
          )
        (Post, "/api/local/authorize") => {
          authorized.val = true
          send_collection_write_grant(conn)
        }
        (Put, "/api/groups/7/collections/AAAA2345") => {
          ignore(conn.read_all())
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected request while checking availability version")
      }
    },
    (client, _) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let op = coll
        .put_or_create(key, AllowCollectionCreation, "New")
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
async test "Collections::put_or_create accepts a missing group key only after an independent same-library read" {
  let availability_checks = Ref(0)
  let exact_misses = Ref(0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/groups/7/collections?start=0&limit=1") => {
          availability_checks.val += 1
          send_collection_fixture(conn, [])
        }
        (Get, "/api/groups/7/collections/AAAA2345") => {
          exact_misses.val += 1
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Put, "/api/groups/7/collections/AAAA2345") => {
          assert_eq(@json.parse(conn.text.read_all()), {
            "name": "A",
            "parentCollection": false,
          })
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected group missing-key request")
      }
    },
    (client, _) => {
      let coll = client.group_library(@zotctl.GroupId::parse("7")).collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let plan = coll.put_or_create(key, AllowCollectionCreation, "A")
      assert_true(plan.entries[0].before is None)
      assert_eq(availability_checks.val, 1)
      assert_eq(exact_misses.val, 1)
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is CollectionSaved(k, None) && k.0 == key.0,
      )
      assert_true(availability_checks.val >= 2)
      assert_true(exact_misses.val >= 2)
    },
  )
}

///|
async test "Collections::patch_or_create sends only the explicitly changed parent for an existing personal key" {
  let parent = collection_row("AAAA2345", "Parent")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345")
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100")
        | (Get, "/api/users/47/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [parent, child])
        (Get, "/api/users/47/collections/AAAA2345") =>
          send_collection_detail(conn, parent)
        (Get, "/api/users/47/collections/BBBB2345") =>
          send_collection_detail(conn, child)
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Patch, "/api/users/47/collections/BBBB2345") => {
          assert_true(req.headers.get("Zotero-Write-Token") is None)
          assert_eq(@json.parse(conn.text.read_all()), {
            "parentCollection": false,
            "version": 8,
          })
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected keyed PATCH request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("BBBB2345")
      let plan = coll.patch_or_create(
        key,
        AllowCollectionCreation,
        parent=RootParent,
      )
      assert_false(plan.entries[0].clears_relations)
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is CollectionSaved(k, None) && k.0 == key.0,
      )
    },
  )
}

///|
async test "Collections::patch_or_create creates an absent personal key without adding unspecified fields" {
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/users/0/collections/AAAA2345") =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Patch, "/api/users/0/collections/AAAA2345") => {
          assert_eq(@json.parse(conn.text.read_all()), { "name": "A" })
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected missing personal PATCH request")
      }
    },
    (client, _) => {
      let coll = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let plan = coll.patch_or_create(key, AllowCollectionCreation, name="A")
      assert_true(
        plan.entries[0].before is None && plan.entries[0].parent is None,
      )
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(
        report.entries[0].outcome is CollectionSaved(k, None) && k.0 == key.0,
      )
    },
  )
}

///|
async test "Collections::put_or_create stops when the group disappears during authorization despite a matching key 404" {
  let mut prompted = false
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        (Get, "/api/groups/7/collections?start=0&limit=1") =>
          if prompted {
            conn.send_response(404, "missing group", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          } else {
            send_collection_fixture(conn, [])
          }
        (Post, "/api/local/authorize") => {
          prompted = true
          send_collection_write_grant(conn)
        }
        _ => fail("attempted to write an unavailable group")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let plan = collections.put_or_create(
        @zotctl.CollectionKey::parse("AAAA2345"),
        AllowCollectionCreation,
        "Papers",
      )
      let op = plan.operation()
      let error = expect_failure(() => {
        ignore(op.submit(grant=client.authorize("fixture")))
      })
      assert_eq(error.http_status, Some(404))
      assert_true(op.report() is None)
      assert_false(requests.iter().any(req => req.meth is Put))
    },
  )
}

///|
async test "Collections::put_or_create rejects a missing group before authorization" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/collections?start=0&limit=100")
      conn.send_response(404, "missing group", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
      })
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let failure = expect_failure(() => {
        ignore(
          collections.put_or_create(
            @zotctl.CollectionKey::parse("AAAA2345"),
            AllowCollectionCreation,
            "Papers",
          ),
        )
      })
      assert_eq(failure.http_status, Some(404))
      assert_true(requests.iter().all(req => req.meth is Get))
    },
  )
}

///|
async fn check_keyed_collection_route(
  replace~ : Bool,
  existing~ : Bool,
) -> Unit {
  let kind = if replace { "user" } else { "group" }
  let origin = if replace { "/api/users/0" } else { "/api/groups/7" }
  let id = if replace { 47 } else { 7 }
  let routed = if replace && existing { "/api/users/47" } else { origin }
  let before = collection_row("AAAA2345", "Old", kind~, id~)
  let after = collection_row("AAAA2345", "New", kind~, id~, version=11)
  let written = Ref(false)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, path) if path == origin + "/collections?start=0&limit=100" ||
          path == routed + "/collections?start=0&limit=100" =>
          send_collection_fixture(conn, if existing { [before] } else { [] })
        (Get, path) if path == origin + "/collections?start=0&limit=1" &&
          !replace &&
          !existing => send_collection_fixture(conn, [])
        (Get, path) if path == routed + "/collections/AAAA2345" ||
          (written.val && path == origin + "/collections/AAAA2345") =>
          if written.val {
            send_collection_detail(conn, after, version="11")
          } else if existing {
            send_collection_detail(conn, before)
          } else {
            conn.send_response(404, "missing", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Put | Patch, path) if path == routed + "/collections/AAAA2345" => {
          assert_false(written.val)
          assert_true(
            (replace && req.meth is Put) || (!replace && req.meth is Patch),
          )
          let payload : Map[String, Json] = { "name": "New" }
          if replace {
            payload["parentCollection"] = Json::boolean(false)
          }
          if existing {
            payload["version"] = Json::number(8.0)
          }
          assert_eq(@json.parse(conn.text.read_all()), Json::object(payload))
          written.val = true
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected keyed write or readback route")
      }
    },
    (client, _) => {
      let collections = if replace {
        client.personal_library().collections()
      } else {
        client.group_library(@zotctl.GroupId::parse("7")).collections()
      }
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let plan = if replace {
        collections.put_or_create(key, AllowCollectionCreation, "New")
      } else {
        collections.patch_or_create(key, AllowCollectionCreation, name="New")
      }
      let result = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(
        result.entries[0].outcome is CollectionSaved(k, None) && k.0 == key.0,
      )
      assert_eq(collections.get(key).name, "New")
    },
  )
}

///|
async test "Collections::put_or_create replaces an existing personal key and reads it back" {
  check_keyed_collection_route(replace=true, existing=true)
}

///|
async test "Collections::put_or_create can replace a missing personal key and read it back" {
  check_keyed_collection_route(replace=true, existing=false)
}

///|
async test "Collections::patch_or_create renames an existing group key and reads it back" {
  check_keyed_collection_route(replace=false, existing=true)
}

///|
async test "Collections::patch_or_create creates a missing group key and reads it back" {
  check_keyed_collection_route(replace=false, existing=false)
}

///|
async test "Collections::patch_or_create rejects a missing key without a name" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [])
        "/api/users/0/collections/AAAA2345" =>
          conn.send_response(404, "missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        _ => fail("unexpected missing-name request")
      }
    },
    (client, _) => {
      let collection = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      assert_true(
        expect_failure(() => {
          ignore(
            collection.patch_or_create(
              key,
              AllowCollectionCreation,
              parent=RootParent,
            ),
          )
        }).reason
        is InputError,
      )
    },
  )
}

///|
async test "Collections::put_or_create cannot infer absence from a 404 without an instance identity" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [])
        "/api/users/0/collections/AAAA2345" =>
          conn.send_response(404, "unbound-not-found")
        _ => fail("unexpected unbound 404 request")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("AAAA2345")
      let f = expect_failure(() => {
        ignore(collections.put_or_create(key, AllowCollectionCreation, "New"))
      })
      assert_true(f.reason is InvalidResponse && f.http_status == Some(404))
    },
  )
}
