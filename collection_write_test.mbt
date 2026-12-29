///|
async test "Collections::preview_create previews a trimmed root in an empty personal library" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=100")
      send_collection_fixture(conn, [])
    },
    (client, _) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_create("  Papers  ")
      assert_true(plan.library is Personal)
      assert_eq(plan.server_id.0, "groups-fixture")
      let change = plan.entries[0]
      assert_true(change.before is None)
      assert_eq(change.name, "Papers")
      assert_true(change.parent is None)
    },
  )
}

///|
async test "Collections::preview_create rejects empty and terminal-control names before network access" {
  with_groups((_, _) => fail("invalid name contacted collection endpoint"), (
    client,
    requests,
  ) => {
    let collections = client.personal_library().collections()
    for
      name in [
        "  ", "\nPapers", "Papers\r", "Pa\u0000pers", "Pa\u001bpers", "Pa\u0085pers",
        "Pa\u2028pers", "Pa\u202epers",
      ] {
      let error = expect_failure(() => ignore(collections.preview_create(name)))
      assert_true(error.reason is InputError)
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "CollectionWriteOperation::submit posts a single keyless root and confirms its assigned key" {
  let created = collection_row("RTTT2345", "Papers", version=11)
  let writes = Ref(0)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" => {
          assert_true(req.meth is Get)
          send_collection_fixture(conn, [])
        }
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/users/0/collections" => {
          assert_true(req.meth is Post)
          assert_true(
            req.headers.get("Zotero-Write-Token") is Some(token) &&
            !token.is_empty(),
          )
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureCollectionGrant123"),
          )
          assert_true(req.headers.get("If-Unmodified-Since-Version") is None)
          let body = @json.parse(conn.text.read_all())
          assert_eq(
            body,
            Json::array([{ "name": "Papers", "parentCollection": false }]),
          )
          writes.val += 1
          send_collection_write_receipt(conn, {
            "successful": { "0": created },
            "success": { "0": "RTTT2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        "/api/users/0/collections/RTTT2345" =>
          send_collection_detail(conn, created, version="11")
        _ => fail("unexpected collection write request")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let operation = collections.preview_create("Papers").operation()
      assert_true(operation.report() is None)
      let report = operation.submit(
        grant=client.authorize("collection fixture"),
      )
      guard report.entries[0].outcome is CollectionSaved(key, Some(version)) else {
        fail("write not confirmed")
      }
      assert_eq(key.0, "RTTT2345")
      assert_eq(version.0, 11L)
      assert_eq(report.library_version.map(v => v.0), Some(11L))
      assert_true(operation.report() is Some(_))
      assert_eq(collections.get(key).name, "Papers")
      assert_eq(writes.val, 1)
    },
  )
}

///|
async test "CollectionWriteOperation::submit creates a child with a path-selected parent on the pinned personal route" {
  let parent = collection_row("AAAA2345", "Parent")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345", version=11)
  let details = Ref(0)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100"
        | "/api/users/47/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [parent])
        "/api/users/47/collections/AAAA2345" => {
          details.val += 1
          send_collection_detail(conn, parent)
        }
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/users/47/collections" => {
          assert_true(req.meth is Post)
          assert_eq(
            @json.parse(conn.text.read_all()),
            Json::array([{ "name": "Child", "parentCollection": "AAAA2345" }]),
          )
          send_collection_write_receipt(conn, {
            "successful": { "0": child },
            "success": { "0": "BBBB2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("used an unpinned personal route")
      }
    },
    (client, _) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_create("Child", parent=Path(["Parent"]))
      assert_eq(plan.entries[0].parent.map(k => k.0), Some("AAAA2345"))
      assert_eq(details.val, 1)
      let result = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is CollectionSaved(_, _))
      assert_true(details.val >= 2)
    },
  )
}

///|
async test "Collections::preview_update renames a group collection with a versioned POST patch that preserves relations" {
  let relation : Json = { "dc:relation": "urn:fixture:related" }
  let before = collection_row("AAAA2345", "Before", kind="group", id=7)
  let after = collection_row(
    "AAAA2345",
    "After",
    kind="group",
    id=7,
    version=11,
  )
  for row in [before, after] {
    guard row is { "data": Object(data), .. } else {
      fail("invalid fixture row")
    }
    data["relations"] = relation
  }
  let saved = Ref(false)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [before])
        "/api/groups/7/collections/AAAA2345" =>
          if saved.val {
            send_collection_detail(conn, after, version="11")
          } else {
            send_collection_detail(conn, before)
          }
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/groups/7/collections" => {
          assert_true(req.meth is Post)
          assert_true(req.headers.get("If-Unmodified-Since-Version") is None)
          assert_eq(
            @json.parse(conn.text.read_all()),
            Json::array([{ "key": "AAAA2345", "version": 8, "name": "After" }]),
          )
          saved.val = true
          send_collection_write_receipt(conn, {
            "successful": { "0": after },
            "success": { "0": "AAAA2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected strict edit request")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let plan = collections.preview_update(Name("Before"), name="After")
      assert_eq(plan.entries[0].before.unwrap().name, "Before")
      assert_eq(plan.entries[0].name, "After")
      let result = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is CollectionSaved(_, _))
      guard collections.get(@zotctl.CollectionKey::parse("AAAA2345")).raw
        is { "data": { "relations": actual, .. }, .. } else {
        fail("relations missing")
      }
      assert_eq(actual, relation)
    },
  )
}

