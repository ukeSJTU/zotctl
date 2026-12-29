///|
async test "Collections::get_if_modified binds object version and returns NotModified" {
  let key = @zotctl.CollectionKey::parse("ABCD2345")
  with_groups(
    (req, conn) => {
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "8",
      }
      match req.headers.get("If-Modified-Since-Version") {
        None => {
          assert_eq(req.path, "/api/users/0/collections/ABCD2345")
          conn.send_response(200, "OK", extra_headers=headers)
          let row =
            #|{"key":"ABCD2345","version":8,"library":{"type":"user","id":47},"data":{"name":"Research","parentCollection":false}}
          conn.text.write(row)
        }
        Some("8") => {
          assert_eq(req.path, "/api/users/47/collections/ABCD2345")
          conn.send_response(304, "Not Modified", extra_headers=headers)
        }
        _ => fail("wrong conditional object version")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let cached = collections.get(key)
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let bad_key = @zotctl.CollectionKey::parse("DIFF2345")
      assert_true(
        expect_failure(() => {
          ignore(collections.get_if_modified(bad_key, cached))
        }).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => ignore(group.get_if_modified(key, cached))).reason
        is LibraryMismatch,
      )
      assert_eq(requests.length(), 2)
      assert_true(collections.get_if_modified(key, cached) is NotModified)
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Collections::list_if_modified binds exact page and distinguishes since 200 from 304" {
  with_groups(
    (req, conn) => {
      assert_eq(
        req.path,
        "/api/groups/7/collections/top?start=0&limit=2&since=9",
      )
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "10",
        "Total-Results": "0",
      }
      match req.headers.get("If-Modified-Since-Version") {
        None => {
          conn.send_response(200, "OK", extra_headers=headers)
          conn.text.write("[]")
        }
        Some("10") =>
          conn.send_response(304, "Not Modified", extra_headers=headers)
        _ => fail("wrong conditional library version")
      }
    },
    (client, requests) => {
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let cached = group.list(top=true, limit=2, since=9L)
      assert_true(cached.entries.is_empty())
      assert_true(
        expect_failure(() => {
          ignore(
            group.list_if_modified(cached, top=true, start=1, limit=2, since=9L),
          )
        }).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => {
          ignore(group.list_if_modified(cached, top=true, limit=2))
        }).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => {
          ignore(group.list_if_modified(cached, limit=2, since=9L))
        }).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => {
          ignore(
            client
            .personal_library()
            .collections()
            .list_if_modified(cached, top=true, limit=2, since=9L),
          )
        }).reason
        is LibraryMismatch,
      )
      assert_eq(requests.length(), 2)
      assert_true(
        group.list_if_modified(cached, top=true, limit=2, since=9L)
        is NotModified,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Collections::list all warns on drift and is not a conditional request page" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(
            conn,
            [collection_row("AAAA2345", "First")],
            total=3,
          )
        "/api/users/0/collections?start=1&limit=2" =>
          send_collection_fixture(
            conn,
            [
              collection_row("AAAA2345", "First"),
              collection_row("BBBB2345", "Second"),
            ],
            total=4,
            version="11",
          )
        _ => fail("aggregate must not chase additions")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let page = collections.list(all=true)
      assert_eq(page.entries.map(row => row.key.0), ["AAAA2345", "BBBB2345"])
      assert_eq(
        (page.total, page.limit, page.next_start, page.version.0),
        (2, None, None, 11L),
      )
      assert_eq(page.warnings, ["LIBRARY_CHANGED"])
      assert_true(
        expect_failure(() => ignore(collections.list_if_modified(page))).reason
        is InputError,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Collections::get_if_modified rejects a 304 without its bound instance" {
  let row = collection_row("ABCD2345", "Research")
  with_groups(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is Some(_) {
        assert_eq(req.path, "/api/users/47/collections/ABCD2345")
        conn.send_response(304, "Not Modified")
      } else {
        assert_eq(req.path, "/api/users/0/collections/ABCD2345")
        send_collection_detail(conn, row)
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let cached = collections.get(key)
      let failure = expect_failure(() => {
        ignore(collections.get_if_modified(key, cached))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.http_status, Some(304))
    },
  )
}

///|
async test "Collections conditional caches cannot be sent to another instance" {
  let row = collection_row("ABCD2345", "Research")
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" => send_collection_detail(conn, row)
        "/api/users/0/collections?start=0&limit=20" =>
          send_collection_fixture(conn, [row])
        _ => fail("unexpected source request")
      }
    },
    (client, _) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let source = client.personal_library().collections()
      let object = source.get(key)
      let page = source.list()
      with_groups(
        (_, _) => fail("sent an out-of-instance conditional request"),
        (client, requests) => {
          let other = client.personal_library().collections()
          assert_true(
            expect_failure(() => ignore(other.get_if_modified(key, object))).reason
            is InstanceChanged,
          )
          assert_true(
            expect_failure(() => ignore(other.list_if_modified(page))).reason
            is InstanceChanged,
          )
          assert_eq(requests.map(req => req.path), ["/api/"])
        },
        instance="different-fixture",
      )
    },
  )
}

