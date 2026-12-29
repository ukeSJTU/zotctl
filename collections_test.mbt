///|
test "CollectionKey::parse accepts Zotero keys and rejects path syntax" {
  assert_eq(@zotctl.CollectionKey::parse("ABCD2345").0, "ABCD2345")
  for invalid in ["../a/b/c", "ABCO2345", "ABCD1345", "abcd2345", "ABCD234"] {
    try @zotctl.CollectionKey::parse(invalid) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("accepted an invalid collection key")
    }
  }
}

///|
async test "Collections::get reads both exact library routes and preserves object identity" {
  let key = @zotctl.CollectionKey::parse("ABCD2345")
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      let (kind, id) = match req.path {
        "/api/users/0/collections/ABCD2345" => ("user", 47)
        "/api/groups/7/collections/ABCD2345" => ("group", 7)
        _ => fail("unexpected collection route")
      }
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "8",
      })
      let body =
        $|{"key":"ABCD2345","version":8,"library":{"type":"\{kind}","id":\{id}},"data":{"name":"Research","parentCollection":"RTTT2345","future":true}}
      conn.text.write(body)
    },
    (client, requests) => {
      let personal = client.personal_library().collections()
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      assert_true(requests.is_empty())
      let a = personal.get(key)
      let b = group.get(key)
      assert_true(a.library is Personal && b.library is Group(_))
      assert_eq(a.name, "Research")
      assert_eq(a.key.0, "ABCD2345")
      assert_eq(b.version.0, 8L)
      assert_eq(a.server_id.0, "groups-fixture")
      assert_eq(a.parent.map(k => k.0), Some("RTTT2345"))
      assert_true(a.raw is { "data": { "future": True, .. }, .. })
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Collections::list pages top-level and incremental responses using library version" {
  with_groups(
    (req, conn) => {
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      let (total, body) = match req.path {
        "/api/groups/7/collections/top?start=1&limit=1" => {
          let body =
            #|[{"key":"ABCD2345","version":8,"library":{"type":"group","id":7},"data":{"name":"Research","parentCollection":false}}]
          ("3", body)
        }
        "/api/users/0/collections?start=0&limit=20&since=19" => ("0", "[]")
        _ => fail("unexpected collection list route")
      }
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "19",
        "Total-Results": total,
      })
      conn.text.write(body)
    },
    (client, _) => {
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let page = group.list(top=true, start=1, limit=1)
      assert_eq(
        (page.start, page.limit, page.total, page.next_start),
        (1, Some(1), 3, Some(2)),
      )
      assert_eq(page.version.0, 19L)
      assert_eq(page.entries[0].version.0, 8L)
      assert_true(page.entries[0].parent is None)
      let empty = client.personal_library().collections().list(since=19L)
      assert_true(empty.entries.is_empty() && empty.next_start is None)
      assert_eq(empty.version.0, 19L)
    },
  )
}

///|
async test "Collections::children confirms live parent and accepts only direct children" {
  let key = @zotctl.CollectionKey::parse("ABCD2345")
  let mut details = 0
  with_groups(
    (req, conn) => {
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Zotero-Server-ID": "groups-fixture",
      }
      let body = if req.path == "/api/users/0/collections/ABCD2345" {
        details += 1
        headers["Last-Modified-Version"] = "8"
        (
          #|{"key":"ABCD2345","version":8,"library":{"type":"user","id":47},"data":{"name":"Research","parentCollection":false}}
        )
      } else {
        assert_eq(
          req.path,
          "/api/users/0/collections/ABCD2345/collections?start=0&limit=20",
        )
        headers["Last-Modified-Version"] = "10"
        headers["Total-Results"] = "1"
        if details == 1 {
          (
            #|[{"key":"CHLD2345","version":9,"library":{"type":"user","id":47},"data":{"name":"Child","parentCollection":"ABCD2345"}}]
          )
        } else {
          (
            #|[{"key":"CHLD2345","version":9,"library":{"type":"user","id":47},"data":{"name":"Not a child","parentCollection":false}}]
          )
        }
      }
      conn.send_response(200, "OK", extra_headers=headers)
      conn.text.write(body)
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let page = collections.children(Key(key))
      assert_eq(page.entries.map(c => c.key.0), ["CHLD2345"])
      assert_eq(page.version.0, 10L)
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/collections/ABCD2345", "/api/users/0/collections/ABCD2345/collections?start=0&limit=20",
        "/api/users/0/collections/ABCD2345",
      ])
      assert_true(
        expect_failure(() => ignore(collections.children(Key(key)))).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Collections::children refuses a page whose personal rows come from another actual user" {
  let anchor = collection_row("ABCD2345", "Research")
  let wrong = collection_row("CHLD2345", "Child", parent="ABCD2345", id=99)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" =>
          send_collection_detail(conn, anchor)
        "/api/users/0/collections/ABCD2345/collections?start=0&limit=20" =>
          send_collection_fixture(conn, [wrong])
        _ => fail("unexpected scope request")
      }
    },
    (client, _) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.children(Key(key)))).reason
        is LibraryMismatch,
      )
    },
  )
}

