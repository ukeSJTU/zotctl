///|
async test "Collections::delete previews a live path without requesting permission" {
  let root = collection_row("AAAA2345", "Research")
  let child = collection_row("BBBB2345", "Papers", parent="AAAA2345")
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root, child])
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/BBBB2345" =>
          send_delete_detail(conn, fixture_id, child)
        "/api/users/47/collections/BBBB2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected deletion preview request: \{req.path}")
      }
    },
    (client, _, fixture_id) => {
      let plan = client
        .personal_library()
        .collections()
        .delete(Path(["Research", "Papers"]))
      assert_eq(plan.entries[0].key.0, "BBBB2345")
      assert_eq(plan.entries[0].version.0, 8L)
      assert_eq(plan.server_id.0, fixture_id)
      assert_eq(plan.library_version.0, 10L)
      assert_true(plan.incomplete)
    },
  )
}

///|
async test "Collections::delete enumerates only visible cascade and direct memberships including trashed items" {
  let root = collection_row("AAAA2345", "Research", kind="group", id=7)
  let child = collection_row(
    "BBBB2345",
    "Visible",
    parent="AAAA2345",
    kind="group",
    id=7,
  )
  let direct = collection_member(
    "ITEM2345",
    { "itemType": "book", "collections": ["AAAA2345"], "deleted": true },
    kind="group",
    id=7,
  )
  let indirect = collection_member(
    "NATE2345",
    { "itemType": "note", "parentItem": "ITEM2345" },
    kind="group",
    id=7,
  )
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root, child])
        "/api/groups/7/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/groups/7/collections/BBBB2345" =>
          send_delete_detail(conn, fixture_id, child)
        "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [direct, indirect])
        "/api/groups/7/collections/BBBB2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("requested an invisible row or authorized: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Research"))
      assert_true(plan.incomplete)
      assert_eq(plan.impact.length(), 2)
      assert_eq(plan.impact[0].key.0, "AAAA2345")
      assert_eq(plan.impact[0].member_keys[0].0, "ITEM2345")
      assert_eq(plan.impact[0].member_keys.length(), 1)
      assert_eq(plan.impact[1].key.0, "BBBB2345")
      assert_eq(plan.impact[1].path.iter().to_array(), ["Research", "Visible"])
      assert_eq(plan.impact[1].member_keys.length(), 0)
    },
  )
}

///|
async test "Collections::delete_many preserves input order and distinguishes duplicates from ancestor coverage" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let child = collection_row(
    "BBBB2345",
    "Child",
    parent="AAAA2345",
    kind="group",
    id=7,
  )
  let separate = collection_row("CCCC2345", "Other", kind="group", id=7)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root, child, separate])
        "/api/groups/7/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/groups/7/collections/BBBB2345" =>
          send_delete_detail(conn, fixture_id, child)
        "/api/groups/7/collections/CCCC2345" =>
          send_delete_detail(conn, fixture_id, separate)
        path if path.contains("/items?") =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected preview path: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete_many([
          Name("Child"),
          Name("Other"),
          Name("Root"),
          Path(["Root", "Child"]),
        ])
      assert_true(plan.batch)
      assert_eq(plan.entries.iter().map(entry => entry.key.0).to_array(), [
        "BBBB2345", "CCCC2345", "AAAA2345", "BBBB2345",
      ])
      assert_eq(plan.entries.iter().map(entry => entry.root.0).to_array(), [
        "AAAA2345", "CCCC2345", "AAAA2345", "AAAA2345",
      ])
      assert_eq(
        plan.entries.iter().map(entry => entry.duplicate_of).to_array(),
        [None, None, None, Some(0)],
      )
      assert_eq(plan.roots.iter().map(key => key.0).to_array(), [
        "CCCC2345", "AAAA2345",
      ])
      assert_eq(plan.impact.iter().map(row => row.key.0).to_array(), [
        "AAAA2345", "BBBB2345", "CCCC2345",
      ])
    },
  )
}

///|
async test "Collections::delete_many permits fifty inputs and rejects fifty-one before discovery" {
  let root = collection_row("AAAA2345", "Root")
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected preview path: \{req.path}")
      }
    },
    (client, requests, _) => {
      let collections = client.personal_library().collections()
      let failure = expect_failure(() => {
        ignore(collections.delete_many(Array::make(51, Name("Root"))))
      })
      assert_true(failure.reason is InputError)
      assert_true(requests.is_empty())
      let plan = collections.delete_many(Array::make(50, Name("Root")))
      assert_eq(plan.entries.length(), 50)
      assert_eq(plan.roots.length(), 1)
      assert_true(plan.batch)
    },
  )
}

///|
async test "Collections::delete rejects an empty member page when the selected collection disappeared" {
  let root = collection_row("AAAA2345", "Root")
  let vanished = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/users/47/collections/AAAA2345" if vanished.val =>
          conn.send_response(404, "Missing", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" => {
          vanished.val = true
          send_delete_page(conn, fixture_id, [])
        }
        _ => fail("unexpected preview request: \{req.path}")
      }
    },
    (client, _, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().collections().delete(Name("Root")))
      })
      assert_true(failure.reason is VersionConflict)
      assert_eq(failure.http_status, Some(404))
    },
  )
}