///|
async test "Collections::list_if_modified keeps the cached actual library even if entries are removed" {
  with_groups(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is None {
        assert_eq(req.path, "/api/users/0/collections?start=0&limit=20")
        send_collection_fixture(conn, [collection_row("ABCD2345", "Research")])
      } else {
        assert_eq(req.path, "/api/users/47/collections?start=0&limit=20")
        assert_eq(req.headers.get("If-Modified-Since-Version"), Some("10"))
        send_collection_fixture(
          conn,
          [collection_row("ABCD2345", "Wrong user", id=99)],
          version="11",
        )
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let cached = collections.list()
      ignore(cached.entries.pop())
      assert_true(
        expect_failure(() => ignore(collections.list_if_modified(cached))).reason
        is LibraryMismatch,
      )
    },
  )
}

///|
async test "Collections::list_if_modified returns a modified empty incremental page on HTTP 200" {
  let mut next = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections?start=0&limit=20&since=9")
      next += 1
      if next == 1 {
        assert_true(req.headers.get("If-Modified-Since-Version") is None)
        send_collection_fixture(conn, [], version="10")
      } else {
        assert_true(req.headers.get("If-Modified-Since-Version") is None)
        send_collection_fixture(conn, [], version="11")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let cached = collections.list(since=9L)
      guard collections.list_if_modified(cached, since=9L) is Modified(page) else {
        fail("empty 200 was treated as NotModified")
      }
      assert_true(page.entries.is_empty())
      assert_eq(page.version.0, 11L)
    },
  )
}

///|
async test "Collections conditional detail pins the positive personal ID without fallback" {
  let row = collection_row("ABCD2345", "Research")
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections/ABCD2345" =>
          if req.headers.get("If-Modified-Since-Version") is None {
            send_collection_detail(conn, row)
          } else {
            conn.send_response(304, "Wrong user", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Last-Modified-Version": "8",
            })
          }
        "/api/users/47/collections/ABCD2345" => {
          assert_eq(req.headers.get("If-Modified-Since-Version"), Some("8"))
          conn.send_response(400, "Not current user", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        }
        _ => fail("unexpected path")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let cached = collections.get(key)
      assert_eq(
        expect_failure(() => ignore(collections.get_if_modified(key, cached))).http_status,
        Some(400),
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/collections/ABCD2345", "/api/users/47/collections/ABCD2345",
      ])
    },
  )
}

///|
async test "Collections conditional list pins its positive personal ID without fallback" {
  with_groups(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is None {
        assert_eq(req.path, "/api/users/0/collections?start=0&limit=20")
        send_collection_fixture(conn, [collection_row("ABCD2345", "Research")])
      } else if req.path == "/api/users/47/collections?start=0&limit=20" {
        assert_eq(req.headers.get("If-Modified-Since-Version"), Some("10"))
        conn.send_response(400, "Not current user", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
        })
      } else {
        conn.send_response(304, "Wrong user", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": "10",
          "Total-Results": "1",
        })
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let cached = collections.list()
      assert_eq(
        expect_failure(() => ignore(collections.list_if_modified(cached))).http_status,
        Some(400),
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/collections?start=0&limit=20", "/api/users/47/collections?start=0&limit=20",
      ])
    },
  )
}

///|
async test "Collections conditional detail refetches an anonymous personal object without a condition" {
  let row = collection_row("ABCD2345", "Anonymous", id=0)
  let mut reads = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections/ABCD2345")
      reads += 1
      if req.headers.get("If-Modified-Since-Version") is Some(_) {
        conn.send_response(304, "Not Modified", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": "8",
        })
      } else {
        send_collection_detail(conn, row)
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let cached = collections.get(key)
      guard collections.get_if_modified(key, cached) is Modified(current) else {
        fail("anonymous cache reused without a verified body")
      }
      assert_eq(current.name, "Anonymous")
      assert_eq(reads, 2)
    },
  )
}