///|
async test "Collections::preview_update moves a child to root by posting only parentCollection false" {
  let parent = collection_row("AAAA2345", "Parent", id=0)
  let before = collection_row("BBBB2345", "Child", parent="AAAA2345", id=0)
  let after = collection_row("BBBB2345", "Child", id=0, version=11)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [parent, before])
        "/api/users/0/collections/AAAA2345" =>
          send_collection_detail(conn, parent)
        "/api/users/0/collections/BBBB2345" =>
          send_collection_detail(conn, before)
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/users/0/collections" => {
          assert_true(req.meth is Post)
          assert_eq(
            @json.parse(conn.text.read_all()),
            Json::array([
              { "key": "BBBB2345", "version": 8, "parentCollection": false },
            ]),
          )
          send_collection_write_receipt(conn, {
            "successful": { "0": after },
            "success": { "0": "BBBB2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected anonymous move request")
      }
    },
    (client, _) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_update(Path(["Parent", "Child"]), parent=RootParent)
      assert_eq(
        plan.entries[0].before.unwrap().parent.map(k => k.0),
        Some("AAAA2345"),
      )
      assert_true(plan.entries[0].parent is None)
      let result = plan.operation().submit(grant=client.authorize("fixture"))
      assert_true(result.entries[0].outcome is CollectionSaved(_, _))
    },
  )
}

///|
async test "Collections::preview_update rejects moving below self or a descendant" {
  let parent = collection_row("AAAA2345", "Parent")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345")
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [parent, child])
        "/api/users/47/collections/AAAA2345" =>
          send_collection_detail(conn, parent)
        "/api/users/47/collections/BBBB2345" =>
          send_collection_detail(conn, child)
        _ => fail("unexpected cycle check request")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      for
        parent in [
          @zotctl.CollectionSelector::Name("Parent"),
          Path(["Parent", "Child"]),
        ] {
        let f = expect_failure(() => {
          ignore(
            collections.preview_update(Name("Parent"), parent=SetParent(parent)),
          )
        })
        assert_true(f.reason is InputError)
      }
      assert_true(requests.iter().all(req => req.meth is Get))
    },
  )
}

///|
async test "CollectionWriteOperation::submit completes unchanged rename and move without authorization" {
  let parent = collection_row("AAAA2345", "Parent")
  let before = collection_row("BBBB2345", "Child", parent="AAAA2345")
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100"
        | "/api/users/47/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [parent, before])
        "/api/users/47/collections/AAAA2345" =>
          send_collection_detail(conn, parent)
        "/api/users/47/collections/BBBB2345" =>
          send_collection_detail(conn, before)
        _ => fail("unexpected no-change request")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_update(
          Name("Child"),
          name=" Child ",
          parent=SetParent(Name("Parent")),
        )
      assert_false(plan.needs_write())
      let result = plan.operation().submit()
      assert_true(result.entries[0].outcome is NoCollectionChange)
      assert_true(result.library_version is None)
      assert_true(requests.iter().all(req => req.meth is Get))
    },
  )
}

///|
async test "Collections::preview_update rejects a collection without a positive object version" {
  let row = collection_row("AAAA2345", "Papers", version=0)
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=100")
      send_collection_fixture(conn, [row])
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let failure = expect_failure(() => {
        ignore(collections.preview_update(Name("Papers"), name="New"))
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "Collections::preview_create trims Unicode spaces and rejects Unicode-only blank names" {
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=100")
      send_collection_fixture(conn, [])
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let f = expect_failure(() => {
        ignore(collections.preview_create("\u00a0\u3000"))
      })
      assert_true(f.reason is InputError)
      assert_true(requests.is_empty())
      let plan = collections.preview_create("\u2003Papers\u00a0\u3000")
      assert_eq(plan.entries[0].name, "Papers")
    },
  )
}