///|
async test "Collections::delete rejects a member omitted from a second affected collection that its record names" {
  let root = collection_row("AAAA2345", "Root")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345")
  let direct = collection_member("ITEM2345", {
    "itemType": "book",
    "collections": ["AAAA2345", "BBBB2345"],
  })
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root, child])
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/BBBB2345" =>
          send_delete_detail(conn, fixture_id, child)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [direct])
        "/api/users/47/collections/BBBB2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected preview request: \{req.path}")
      }
    },
    (client, _, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().collections().delete(Name("Root")))
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "CollectionDeletePreview preserves the original path even when caller-owned selector arrays are mutated" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections?collectionKey=AAAA2345") => {
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("10"))
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let path = ["Root"]
      let input : Array[@zotctl.CollectionSelector] = [Path(path)]
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete_many(input)
      path[0] = "Changed"
      input[0] = Name("Different")
      guard plan.entries[0].selector() is Path(copy) else {
        fail("original path was not retained")
      }
      assert_eq(copy, ["Root"])
      copy[0] = "Also changed"
      let result = plan
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(result.outcome is CollectionBatchCompleted)
      assert_eq(result.unknown_entries.length(), 0)
    },
  )
}

///|
async test "Collections::delete pins later tree pages to the discovered positive personal ID" {
  let target = collection_row("AAAA2345", "Root")
  let other = collection_row("BBBB2345", "Other")
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [target], total=2)
        "/api/users/47/collections?start=1&limit=1" =>
          send_delete_page(conn, fixture_id, [other], total=2)
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, target)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ =>
          conn.send_response(400, "Unexpected unpinned route", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
      }
    },
    (client, _, _) => {
      let plan = client.personal_library().collections().delete(Name("Root"))
      assert_eq(plan.personal_user_id, Some(47L))
      assert_eq(plan.roots[0].0, "AAAA2345")
    },
  )
}

///|
async test "Collections::delete rejects a visible tree with an object version above the library version" {
  let root = collection_row("AAAA2345", "Root")
  let impossible = collection_row("BBBB2345", "Unrelated", version=11)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root, impossible])
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let f = expect_failure(() => {
        ignore(client.personal_library().collections().delete(Name("Root")))
      })
      assert_true(f.reason is InvalidResponse)
    },
  )
}

///|
async test "Collections::delete models an apparently empty leaf whose hidden trashed child can be erased" {
  let root : Json = {
    "key": "AAAA2345",
    "version": 8,
    "library": { "type": "group", "id": 7 },
    "data": { "name": "Leaf", "parentCollection": false },
    "meta": { "numCollections": 0, "numItems": 0 },
  }
  let hidden : Json = {
    "key": "BBBB2345",
    "version": 8,
    "library": { "type": "group", "id": 7 },
    "data": {
      "name": "Hidden",
      "parentCollection": "AAAA2345",
      "deleted": true,
    },
  }
  let erased = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (Get, "/api/groups/7/collections/BBBB2345") =>
          if erased.val {
            conn.send_response(404, "Gone", extra_headers={
              "Zotero-Server-ID": fixture_id,
            })
          } else {
            send_delete_detail(conn, fixture_id, hidden)
          }
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections/AAAA2345") => {
          erased.val = true
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected hidden cascade request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let child = @zotctl.CollectionKey::parse("BBBB2345")
      let inaccessible = expect_failure(() => {
        ignore(collections.delete(Key(child)))
      })
      assert_true(inaccessible.reason is NotFound)
      let plan = collections.delete(Name("Leaf"))
      assert_true(plan.incomplete)
      assert_eq(plan.impact.length(), 1)
      assert_eq(plan.impact[0].member_keys.length(), 0)
      assert_false(
        requests.iter().any(req => req.meth is Post || req.meth is Delete),
      )
      assert_true(
        expect_failure(() => ignore(collections.get(child))).reason
        is InvalidResponse,
      )
      let receipt = plan
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(receipt.outcome is CollectionDeleted && receipt.incomplete)
      assert_true(
        expect_failure(() => ignore(collections.get(child))).reason is NotFound,
      )
    },
  )
}

///|
async test "Collections::delete rejects duplicate member keys across pages before any authorization" {
  let root = collection_row("AAAA2345", "Root")
  let direct = collection_member("ITEM2345", {
    "itemType": "book",
    "collections": ["AAAA2345"],
  })
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/users/47/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1"
        | "/api/users/47/collections/AAAA2345/items?start=1&limit=1&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [direct], total=2)
        _ => fail("unexpected paginated membership request: \{req.path}")
      }
    },
    (client, _, _) => {
      let f = expect_failure(() => {
        ignore(client.personal_library().collections().delete(Name("Root")))
      })
      assert_true(f.reason is InvalidResponse)
    },
  )
}

///|
async test "Collections::delete rejects an indirect member whose parent is absent from the complete classification scan" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let child = collection_member(
    "NATE2345",
    { "itemType": "note", "parentItem": "ITEM2345" },
    kind="group",
    id=7,
  )
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/groups/7/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [child])
        _ => fail("unexpected orphan-member request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let f = expect_failure(() => {
        ignore(
          client
          .group_library(@zotctl.GroupId::parse("7"))
          .collections()
          .delete(Name("Root")),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_true(requests.iter().all(req => req.meth is Get))
    },
  )
}

///|
async test "Collections::delete verifies an indirect member when its direct parent appears on a later page" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let child = collection_member(
    "NATE2345",
    { "itemType": "note", "parentItem": "ITEM2345" },
    kind="group",
    id=7,
  )
  let parent = collection_member(
    "ITEM2345",
    { "itemType": "book", "collections": ["AAAA2345"], "deleted": true },
    kind="group",
    id=7,
  )
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/groups/7/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [child], total=2)
        "/api/groups/7/collections/AAAA2345/items?start=1&limit=1&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [parent], total=2)
        _ => fail("unexpected paging request: \{req.path}")
      }
    },
    (client, _, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
      assert_eq(
        plan.impact[0].member_keys.iter().map(key => key.0).to_array(),
        ["ITEM2345"],
      )
    },
  )
}
