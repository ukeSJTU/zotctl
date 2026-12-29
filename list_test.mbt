///|
async test "Z017 regular item page retains mixed types and advances by actual count" {
  with_items(
    (req, conn) => {
      assert_true(req.meth is Get && req.path.has_prefix("/api/users/0/items?"))
      for field in ["start=2", "limit=5", "sort=dateModified", "direction=desc"] {
        assert_true(req.path.contains(field))
      }
      assert_false(req.path.contains("since="))
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      page(
        conn,
        [
          record("NATE2222", { "itemType": "note", "parentItem": "ABCD2345" }),
          record("FILE2222", { "itemType": "attachment" }),
        ],
        10,
      )
    },
    (items, requests) => {
      let p = items.list(start=2, limit=5)
      assert_eq(p.entries.map(i => i.key.0), ["NATE2222", "FILE2222"])
      assert_eq(p.start, 2)
      assert_eq(p.limit, Some(5))
      assert_eq(p.total, 10)
      assert_eq(p.next_start, Some(4))
      assert_eq(p.version.0, 9L)
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Z023 top is a protocol scope, independent attachments stay visible" {
  with_items(
    (req, conn) => {
      assert_true(req.path.has_prefix("/api/users/0/items/top?"))
      for
        field in [
          "start=0", "limit=20", "q=C%2B%2B", "qmode=titleCreatorYear", "sort=title",
          "direction=asc",
        ] {
        assert_true(req.path.contains(field))
      }
      page(
        conn,
        [
          record("FILE2222", { "itemType": "attachment" }),
          volume("ABCD2345", "Smith", "2024"),
        ],
        2,
      )
    },
    (items, _) => {
      let p = items.list(top=true, keyword="C++", sort="title")
      assert_eq(p.next_start, None)
      assert_true(
        p.entries is [{ data: Attachment, .. }, { data: Bibliography(_), .. }],
      )
    },
  )
}

///|
async test "Z017 since is an ordinary incremental query even for empty pages" {
  for since in [0L, 4294967296L] {
    with_items(
      (req, conn) => {
        assert_true(req.path.contains("since=" + since.to_string()))
        assert_true(req.headers.get("If-Modified-Since-Version") is None)
        page(conn, [], 0)
      },
      (items, _) => {
        let p = items.list(since~)
        assert_eq(p.version.0, 9L)
        assert_eq(p.total, 0)
        assert_true(p.entries.is_empty() && p.next_start is None)
      },
    )
  }
}

///|
async test "Z017 same empty page accepts equivalent direction and sends library validator" {
  with_items(
    (req, conn) => {
      if req.headers.get("If-Modified-Since-Version") is Some(v) {
        assert_eq(v, "9")
        conn.send_response(304, "Not Modified")
      } else {
        page(conn, [], 0)
      }
    },
    (items, requests) => {
      let p = items.list(sort="title")
      assert_true(
        items.list_if_modified(p, sort="title", direction="asc") is NotModified,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Z017 cached identity includes sort field, scope, text, since and page bounds" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    let p = items.list(sort="title")
    assert_true(
      expect_failure(() => ignore(items.list_if_modified(p, sort="creator"))).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", direction="desc"))
      }).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", top=true))
      }).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", keyword="q"))
      }).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", since=0L))
      }).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", start=1))
      }).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, sort="title", limit=1))
      }).reason
      is InputError,
    )
    assert_eq(requests.length(), 2)
  })
}

///|
async test "Z017 reject zero validator without contacting resource" {
  with_items((_, conn) => page(conn, [], 0, version=0), (items, requests) => {
    let p = items.list()
    assert_true(
      expect_failure(() => ignore(items.list_if_modified(p))).reason
      is InputError,
    )
    assert_eq(requests.length(), 2)
  })
}

///|
async test "Z017 cross-client cache can only revalidate against its own instance" {
  with_items((_, conn) => page(conn, [], 0), (source, _) => {
    let p = source.list()
    for id in ["fixture-01", "another"] {
      with_items(
        (_, conn) => page(conn, [], 0, version=10),
        (items, requests) => {
          if id == "another" {
            assert_true(
              expect_failure(() => ignore(items.list_if_modified(p))).reason
              is InstanceChanged,
            )
            assert_eq(requests.length(), 1)
          } else {
            guard items.list_if_modified(p) is Modified(updated) else {
              fail("expected 200")
            }
            assert_eq(updated.version.0, 10L)
          }
        },
        id~,
      )
    }
  })
}

///|
async test "Z017 invalid page arguments fail before discovery" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    assert_true(
      expect_failure(() => ignore(items.list(start=-1))).reason is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.list(limit=0))).reason is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.list(since=-1L))).reason is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.list(sort="no"))).reason is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.list(direction="no"))).reason
      is InputError,
    )
    assert_true(requests.is_empty())
  })
}

