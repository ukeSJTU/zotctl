///|
async test "Collections::tree traverses paged roots and siblings in stable preorder" {
  with_groups(
    (req, conn) => {
      let rows = match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          [
            collection_row("SIBB2345", "Second", parent="RTTT2345"),
            collection_row("RTTT2345", "Root"),
          ]
        "/api/users/0/collections?start=2&limit=3" =>
          [
            collection_row("SIBA2345", "First", parent="RTTT2345"),
            collection_row("DEEP2345", "Deep", parent="SIBB2345"),
            collection_row("ELSE2345", "Else"),
          ]
        _ => fail("unexpected tree pagination")
      }
      send_collection_fixture(conn, rows, total=5)
    },
    (client, _) => {
      let tree = client.personal_library().collections().tree()
      assert_eq(tree.version.0, 10L)
      assert_eq(tree.entries.map(node => node.collection.key.0), [
        "RTTT2345", "SIBB2345", "DEEP2345", "SIBA2345", "ELSE2345",
      ])
      assert_eq(tree.entries.map(node => node.depth), [0, 1, 2, 1, 0])
      assert_eq(tree.entries[2].path, ["Root", "Second", "Deep"])
    },
  )
}

///|
async test "Collections::resolve matches literal names and complete paths without guessing" {
  let root = collection_row("RTTT2345", "Root")
  let first = collection_row("AAAA2345", "Twin", parent="RTTT2345")
  let second = collection_row("BBBB2345", "Twin", parent="RTTT2345")
  let slash = collection_row("CCCC2345", "A/B")
  with_groups(
    (req, conn) => {
      if req.path == "/api/users/0/collections?start=0&limit=100" {
        send_collection_fixture(conn, [root, first, second, slash])
      } else {
        let row = match req.path {
          "/api/users/0/collections/RTTT2345" => root
          "/api/users/0/collections/CCCC2345" => slash
          _ => fail("ambiguous selection read a detail")
        }
        conn.send_response(200, "OK", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": "8",
        })
        conn.text.write(row.stringify())
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      assert_eq(collections.resolve(Name("A/B")).key.0, "CCCC2345")
      assert_eq(collections.resolve(Path(["Root"])).key.0, "RTTT2345")
      assert_true(
        expect_failure(() => ignore(collections.resolve(Name("twin")))).reason
        is NotFound,
      )
      assert_true(
        expect_failure(() => ignore(collections.resolve(Path(["Root", ""])))).reason
        is InputError,
      )
      for
        selector in [
          @zotctl.CollectionSelector::Name("Twin"),
          Path(["Root", "Twin"]),
        ] {
        try collections.resolve(selector) catch {
          @zotctl.AmbiguousCollections(nodes) => {
            assert_eq(nodes.map(n => n.collection.key.0), [
              "AAAA2345", "BBBB2345",
            ])
            assert_eq(nodes.map(n => n.path), [
              ["Root", "Twin"],
              ["Root", "Twin"],
            ])
          }
          e => raise e
        } noraise {
          _ => fail("ambiguous selector was accepted")
        }
      }
    },
  )
}

///|
async test "Collections::tree rejects a duplicate, orphan, or cycle instead of reporting a partial tree" {
  let root = collection_row("ABCD2345", "Root")
  let duplicate = [root, root]
  let orphan = [root, collection_row("CHLD2345", "Orphan", parent="MISS2345")]
  let cycle = [
    root,
    collection_row("AAAA2345", "A", parent="BBBB2345"),
    collection_row("BBBB2345", "B", parent="AAAA2345"),
  ]
  let cases = [duplicate, orphan, cycle]
  let mut next = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=100")
      send_collection_fixture(conn, cases[next])
      next += 1
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      for _ in cases {
        assert_true(
          expect_failure(() => ignore(collections.tree())).reason
          is InvalidResponse,
        )
      }
      assert_eq(next, 3)
    },
  )
}

///|
async test "Collections::tree refuses pages from different library versions" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(
            conn,
            [collection_row("ABCD2345", "Root")],
            total=2,
          )
        "/api/users/0/collections?start=1&limit=1" =>
          send_collection_fixture(
            conn,
            [collection_row("CHLD2345", "Child", parent="ABCD2345")],
            total=2,
            version="11",
          )
        _ => fail("unexpected tree page")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.tree())).reason
        is VersionConflict,
      )
    },
  )
}
