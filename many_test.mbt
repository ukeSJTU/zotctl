///|
async test "Z017 explicit keys preserve first positions and exclude unsolicited children" {
  with_items(
    (req, conn) => {
      assert_true(req.meth is Get && req.path.has_prefix("/api/users/0/items?"))
      assert_true(
        req.path.contains("itemKey=FILE2222,ABCD2345,NATE2222,ZZZZ2222"),
      )
      assert_true(
        req.headers.get("Authorization") is None &&
        req.headers.get("Zotero-API-Key") is None,
      )
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
      page(
        conn,
        [
          volume("ABCD2345", "Smith", "2024"),
          record("NATE2222", { "itemType": "note", "parentItem": "ABCD2345" }),
          record("EXTR2222", { "itemType": "note", "parentItem": "ABCD2345" }),
          record("FILE2222", { "itemType": "attachment" }),
        ],
        4,
      )
    },
    (items, requests) => {
      let r = items.get_many([
        "FILE2222", "bad", "ABCD2345", "FILE2222", "NATE2222", "ZZZZ2222", "bad",
      ])
      assert_eq(r.entries.map(e => e.index), [0, 1, 2, 4, 5])
      assert_eq(r.entries.map(e => e.key), [
        "FILE2222", "bad", "ABCD2345", "NATE2222", "ZZZZ2222",
      ])
      assert_true(
        r.entries.map(e => e.result)
        is [
          Found({ data: Attachment, .. }),
          InvalidKey,
          Found({ data: Bibliography(_), .. }),
          Found({ item_type: "note", .. }),
          Missing,
        ],
      )
      assert_true(r.server_id is Some(id) && id.0 == "fixture-01")
      assert_true(r.version is Some(v) && v.0 == 9L)
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Z017 malformed keys alone never discover a service" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    let r = items.get_many(["abcd2345", " ABCD2345", "bad", "bad"])
    assert_true(r.server_id is None && r.version is None)
    assert_true(
      r.entries.map(e => e.result) is [InvalidKey, InvalidKey, InvalidKey],
    )
    assert_true(requests.is_empty())
  })
}

///|
async test "Z017 empty explicit selection is rejected locally" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    assert_true(
      expect_failure(() => ignore(items.get_many([]))).reason is InputError,
    )
    assert_true(requests.is_empty())
  })
}

///|
async test "Z017 batch scope ignores premature keys and detects version changes" {
  let keys = two_batches()
  let first = keys[:50].to_owned().join(",")
  with_items(
    (req, conn) => {
      if req.path.contains("itemKey=" + first) {
        assert_false(req.path.contains(keys[50]))
        page(
          conn,
          [volume(keys[50], "Early", "2024"), volume(keys[0], "Smith", "2024")],
          2,
        )
      } else {
        assert_true(req.path.contains("itemKey=" + keys[50]))
        page(conn, [], 0, version=10)
      }
    },
    (items, requests) => {
      let r = items.get_many(keys)
      assert_eq(requests.length(), 3)
      assert_eq(r.entries.length(), 51)
      assert_true(
        r.entries[0].result is Found(_) && r.entries[50].result is Missing,
      )
      assert_true(r.version is Some(v) && v.0 == 10L)
      assert_eq(r.warnings, ["LIBRARY_CHANGED"])
    },
  )
}

///|
async test "Z017 key filter persists across shrinking pages without losing matches" {
  with_items(
    (req, conn) => {
      assert_true(req.path.contains("itemKey=ABCD2345,FILE2222"))
      if req.path.contains("start=0") {
        page(conn, [volume("ABCD2345", "A", "2024")], 2)
      } else {
        page(conn, [], 0, version=10)
      }
    },
    (items, requests) => {
      let r = items.get_many(["ABCD2345", "FILE2222"])
      assert_true(r.entries.map(e => e.result) is [Found(_), Missing])
      assert_eq(r.warnings, ["LIBRARY_CHANGED"])
      assert_eq(requests.length(), 3)
    },
  )
}

///|
fn two_batches() -> Array[String] {
  Array::makei(51, i => {
    "KEYS22" + (i / 8 + 2).to_string() + (i % 8 + 2).to_string()
  })
}

///|
async test "Z017 get_many aborts on second batch errors" {
  let keys = two_batches()
  for status in [404, 412, 200] {
    with_items(
      (req, conn) => {
        if req.path.contains(keys[50]) {
          conn.send_response(status, "Test")
        } else {
          page(conn, [], 0)
        }
      },
      (items, requests) => {
        let f = expect_failure(() => ignore(items.get_many(keys)))
        assert_eq(f.http_status, Some(status))
        match status {
          404 => assert_true(f.reason is HttpError)
          412 => assert_true(f.reason is InstanceChanged)
          _ => assert_true(f.reason is InvalidResponse)
        }
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Z017 singleton batch keeps first object across pages" {
  with_items(
    (req, conn) => {
      assert_true(req.path.contains("itemKey=ABCD2345"))
      if req.path.contains("start=0") {
        page(conn, [volume("ABCD2345", "Smith", "2024")], 2)
      } else {
        page(conn, [record("ABCD2345", { "itemType": "attachment" })], 2)
      }
    },
    (items, _) => {
      let r = items.get_many(["ABCD2345"])
      assert_true(
        r.entries is [{ result: Found({ item_type: "book", .. }), .. }],
      )
    },
  )
}
