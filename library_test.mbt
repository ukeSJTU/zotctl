///|
fn libraries_path(start : Int32, limit : Int32) -> String {
  "/api/users/0/groups?start=\{start}&limit=\{limit}"
}

///|
async fn send_library_groups(
  conn : @http.ServerConnection,
  total : String,
  rows : Array[String],
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Total-Results": total,
    "Link": "</api/ignored>; rel=\"next\"",
  })
  conn.text.write("[" + rows.join(",") + "]")
}

///|
async test "Z001 Z011 Client::list_libraries pages the logical personal and group sequence" {
  with_groups(
    (req, conn) => {
      assert_eq(conn.read_all(), b"")
      match req.path {
        "/api/users/0/groups?start=0&limit=19" =>
          send_library_groups(conn, "0", [])
        "/api/users/0/groups?start=0&limit=1" =>
          send_library_groups(conn, "2147483646", [group_row("7", "5")])
        "/api/users/0/groups?start=2147483646&limit=20" =>
          send_library_groups(conn, "2147483646", [])
        _ => fail("unexpected library page request")
      }
    },
    (client, requests) => {
      let empty : @zotctl.LibraryList = client.list_libraries()
      assert_true(empty.entries is [Personal])
      assert_eq(empty.server_id.0, "groups-fixture")
      assert_eq(
        (empty.start, empty.limit, empty.total, empty.next_start),
        (0, Some(20), 1, None),
      )
      let personal = client.list_libraries(limit=1)
      assert_true(personal.entries is [Personal])
      assert_eq(
        (personal.start, personal.limit, personal.total, personal.next_start),
        (0, Some(1), 2147483647, Some(1)),
      )
      let group = client.list_libraries(
        start=personal.next_start.unwrap(),
        limit=1,
      )
      guard group.entries is [Group(entry)] else {
        fail("expected first group")
      }
      assert_eq(
        (entry.id.0, entry.version.0, entry.server_id.0),
        (7L, 5L, "groups-fixture"),
      )
      assert_eq(
        (group.start, group.limit, group.total, group.next_start),
        (1, Some(1), 2147483647, Some(2)),
      )
      let outside = client.list_libraries(start=2147483647)
      assert_true(outside.entries.is_empty())
      assert_eq(
        (outside.start, outside.limit, outside.total, outside.next_start),
        (2147483647, Some(20), 2147483647, None),
      )
      assert_eq(requests.map(req => req.path), [
        "/api/",
        libraries_path(0, 19),
        libraries_path(0, 1),
        libraries_path(0, 1),
        libraries_path(2147483646, 20),
      ])
      for i, req in requests {
        assert_true(req.meth is Get)
        for
          key in [
            "Authorization", "Cookie", "Zotero-API-Key", "Zotero-Write-Token", "If-Modified-Since-Version",
            "If-Unmodified-Since-Version", "If-None-Match", "If-Match", "If-Range",
            "If-Modified-Since", "If-Unmodified-Since", "Transfer-Encoding",
          ] {
          assert_true(req.headers.get(key) is None)
        }
        assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
        assert_eq(
          req.headers.get("Zotero-Server-ID"),
          if i == 0 {
            None
          } else {
            Some("groups-fixture")
          },
        )
        if i > 0 {
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        }
      }
    },
  )
}

///|
fn library_group_rows(start : Int32, count : Int32) -> Array[String] {
  Array::makei(count, i => group_row((start + i).to_string(), "1"))
}

///|
async test "Z011 Client::list_libraries all keeps first exact IDs and never widens the scan" {
  with_groups(
    (req, conn) => {
      assert_eq(conn.read_all(), b"")
      match req.path {
        "/api/users/0/groups?start=0&limit=100" =>
          send_library_groups(conn, "102", library_group_rows(1, 100))
        "/api/users/0/groups?start=100&limit=2" =>
          send_library_groups(conn, "203", [
            group_row("1", "99"),
            group_row("9007199254740993", "2"),
          ])
        _ => fail("scan widened or followed Link")
      }
    },
    (client, requests) => {
      let result = client.list_libraries(all=true)
      assert_eq(result.server_id.0, "groups-fixture")
      assert_eq(
        (result.start, result.limit, result.total, result.next_start),
        (0, None, 102, None),
      )
      assert_eq(result.entries.length(), 102)
      guard result.entries is [Personal, Group(first), .., Group(last)] else {
        fail("expected personal then distinct groups")
      }
      assert_eq(first.version.0, 1L)
      assert_true(first.raw.stringify().contains("\"version\":1"))
      assert_eq(first.name, last.name)
      assert_eq(last.id.0, 9007199254740993L)
      for i in 1..<101 {
        assert_true(result.entries[i] is Group(g) && g.id.0 == i.to_int64())
      }
      assert_eq(requests.map(req => req.path), [
        "/api/",
        libraries_path(0, 100),
        libraries_path(100, 2),
      ])
    },
  )
}

