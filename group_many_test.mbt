///|
fn keyed_page_path(
  library : String,
  start : Int32,
  limit : Int32,
  keys : String,
) -> String {
  "\{library}?start=\{start}&limit=\{limit}&sort=dateModified&direction=desc&itemKey=\{keys}"
}

///|
async test "Z018 Items::get_many selects explicit group items in first input order" {
  let selected = keyed_page_path(
    GROUP_A_ITEMS,
    0,
    100,
    "FILE2345,ABCD2345,NATE2345,ZZZZ2345",
  )
  let empty = keyed_page_path(GROUP_A_ITEMS, 0, 100, "ZZZZ2345")
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == selected {
        let book = group_page_book("ABCD2345", "Selected book")
        let child =
          #|{"key":"NATE2345","version":5,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","parentItem":"PARN2345"}}
        let extra =
          #|{"key":"EXTR2345","version":6,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","parentItem":"ABCD2345"}}
        let attachment =
          #|{"key":"FILE2345","version":3,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"attachment"}}
        group_list_page(
          conn,
          body="[\{book},\{extra},\{child},\{attachment}]",
          total="4",
        )
      } else {
        assert_eq(req.path, empty)
        group_list_page(conn)
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let report = items.get_many([
        "FILE2345", "abcd2345", "ABCD2345", "FILE2345", "NATE2345", " ABCD2345",
        "ZZZZ2345", "abcd2345", " ABCD2345",
      ])
      assert_eq(report.entries.map(entry => entry.index), [0, 1, 2, 4, 5, 6])
      assert_eq(report.entries.map(entry => entry.key), [
        "FILE2345", "abcd2345", "ABCD2345", "NATE2345", " ABCD2345", "ZZZZ2345",
      ])
      assert_true(
        report.entries.map(entry => entry.result)
        is [
          Found({ key: file, data: Attachment, .. }),
          InvalidKey,
          Found({ key: book, data: Bibliography(_), .. }),
          Found({ key: child, item_type: "note", .. }),
          InvalidKey,
          Missing,
        ] &&
        file.0 == "FILE2345" &&
        book.0 == "ABCD2345" &&
        child.0 == "NATE2345",
      )
      assert_true(report.server_id is Some(id) && id.0 == "groups-fixture")
      assert_true(report.version is Some(v) && v.0 == 9007199254740997L)
      assert_true(report.warnings.is_empty())
      let single = items.get_many(["ZZZZ2345"])
      assert_true(
        single.entries is [{ index: 0, key: "ZZZZ2345", result: Missing, }],
      )
      assert_true(single.server_id is Some(id) && id.0 == "groups-fixture")
      assert_true(single.version is Some(v) && v.0 == 9007199254740997L)
      assert_true(single.warnings.is_empty())
      assert_eq(requests.map(req => req.path), ["/api/", selected, empty])
    },
  )
}

///|
async test "Z018 Items::get_many routes the same key to each selected library on one client" {
  let personal = keyed_page_path(PERSONAL_ITEMS, 0, 100, "ABCD2345")
  let group_a = keyed_page_path(GROUP_A_ITEMS, 0, 100, "ABCD2345")
  let group_b = keyed_page_path(GROUP_B_ITEMS, 0, 100, "ABCD2345")
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let book = match req.path {
        path if path == personal =>
          item_detail_body("user", "0", "7", "Personal")
        path if path == group_a =>
          item_detail_body(
            "group", "9007199254740993", "9007199254740995", "Group A",
          )
        path if path == group_b =>
          item_detail_body("group", "7", "2", "Group B")
        _ => fail("unexpected library path")
      }
      group_list_page(conn, body="[\{book}]", total="1")
    },
    (client, requests) => {
      let items = client.personal_library().items()
      for
        (source, group_id, title, version) in [
          (items, None, "Personal", 7L),
          (
            group_a_items(client),
            Some(9007199254740993L),
            "Group A",
            9007199254740995L,
          ),
          (group_b_items(client), Some(7L), "Group B", 2L),
          (items, None, "Personal", 7L),
        ] {
        let report = source.get_many(["ABCD2345"])
        guard report.entries is [{ result: Found(item), .. }] else {
          fail("expected exact key to be found")
        }
        assert_true(
          match (item.library, group_id) {
            (Personal, None) => true
            (Group(id), Some(expected)) => id.0 == expected
            _ => false
          },
        )
        assert_true(item.data is Bibliography(book) && book.title == title)
        assert_eq(item.key.0, "ABCD2345")
        assert_eq(item.server_id.0, "groups-fixture")
        assert_eq(item.version.0, version)
        assert_true(report.server_id is Some(id) && id.0 == "groups-fixture")
        assert_true(report.version is Some(v) && v.0 == 9007199254740997L)
        assert_true(report.warnings.is_empty())
      }
      assert_eq(requests.map(req => req.path), [
        "/api/", personal, group_a, group_b, personal,
      ])
    },
  )
}