///|
async test "Collections conditional list without a personal anchor rejects an unsolicited 304" {
  let mut reads = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/collections?start=5&limit=1")
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      reads += 1
      if reads == 1 {
        send_collection_fixture(conn, [], total=3)
      } else {
        conn.send_response(304, "Unsolicited", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": "10",
          "Total-Results": "3",
        })
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let cached = collections.list(start=5, limit=1)
      let f = expect_failure(() => {
        ignore(collections.list_if_modified(cached, start=5, limit=1))
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(304))
      assert_eq(reads, 2)
    },
  )
}

///|
async test "Collections conditional detail rejects a missing, malformed or newer 304 version" {
  let row = collection_row("ABCD2345", "Research")
  let versions = [None, Some("-1"), Some("9"), Some("7")]
  let mut next = 0
  with_groups(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is None {
        send_collection_detail(conn, row)
      } else {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "groups-fixture",
        }
        if versions[next] is Some(version) {
          headers["Last-Modified-Version"] = version
        }
        next += 1
        conn.send_response(304, "Not Modified", extra_headers=headers)
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let cached = collections.get(key)
      for _ in 0..<3 {
        let f = expect_failure(() => {
          ignore(collections.get_if_modified(key, cached))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(304))
      }
      assert_true(collections.get_if_modified(key, cached) is NotModified)
    },
  )
}

///|
async test "Collections conditional page rejects 304 with an invalid version or incompatible total" {
  let cases = [
    ("11", Some("1")),
    ("10", None),
    ("10", Some("-1")),
    ("10", Some("2")),
    ("10", Some("1")),
  ]
  let mut next = 0
  with_groups(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is None {
        send_collection_fixture(conn, [
          collection_row("ABCD2345", "Research", kind="group", id=7),
        ])
      } else {
        let (version, total) = cases[next]
        next += 1
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": version,
        }
        if total is Some(value) {
          headers["Total-Results"] = value
        }
        conn.send_response(304, "Not Modified", extra_headers=headers)
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let page = collections.list()
      for _ in 0..<4 {
        let f = expect_failure(() => ignore(collections.list_if_modified(page)))
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(304))
      }
      assert_true(collections.list_if_modified(page) is NotModified)
    },
  )
}

///|
async test "Collections refuses zero-version conditions before any revalidation request" {
  let row = collection_row("ABCD2345", "New", kind="group", id=7, version=0)
  with_groups(
    (req, conn) => {
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      match req.path {
        "/api/groups/7/collections/ABCD2345" =>
          send_collection_detail(conn, row, version="0")
        "/api/groups/7/collections?start=0&limit=20" =>
          send_collection_fixture(conn, [row], version="0")
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let object = collections.get(key)
      let page = collections.list()
      assert_true(
        expect_failure(() => ignore(collections.get_if_modified(key, object))).reason
        is InputError,
      )
      assert_true(
        expect_failure(() => ignore(collections.list_if_modified(page))).reason
        is InputError,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Collections revalidates a previously anchored empty page on the same explicit user route" {
  let mut next = 0
  with_groups(
    (req, conn) => {
      next += 1
      match next {
        1 => {
          assert_eq(req.path, "/api/users/0/collections?start=0&limit=20")
          send_collection_fixture(conn, [collection_row("ABCD2345", "Research")])
        }
        2 => {
          assert_eq(req.path, "/api/users/47/collections?start=0&limit=20")
          assert_eq(req.headers.get("If-Modified-Since-Version"), Some("10"))
          send_collection_fixture(conn, [], version="11")
        }
        3 => {
          assert_eq(req.path, "/api/users/47/collections?start=0&limit=20")
          assert_eq(req.headers.get("If-Modified-Since-Version"), Some("11"))
          conn.send_response(304, "Not Modified", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
            "Total-Results": "0",
          })
        }
        _ => fail("unexpected cache request")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let initial = collections.list()
      guard collections.list_if_modified(initial) is Modified(empty) else {
        fail("expected a fresh empty page")
      }
      assert_true(empty.entries.is_empty())
      assert_true(collections.list_if_modified(empty) is NotModified)
    },
  )
}