///|
async test "Z011 Client::list_libraries rejects explicit invalid bounds before discovery" {
  with_groups((_, _) => fail("unexpected group request"), (client, requests) => {
    for
      (start, limit, all) in [
        (Some(-1), None, false),
        (None, Some(0), false),
        (None, Some(-1), false),
        (Some(0), None, true),
        (None, Some(20), true),
      ] {
      let f = expect_failure(() => {
        ignore(client.list_libraries(start?, limit?, all~))
      })
      assert_true(f.reason is InputError)
      assert_eq(f.operation, "libraries.list")
      assert_true(f.item_key is None && f.http_status is None)
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z011 Client::list_libraries detects total overflow before reducing the scan bound" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/groups?start=0&limit=1" =>
          send_library_groups(conn, "2147483647", [group_row("1", "1")])
        "/api/users/0/groups?start=0&limit=100" =>
          send_library_groups(conn, "101", library_group_rows(1, 100))
        "/api/users/0/groups?start=100&limit=1" =>
          send_library_groups(conn, "2147483647", [group_row("101", "1")])
        _ => fail("unexpected overflow request")
      }
    },
    (client, requests) => {
      for all in [false, true] {
        let f = expect_failure(() => {
          ignore(
            client.list_libraries(all~, limit?=if all { None } else { Some(1) }),
          )
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.operation, "libraries.list")
        assert_eq(f.http_status, Some(200))
      }
      assert_eq(requests.map(req => req.path), [
        "/api/",
        libraries_path(0, 1),
        libraries_path(0, 100),
        libraries_path(100, 1),
      ])
    },
  )
}

///|
async test "Z011 Client::list_libraries ends at a shrinking total and retains already read groups" {
  for (second_total, count) in [("220", 100), ("2", 0)] {
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/users/0/groups?start=0&limit=100" =>
            send_library_groups(conn, "250", library_group_rows(1, 100))
          "/api/users/0/groups?start=100&limit=100" =>
            send_library_groups(
              conn,
              second_total,
              library_group_rows(101, count),
            )
          "/api/users/0/groups?start=200&limit=20" if count == 100 =>
            send_library_groups(conn, "221", library_group_rows(201, 20))
          _ => fail("scan continued beyond shrunken bound")
        }
      },
      (client, requests) => {
        let result = client.list_libraries(all=true)
        let total = if count == 100 { 221 } else { 101 }
        assert_eq(result.total, total)
        assert_eq(result.entries.length(), total)
        assert_true(result.entries[0] is Personal)
        for i in 1..<total {
          assert_true(result.entries[i] is Group(g) && g.id.0 == i.to_int64())
        }
        let expected = [
          "/api/",
          libraries_path(0, 100),
          libraries_path(100, 100),
        ]
        if count == 100 {
          expected.push(libraries_path(200, 20))
        }
        assert_eq(requests.map(req => req.path), expected)
      },
    )
  }
}

///|
async test "Z001 Z011 Client::list_libraries preserves lower failures and binding after an invalid later page" {
  for failure in ["duplicate", "instance", "root"] {
    let mut last_attempt = 0
    with_groups(
      (req, conn) => {
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        match req.path {
          "/api/users/0/groups?start=0&limit=100" =>
            send_library_groups(conn, "102", library_group_rows(1, 100))
          "/api/users/0/groups?start=100&limit=2" => {
            last_attempt += 1
            if failure == "duplicate" {
              send_library_groups(conn, "102", [
                group_row("101", "1"),
                group_row("101", "2"),
              ])
            } else {
              conn.send_response(503, "Synthetic", extra_headers={
                "Zotero-Server-ID": "other-fixture",
                "Retry-After": "0",
              })
            }
          }
          "/api/users/0/groups?start=0&limit=1" =>
            send_library_groups(conn, "0", [])
          _ => fail("unexpected route")
        }
      },
      (client, requests) => {
        let f = expect_failure(() => ignore(client.list_libraries(all=true)))
        if failure == "root" {
          assert_true(f.reason is ApiDisabled)
          assert_eq((f.operation, f.http_status), ("server_info", Some(403)))
          assert_eq(requests.map(req => req.path), ["/api/"])
        } else {
          if failure == "duplicate" {
            assert_true(f.reason is InvalidResponse)
            assert_eq(f.http_status, Some(200))
          } else {
            assert_true(f.reason is InstanceChanged)
            assert_eq(f.http_status, Some(503))
          }
          assert_eq(f.operation, "groups.list")
          assert_eq(last_attempt, 1)
          let after = client.list_libraries(limit=1)
          assert_true(after.entries is [Personal])
          assert_eq(after.server_id.0, "groups-fixture")
          assert_eq(requests.map(req => req.path), [
            "/api/",
            libraries_path(0, 100),
            libraries_path(100, 2),
            libraries_path(0, 1),
          ])
        }
      },
      root=if failure == "root" { 403 } else { 200 },
    )
  }
}