///|
async test "Z017 all scans short pages without merging children, clamps and deduplicates" {
  with_items(
    (req, conn) => {
      assert_true(
        req.path.contains("since=1") && req.path.contains("/items/top?"),
      )
      let a = record("FILE2222", { "itemType": "attachment" })
      if req.path.contains("start=0") {
        page(conn, [a], 3)
      } else {
        assert_true(req.path.contains("start=1"))
        page(conn, [a, volume("ABCD2345", "Smith", "2024")], 5, version=10)
      }
    },
    (items, requests) => {
      let p = items.list(all=true, top=true, since=1L)
      assert_eq(p.entries.map(i => i.key.0), ["FILE2222", "ABCD2345"])
      assert_eq(p.warnings, ["LIBRARY_CHANGED"])
      assert_eq(p.total, 2)
      assert_eq(p.version.0, 10L)
      assert_true(p.limit is None && p.next_start is None)
      assert_true(
        expect_failure(() => {
          ignore(items.list_if_modified(p, top=true, since=1L))
        }).reason
        is InputError,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Z017 all conflicts even with explicit default bounds" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    assert_true(
      expect_failure(() => ignore(items.list(all=true, start=0))).reason
      is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.list(all=true, limit=20))).reason
      is InputError,
    )
    assert_true(requests.is_empty())
  })
}

///|
async test "Z017 reject bad parent on every single page before any ancestor request" {
  for parent in ["bad", "FILE2222"] {
    with_items(
      (_, conn) => {
        page(
          conn,
          [record("FILE2222", { "itemType": "note", "parentItem": parent })],
          1,
        )
      },
      (items, requests) => {
        let f = expect_failure(() => ignore(items.list()))
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.operation, "items.list")
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z017 malformed pages including empty and stalled pages are never usable" {
  for
    (total, version, body) in [
      (None, Some("9"), "[]"),
      (Some("0"), None, "[]"),
      (Some("0"), Some("x"), "[]"),
      (Some("1"), Some("9"), "[]"),
      (Some("1"), Some("9"), "[{}]"),
      (Some("1"), Some("9"), "{}"),
    ] {
    with_items(
      (_, conn) => {
        let h : Map[@http.CaseInsensitiveString, String] = Map([])
        if total is Some(t) {
          h["Total-Results"] = t
        }
        if version is Some(v) {
          h["Last-Modified-Version"] = v
        }
        conn.send_response(200, "OK", extra_headers=h)
        conn.text.write(body)
      },
      (items, _) => {
        assert_true(
          expect_failure(() => ignore(items.list())).reason is InvalidResponse,
        )
      },
    )
  }
}

///|
async test "Z017 conditional instance conflict beats retry or not modified" {
  for status in [304, 503, 200] {
    with_items(
      (req, conn) => {
        if req.headers.get("If-Modified-Since-Version") is None {
          page(conn, [], 0)
        } else {
          conn.send_response(status, "Conflict", extra_headers={
            "Zotero-Server-ID": "foreign",
          })
        }
      },
      (items, requests) => {
        let cache = items.list()
        assert_true(
          expect_failure(() => ignore(items.list_if_modified(cache))).reason
          is InstanceChanged,
        )
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Z017 ordinary page rejects search cache and retains duplicate records" {
  with_items(
    (_, conn) => {
      let v = volume("ABCD2345", "Smith", "2024")
      page(conn, [v, v], 2)
    },
    (items, requests) => {
      let p = items.list()
      assert_eq(p.entries.length(), 2)
      let cache = items.search(@zotctl.ItemQuery::new())
      assert_true(
        expect_failure(() => ignore(items.list_if_modified(cache))).reason
        is InputError,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Z017 invalid direction cannot stand in for a cached since filter" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    let p = items.list(since=0L)
    assert_true(
      expect_failure(() => {
        ignore(items.list_if_modified(p, direction="desc&since=0"))
      }).reason
      is InputError,
    )
    assert_eq(requests.length(), 2)
  })
}

///|
async test "Z017 beyond last page retains library version and total" {
  with_items((_, conn) => page(conn, [], 4), (items, _) => {
    let p = items.list(start=9)
    assert_true(p.entries.is_empty() && p.next_start is None)
    assert_eq(p.version.0, 9L)
    assert_eq(p.total, 4)
  })
}

///|
async test "Z017 personal list rejects an otherwise valid group item" {
  let raw = @json.parse(item_detail_body("group", "7", "7", "Group book"))
  with_items(
    (req, conn) => {
      assert_true(req.path.has_prefix("/api/users/0/items?"))
      page(conn, [raw], 1)
    },
    (items, requests) => {
      let f = expect_failure(() => ignore(items.list(limit=1)))
      assert_true(f.reason is InvalidResponse && f.http_status == Some(200))
      assert_eq(f.operation, "items.list")
      assert_eq(requests.length(), 2)
    },
  )
}