///|
fn group_many_batch_paths() -> (Array[String], String, String, String) raise {
  let keys = two_batches()
  assert_eq(keys.length(), 51)
  let first_filter = keys[:50].to_owned().join(",")
  let first = keyed_page_path(GROUP_A_ITEMS, 0, 100, first_filter)
  let second = keyed_page_path(GROUP_A_ITEMS, 0, 100, keys[50])
  (keys, first_filter, first, second)
}

///|
async test "Z018 Items::get_many holds the filtered page bound and reports version changes once" {
  let (keys, first_filter, first, second_batch) = group_many_batch_paths()
  let next = keyed_page_path(GROUP_A_ITEMS, 1, 1, first_filter)
  let selection = [keys[0], "bad", keys[0]]
  for i in 1..<keys.length() {
    selection.push(keys[i])
  }
  selection.push("bad")
  for
    (next_version, final_version, expected_version) in [
      ("9", "9", 9L),
      ("10", "10", 10L),
      ("9", "11", 11L),
      ("10", "11", 11L),
    ] {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        assert_eq(conn.read_all(), b"")
        if req.path == first {
          let original = group_page_book(keys[0], "First copy")
          group_list_page(
            conn,
            body="[\{original}]",
            total="2",
            version="9",
            link="</api/users/0/items>; rel=\"next\"",
          )
        } else if req.path == next {
          let duplicate = group_page_book(keys[0], "Later copy")
          group_list_page(
            conn,
            body="[\{duplicate}]",
            total="3",
            version=next_version,
          )
        } else {
          assert_eq(req.path, second_batch)
          group_list_page(conn, version=final_version)
        }
      },
      (client, requests) => {
        let report = group_a_items(client).get_many(selection)
        assert_eq(report.entries.length(), 52)
        assert_true(
          report.entries[:2]
          is [
            { index: 0, key, result: Found({ data: Bibliography(book), .. }), },
            { index: 1, key: "bad", result: InvalidKey, },
          ] &&
          key == keys[0] &&
          book.title == "First copy",
        )
        for i in 1..<keys.length() {
          let entry = report.entries[i + 1]
          assert_eq(entry.key, keys[i])
          assert_eq(entry.index, i + 2)
          assert_true(entry.result is Missing)
        }
        assert_true(report.server_id is Some(id) && id.0 == "groups-fixture")
        assert_true(report.version is Some(v) && v.0 == expected_version)
        assert_eq(
          report.warnings,
          if expected_version == 9L {
            []
          } else {
            ["LIBRARY_CHANGED"]
          },
        )
        assert_eq(requests.map(req => req.path), [
          "/api/", first, next, second_batch,
        ])
      },
    )
  }
}

///|
async test "Z018 Items::get_many keeps matches after shrink but discards a premature next-batch key" {
  let (keys, first_filter, first, second_batch) = group_many_batch_paths()
  let shrunk = keyed_page_path(GROUP_A_ITEMS, 2, 2, first_filter)
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == first {
        let book = group_page_book(keys[0], "Keep")
        let early = group_page_book(keys[50], "Wrong batch")
        group_list_page(conn, body="[\{early},\{book}]", total="4", version="9")
      } else if req.path == shrunk {
        group_list_page(conn, total="1", version="10")
      } else {
        assert_eq(req.path, second_batch)
        group_list_page(conn, version="10")
      }
    },
    (client, requests) => {
      let report = group_a_items(client).get_many(keys)
      assert_eq(report.entries.length(), 51)
      assert_true(
        report.entries[0].result is Found({ data: Bibliography(book), .. }) &&
        book.title == "Keep",
      )
      assert_true(report.entries[50].result is Missing)
      assert_true(report.version is Some(v) && v.0 == 10L)
      assert_eq(report.warnings, ["LIBRARY_CHANGED"])
      assert_eq(requests.map(req => req.path), [
        "/api/", first, shrunk, second_batch,
      ])
    },
  )
}

