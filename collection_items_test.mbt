///|
async test "Collections::items verifies child membership by reading its parent" {
  let key = @zotctl.CollectionKey::parse("ABCD2345")
  let root = collection_row(key.0, "Research")
  let book = collection_member("BBBB2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
  })
  let note = collection_member("CCCC2345", {
    "itemType": "note",
    "parentItem": "BBBB2345",
  })
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/users/0/collections/ABCD2345/items?start=0&limit=20" =>
          send_collection_fixture(conn, [note])
        "/api/users/0/collections/ABCD2345/items/top?start=0&limit=20" =>
          send_collection_fixture(conn, [book])
        "/api/users/0/items/BBBB2345" =>
          send_collection_detail(conn, book, version="9")
        _ => fail("unexpected member route")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let direct = collections.items(Key(key))
      assert_eq(direct.entries.map(item => item.key.0), ["CCCC2345"])
      assert_eq(direct.total, 1)
      assert_eq(direct.version.0, 10L)
      assert_true(
        requests.iter().any(req => req.path == "/api/users/0/items/BBBB2345"),
      )
      let top = collections.items(Key(key), top=true)
      assert_eq(top.entries.map(item => item.key.0), ["BBBB2345"])
    },
  )
}

///|
async test "Collections::items never exposes fallback rows after a collection disappears" {
  let key = @zotctl.CollectionKey::parse("ABCD2345")
  let root = collection_row(key.0, "Research")
  let leaked = collection_member("BBBB2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
  })
  let mut detail_requests = 0
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" => {
          detail_requests += 1
          if detail_requests == 1 {
            send_collection_detail(conn, root)
          } else {
            conn.send_response(404, "Missing", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
            })
          }
        }
        "/api/users/0/collections/ABCD2345/items?start=0&limit=20" =>
          send_collection_fixture(conn, [leaked])
        _ => fail("unexpected fallback route")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.items(Key(key)))).reason
        is VersionConflict,
      )
      assert_eq(requests.length(), 4)
      assert_true(
        expect_failure(() => ignore(collections.items(Key(key)))).reason
        is NotFound,
      )
      assert_eq(requests.length(), 5)
    },
  )
}

///|
async test "Collections::items recursively deduplicates before slicing the selected subtree" {
  let root = collection_row("ABCD2345", "Research", kind="group", id=7)
  let child = collection_row(
    "CHLD2345",
    "Child",
    parent="ABCD2345",
    kind="group",
    id=7,
  )
  let other = collection_row("ELSE2345", "Else", kind="group", id=7)
  let shared = collection_member(
    "BBBB2345",
    { "itemType": "book", "collections": ["ABCD2345", "CHLD2345"] },
    kind="group",
    id=7,
  )
  // Object member order must not affect cross-scope equality.
  let shared_reordered = collection_member(
    "BBBB2345",
    { "collections": ["ABCD2345", "CHLD2345"], "itemType": "book" },
    kind="group",
    id=7,
  )
  let unique = collection_member(
    "CCCC2345",
    { "itemType": "book", "collections": ["CHLD2345"] },
    kind="group",
    id=7,
  )
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [root, child, other])
        "/api/groups/7/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/groups/7/collections/CHLD2345" =>
          send_collection_detail(conn, child)
        "/api/groups/7/collections/ABCD2345/items/top?start=0&limit=100" =>
          send_collection_fixture(conn, [shared])
        "/api/groups/7/collections/CHLD2345/items/top?start=0&limit=100" =>
          send_collection_fixture(conn, [shared_reordered], total=2)
        "/api/groups/7/collections/CHLD2345/items/top?start=1&limit=1" =>
          send_collection_fixture(conn, [unique], total=2)
        _ => fail("unplanned recursive request: \{req.path}")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let page = collections.items(
        Path(["Research"]),
        top=true,
        recursive=true,
        start=1,
        limit=1,
      )
      assert_eq(page.entries.map(item => item.key.0), ["CCCC2345"])
      assert_eq(
        (page.total, page.start, page.limit, page.next_start),
        (2, 1, Some(1), None),
      )
      assert_eq(page.version.0, 10L)
    },
  )
}

///|
async test "Collections::items rejects the same key twice within one recursive scope" {
  let root = collection_row("ABCD2345", "Root")
  let first = collection_member("BBBB2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
  })
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [root])
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/users/0/collections/ABCD2345/items?start=0&limit=100"
        | "/api/users/0/collections/ABCD2345/items?start=1&limit=1" =>
          send_collection_fixture(conn, [first], total=2)
        _ => fail("unexpected recursive duplicate request")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      assert_true(
        expect_failure(() => ignore(collections.items(Key(key), recursive=true))).reason
        is InvalidResponse,
      )
      assert_true(
        requests
        .iter()
        .any(req => {
          req.path == "/api/users/0/collections/ABCD2345/items?start=1&limit=1"
        }),
      )
    },
  )
}