///|
async test "Collections::list rejects a trash row and requires headers even on empty pages" {
  let trash : Json = {
    "key": "ABCD2345",
    "version": 8,
    "library": { "type": "user", "id": 47 },
    "data": { "name": "Trash", "parentCollection": false, "deleted": true },
  }
  let mut next = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=20")
      next += 1
      match next {
        1 =>
          send_collection_fixture(conn, [
            collection_row("BBBB2345", "Live"),
            trash,
          ])
        2 => {
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Total-Results": "0",
          })
          conn.text.write("[]")
        }
        3 => {
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "10",
          })
          conn.text.write("[]")
        }
        _ => send_collection_fixture(conn, [], total=1)
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.list(start=-1))).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => ignore(collections.list(limit=0))).reason
        is InputError,
      )
      assert_true(requests.is_empty())
      for _ in 0..<4 {
        assert_true(
          expect_failure(() => ignore(collections.list())).reason
          is InvalidResponse,
        )
      }
    },
  )
}

///|
async test "Collections::get distinguishes an invalid instance header from a different instance" {
  let root = collection_row("ABCD2345", "Reading")
  let mut next = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections/ABCD2345")
      let id = if next == 0 {
        "groups-fixture, groups-fixture"
      } else {
        "different-fixture"
      }
      next += 1
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": id,
        "Last-Modified-Version": "8",
      })
      conn.text.write(root.stringify())
    },
    (client, _) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let collections = client.personal_library().collections()
      assert_true(
        expect_failure(() => ignore(collections.get(key))).reason
        is InvalidResponse,
      )
      assert_true(
        expect_failure(() => ignore(collections.get(key))).reason
        is InstanceChanged,
      )
    },
  )
}

///|
async test "Collections scoped reads keep each library prefix for every route" {
  with_groups(
    (req, conn) => {
      let (tail, kind, id) = if req.path.strip_prefix("/api/users/0")
        is Some(tail) {
        (tail, "user", 47)
      } else if req.path.strip_prefix("/api/groups/7") is Some(tail) {
        (tail, "group", 7)
      } else {
        fail("unexpected library")
      }
      match tail {
        "/collections?start=0&limit=20"
        | "/collections/top?start=0&limit=20"
        | "/collections/ABCD2345/collections?start=0&limit=20"
        | "/collections/ABCD2345/items?start=0&limit=20"
        | "/collections/ABCD2345/items/top?start=0&limit=20"
        | "/collections/ABCD2345/items/tags?start=0&limit=20"
        | "/collections/ABCD2345/items/top/tags?start=0&limit=20" =>
          send_collection_fixture(conn, [])
        "/collections/ABCD2345" =>
          send_collection_detail(
            conn,
            collection_row("ABCD2345", "Research", kind~, id~),
          )
        _ => fail("unexpected library collection path")
      }
    },
    (client, requests) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let group = @zotctl.GroupId::parse("7")
      for library in [client.personal_library(), client.group_library(group)] {
        let collections = library.collections()
        assert_eq(collections.children(Key(key)).version.0, 10L)
        for top in [false, true] {
          assert_eq(collections.list(top~).version.0, 10L)
          assert_eq(collections.items(Key(key), top~).version.0, 10L)
          assert_eq(collections.tags(Key(key), top~).version.0, 10L)
        }
      }
      assert_eq(requests.length(), 35)
    },
  )
}

///|
async test "Collections::get only interprets 404 from its bound instance as NotFound" {
  let cases = [
    None,
    Some("groups-fixture, groups-fixture"),
    Some("other-fixture"),
    Some("groups-fixture"),
  ]
  let mut next = 0
  with_groups(
    (_, conn) => {
      let headers : Map[@http.CaseInsensitiveString, String] = Map([])
      if cases[next] is Some(id) {
        headers["Zotero-Server-ID"] = id
      }
      next += 1
      conn.send_response(404, "Missing", extra_headers=headers)
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      for index, _ in cases {
        let f = expect_failure(() => ignore(collections.get(key)))
        assert_true(
          (index, f.reason)
          is ((0 | 1, InvalidResponse) | (2, InstanceChanged) | (3, NotFound)),
        )
        assert_eq(f.http_status, Some(404))
      }
    },
  )
}