///|
async test "Z018 Items::get_many aborts without partial results on second batch failure" {
  let (keys, _, first, second_batch) = group_many_batch_paths()
  let extra_wrong_group = group_page_book(
    "EXTR2345",
    "private-body",
    id="9007199254740992",
  )
  let extra_valid = group_page_book("EXTR2345", "Unselected first copy")
  let extra_bad_parent =
    #|{"key":"EXTR2345","version":2,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"private-body","parentItem":"bad"}}
  for
    (status, total, version, body) in [
      (404, "0", "9", "private-body"),
      (412, "0", "9", "private-body"),
      (200, "0", "invalid", "[]"),
      (200, "1", "9", "[]"),
      (200, "1", "9", "[\{extra_wrong_group}]"),
      (200, "2", "9", "[\{extra_valid},\{extra_bad_parent}]"),
    ] {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        assert_eq(conn.read_all(), b"")
        if req.path == first {
          let book = group_page_book(keys[0], "Found before error")
          group_list_page(conn, body="[\{book}]", total="1", version="9")
        } else {
          assert_eq(req.path, second_batch)
          if status == 200 {
            group_list_page(conn, body~, total~, version~)
          } else {
            conn.send_response(status, "private-status")
            conn.text.write(body)
          }
        }
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(group_a_items(client).get_many(keys))
        })
        assert_list_failure(
          f,
          reason => {
            match status {
              404 => reason is HttpError
              412 => reason is InstanceChanged
              _ => reason is InvalidResponse
            }
          },
          "items.get_many",
          Some(status),
        )
        let diagnostic = "\{Repr(f)}"
        assert_false(diagnostic.contains(keys[0]))
        assert_false(diagnostic.contains(keys[50]))
        assert_false(diagnostic.contains("private-body"))
        assert_false(diagnostic.contains("private-status"))
        assert_eq(requests.map(req => req.path), ["/api/", first, second_batch])
      },
    )
  }
}

///|
async test "Z018 Items::get_many foreign 503 does not retry, cool down, or rebind" {
  let path = keyed_page_path(GROUP_A_ITEMS, 0, 100, "ABCD2345")
  let mut attempts = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, path)
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "private-status", extra_headers={
          "Zotero-Server-ID": "foreign",
          "Retry-After": "3600",
        })
        conn.text.write("private-body")
      } else {
        let book = group_page_book("ABCD2345", "Original instance")
        group_list_page(conn, body="[\{book}]", total="1")
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let f = expect_failure(() => ignore(items.get_many(["ABCD2345"])))
      assert_list_failure(
        f,
        reason => reason is InstanceChanged,
        "items.get_many",
        Some(503),
      )
      assert_true(f.retry_after_seconds is None)
      let diagnostic = "\{Repr(f)}"
      assert_false(diagnostic.contains("ABCD2345"))
      assert_false(diagnostic.contains("private-body"))
      assert_eq(requests.map(req => req.path), ["/api/", path])
      let report = @async.with_timeout(3000, () => items.get_many(["ABCD2345"]))
      assert_true(
        report.entries is [{ result: Found(item), .. }] &&
        item.server_id.0 == "groups-fixture",
      )
      assert_eq(requests.map(req => req.path), ["/api/", path, path])
    },
  )
}

///|
async test "Z018 Items::get_many retries only the current filtered page on same-instance 503" {
  let keys = ["ABCD2345", "BBBB2345"]
  let first = keyed_page_path(GROUP_A_ITEMS, 0, 100, "ABCD2345,BBBB2345")
  let next = keyed_page_path(GROUP_A_ITEMS, 1, 1, "ABCD2345,BBBB2345")
  let mut later_attempts = 0
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == first {
        let book = group_page_book("ABCD2345", "First")
        group_list_page(conn, body="[\{book}]", total="2")
      } else {
        assert_eq(req.path, next)
        later_attempts += 1
        if later_attempts == 1 {
          conn.send_response(503, "Retry", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Retry-After": "0",
          })
        } else {
          let book = group_page_book("BBBB2345", "Second")
          group_list_page(conn, body="[\{book}]", total="2")
        }
      }
    },
    (client, requests) => {
      let report = group_a_items(client).get_many(keys)
      assert_true(
        report.entries is [{ result: Found(a), .. }, { result: Found(b), .. }] &&
        a.key.0 == "ABCD2345" &&
        b.key.0 == "BBBB2345",
      )
      assert_true(report.warnings.is_empty())
      assert_eq(requests.map(req => req.path), ["/api/", first, next, next])
    },
  )
}

///|
async test "Z018 Items::get_many preserves discovery failure and never sends the list request" {
  with_groups(
    (_, _) => fail("unexpected list after discovery failure"),
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(group_a_items(client).get_many(["ABCD2345"]))
      })
      assert_list_failure(
        f,
        reason => reason is ApiDisabled,
        "server_info",
        Some(403),
      )
      assert_false("\{Repr(f)}".contains("ABCD2345"))
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}