///|
async test "Collections::items rejects an entire scoped page with a forbidden row" {
  let root = collection_row("ABCD2345", "Research")
  let book = collection_member("BBBB2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
  })
  let annotation = collection_member("CCCC2345", {
    "itemType": "annotation",
    "parentItem": "BBBB2345",
  })
  let deleted = collection_member("DDDD2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
    "deleted": true,
  })
  let child = collection_member("EEEE2345", {
    "itemType": "note",
    "parentItem": "BBBB2345",
  })
  let unrelated = collection_member("FFFF2345", {
    "itemType": "book",
    "collections": ["DIFF2345"],
  })
  let cases = [
    (annotation, false),
    (deleted, false),
    (child, true),
    (unrelated, false),
  ]
  let mut next = 0
  with_groups(
    (req, conn) => {
      if req.path == "/api/users/0/collections/ABCD2345" {
        send_collection_detail(conn, root)
      } else {
        let (row, top) = cases[next]
        let scope = if top { "/top" } else { "" }
        assert_eq(
          req.path,
          "/api/users/0/collections/ABCD2345/items\{scope}?start=0&limit=20",
        )
        next += 1
        send_collection_fixture(conn, [book, row])
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      for (_, top) in cases {
        assert_true(
          expect_failure(() => ignore(collections.items(Key(key), top~))).reason
          is InvalidResponse,
        )
      }
      assert_eq(next, 4)
    },
  )
}

///|
async test "Collections::items rechecks the collection after additional parent lookups" {
  let root = collection_row("ABCD2345", "Reading")
  let book = collection_member("BBBB2345", {
    "itemType": "book",
    "collections": ["ABCD2345"],
  })
  let note = collection_member("CCCC2345", {
    "itemType": "note",
    "parentItem": "BBBB2345",
  })
  let mut gone = false
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" if gone =>
          conn.send_response(404, "Gone", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/users/0/collections/ABCD2345/items?start=0&limit=20" =>
          send_collection_fixture(conn, [note])
        "/api/users/0/items/BBBB2345" => {
          gone = true
          send_collection_detail(conn, book, version="9")
        }
        _ => fail("unexpected scoped request")
      }
    },
    (client, _) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.items(Key(key)))).reason
        is VersionConflict,
      )
    },
  )
}

///|
async test "Collections::items rejects a renamed ancestor after path selection" {
  let root = collection_row("ABCD2345", "Research")
  let child = collection_row("CHLD2345", "Child", parent="ABCD2345")
  let renamed = collection_row("ABCD2345", "Replaced", version=9)
  let mut queried = false
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [root, child])
        "/api/users/0/collections/ABCD2345" if queried =>
          send_collection_detail(conn, renamed, version="9")
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/users/0/collections/CHLD2345" =>
          send_collection_detail(conn, child)
        "/api/users/0/collections/CHLD2345/items?start=0&limit=20" => {
          queried = true
          send_collection_fixture(conn, [])
        }
        _ => fail("unexpected path-selection request")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => {
          ignore(collections.items(Path(["Research", "Child"])))
        }).reason
        is VersionConflict,
      )
      assert_true(queried)
    },
  )
}

///|
async test "Collections scoped verification does not treat an unbound 404 as proven deletion" {
  let mut read = false
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" if read =>
          conn.send_response(404, "Unbound")
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, collection_row("ABCD2345", "Research"))
        "/api/users/0/collections/ABCD2345/items?start=0&limit=20" => {
          read = true
          send_collection_fixture(conn, [])
        }
        _ => fail("unexpected scoped path")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let f = expect_failure(() => ignore(collections.items(Key(key))))
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(404))
      assert_true(read)
    },
  )
}

///|
async test "Collections recursive merge refuses different preserved numbers for the same item" {
  let root = collection_row("ABCD2345", "Root")
  let child = collection_row("CHLD2345", "Child", parent="ABCD2345")
  let source = fn(digits) {
    collection_member("BBBB2345", {
      "itemType": "book",
      "collections": ["ABCD2345", "CHLD2345"],
      "future": [{ "large": Json::number(9007199254740992.0, repr=digits) }],
    })
  }
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [root, child])
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/users/0/collections/CHLD2345" =>
          send_collection_detail(conn, child)
        "/api/users/0/collections/ABCD2345/items?start=0&limit=100" =>
          send_collection_fixture(conn, [source("9007199254740992")])
        "/api/users/0/collections/CHLD2345/items?start=0&limit=100" =>
          send_collection_fixture(conn, [source("9007199254740993")])
        _ => fail("unexpected precision fixture path")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      assert_true(
        expect_failure(() => ignore(collections.items(Key(key), recursive=true))).reason
        is InvalidResponse,
      )
    },
  )
}
