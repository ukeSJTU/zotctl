///|
fn record(key : String, data : Json) -> Json {
  {
    "key": key,
    "version": 1,
    "library": { "type": "user", "id": 0 },
    "data": data,
  }
}

///|
fn volume(
  key : String,
  name : String,
  year : String,
  doi~ : String = "",
) -> Json {
  record(key, {
    "itemType": "book",
    "title": key,
    "date": year,
    "creators": [{ "creatorType": "author", "lastName": name }],
    "DOI": doi,
  })
}

///|
async fn page(
  conn : @http.ServerConnection,
  values : Array[Json],
  total : Int32,
  version~ : Int32 = 9,
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Total-Results": total.to_string(),
    "Last-Modified-Version": version.to_string(),
  })
  conn.text.write(Json::array(values).stringify())
}

///|
async test "Z017 merge two pages before author-year pagination" {
  let query = @zotctl.ItemQuery::new(author="Smith", year="2024")
  for start in [0, 1, 2] {
    with_items(
      (req, conn) => {
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        assert_true(
          req.meth is Get && req.path.has_prefix("/api/users/0/items?"),
        )
        assert_true(
          req.path.contains("sort=dateModified") &&
          req.path.contains("direction=desc"),
        )
        assert_false(req.path.contains("q="))
        if req.path.contains("start=0") {
          page(
            conn,
            [
              record("NATE2222", {
                "itemType": "note",
                "parentItem": "ABCD2345",
              }),
              record("FILE2222", { "itemType": "attachment" }),
              volume("EFGH5678", "Smith", "2024", doi="10.1/second"),
              volume("ZZZZ2222", "Smith", "2023"),
            ],
            7,
          )
        } else {
          assert_true(
            req.path.contains("start=4") && req.path.contains("limit=3"),
          )
          page(
            conn,
            [
              volume("ABCD2345", "Smith", "2024"),
              volume("EFGH5678", "Smith", "1999"),
              volume("BBBB2222", "White", "2024"),
            ],
            7,
          )
        }
      },
      (items, requests) => {
        let result = items.search(query, start~, limit=1)
        assert_eq(requests.length(), 3)
        assert_eq(result.total, 2)
        assert_eq(result.version.0, 9L)
        assert_eq(result.server_id.0, "fixture-01")
        let keys = result.entries.map(i => i.key.0)
        if start == 0 {
          assert_eq(keys, ["ABCD2345"])
          assert_eq(result.next_start, Some(1))
          assert_eq(result.sources["ABCD2345"], ["NATE2222", "ABCD2345"])
        } else if start == 1 {
          assert_eq(keys, ["EFGH5678"])
          assert_eq(result.next_start, None)
          assert_eq(result.sources["EFGH5678"], ["EFGH5678"])
        } else {
          assert_eq(keys, [])
          assert_eq(result.next_start, None)
        }
        assert_eq(result.sources.length(), keys.length())
      },
    )
  }
}

///|
async test "Z017 malformed page is never an empty result" {
  for
    (total, version, body) in [
      ("1", "2", "[]"),
      ("0", "2", "[{}]"),
      ("0", "+1", "[]"),
      ("-1", "1", "[]"),
      ("0", "2", "{}"),
      ("0", "2", "bad"),
      ("0", "", "[]"),
      ("", "2", "[]"),
    ] {
    with_items(
      (_, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        if !total.is_empty() {
          headers["Total-Results"] = total
        }
        if !version.is_empty() {
          headers["Last-Modified-Version"] = version
        }
        conn.send_response(200, "OK", extra_headers=headers)
        conn.text.write(body)
      },
      (items, _) => {
        let f = expect_failure(() => {
          ignore(items.search(@zotctl.ItemQuery::new()))
        })
        assert_true(f.reason is InvalidResponse && f.http_status == Some(200))
      },
    )
  }
}

///|
async test "Z017 shrinking and growing pages stop with a warning" {
  for changed in [0, 10] {
    with_items(
      (req, conn) => {
        if req.path.contains("start=0") {
          page(conn, [volume("ABCD2345", "A", "2024")], 2)
        } else {
          assert_true(
            req.path.contains("start=1") && req.path.contains("limit=1"),
          )
          page(
            conn,
            if changed == 0 {
              []
            } else {
              [volume("ABCD2345", "A", "2024")]
            },
            changed,
            version=10,
          )
        }
      },
      (items, requests) => {
        let p = items.search(@zotctl.ItemQuery::new())
        assert_eq(p.total, 1)
        assert_eq(p.version.0, 10L)
        assert_eq(p.warnings, ["LIBRARY_CHANGED"])
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Z017 child-only hits resolve ancestors without inventing sources" {
  with_items(
    (req, conn) => {
      if req.path.contains("?") {
        page(
          conn,
          [
            record("ANNA2345", {
              "itemType": "annotation",
              "parentItem": "FILE2345",
            }),
            record("FILE2345", {
              "itemType": "attachment",
              "parentItem": "ABCD2345",
            }),
          ],
          2,
        )
      } else {
        assert_eq(req.path, "/api/users/0/items/ABCD2345")
        book(req, conn)
      }
    },
    (items, requests) => {
      let p = items.search(@zotctl.ItemQuery::new())
      assert_eq(p.entries.map(i => i.key.0), ["ABCD2345"])
      assert_eq(p.sources.get("ABCD2345"), Some(["ANNA2345", "FILE2345"]))
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Z017 rejects invalid parents and cyclic item links" {
  for parent in [Json::string("bad"), Json::number(2), Json::string("ABCD2345")] {
    with_items(
      (_, conn) => {
        page(
          conn,
          [record("ABCD2345", { "itemType": "note", "parentItem": parent })],
          1,
        )
      },
      (items, requests) => {
        let f = expect_failure(() => {
          ignore(items.search(@zotctl.ItemQuery::new()))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z017 normalize author whitespace and ASCII case, not accents or roles" {
  let names = ["Åsa Smith", "åsa smith", "Åsa smith"]
  let values = [volume("ABCD2345", "SmiTH", "2024")]
  for i, name in names {
    values.push(
      record(["AAAA2222", "BBBB2222", "CCCC2222"][i], {
        "itemType": "book",
        "creators": [
          {
            "creatorType": if i == 2 {
              "editor"
            } else {
              "author"
            },
            "name": name,
          },
        ],
      }),
    )
  }
  values.push(
    record("DDDD2222", {
      "itemType": "book",
      "creators": [
        { "creatorType": "author", "firstName": "Åsa", "lastName": "Smith" },
      ],
    }),
  )
  with_items((_, conn) => page(conn, values, 5), (items, _) => {
    let p = items.search(@zotctl.ItemQuery::new(author="  ÅSA\t SmiTh "))
    assert_eq(p.entries.map(i => i.key.0), ["AAAA2222", "DDDD2222"])
  })
}

///|
async test "Z017 first standalone four-digit year in inclusive range" {
  with_items(
    (_, conn) => {
      page(
        conn,
        [
          volume("AAAA2222", "A", "May 2022"),
          volume("BBBB2222", "A", "12024 2024"),
          volume("CCCC2222", "A", "2021 / 2023"),
          volume("DDDD2222", "A", "20240"),
          volume("EEEE2222", "A", ""),
        ],
        5,
      )
    },
    (items, _) => {
      let p = items.search(@zotctl.ItemQuery::new(year="2022..2024"))
      assert_eq(p.entries.map(i => i.key.0), ["AAAA2222", "BBBB2222"])
    },
  )
}

///|
async test "Z017 encoded keyword and sorting parameters" {
  for fulltext in [false, true] {
    with_items(
      (req, conn) => {
        assert_true(req.path.contains("q=C%2B%2B%20%26%20%E4%B8%AD%25"))
        assert_true(
          req.path.contains(
            if fulltext {
              "qmode=everything"
            } else {
              "qmode=titleCreatorYear"
            },
          ),
        )
        assert_true(
          req.path.contains("sort=title") && req.path.contains("direction=asc"),
        )
        page(conn, [], 0)
      },
      (items, requests) => {
        let p = items.search(
          @zotctl.ItemQuery::new(keyword="C++ & 中%", fulltext~, sort="title"),
        )
        assert_eq(p.total, 0)
        assert_eq(p.server_id.0, "fixture-01")
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z017 include children keeps actual hits and checks parent fields" {
  with_items(
    (req, conn) => {
      assert_true(req.path.contains("direction=asc"))
      page(
        conn,
        [
          record("FILE2345", {
            "itemType": "attachment",
            "parentItem": "ABCD2345",
          }),
          record("AAAA2222", { "itemType": "note" }),
          volume("ABCD2345", "Smith", "2024"),
        ],
        3,
      )
    },
    (items, _) => {
      let q = @zotctl.ItemQuery::new(include_children=true, direction="asc")
      assert_eq(items.search(q).entries.map(i => i.key.0), [
        "FILE2345", "AAAA2222", "ABCD2345",
      ])
      assert_eq(
        items.search({ ..q, author: Some("Smith"), }).entries.map(i => i.key.0),
        ["FILE2345", "ABCD2345"],
      )
    },
  )
}

///|
async test "Z017 default limit, all, and overflow-safe empty page" {
  let values = Array::makei(21, i => {
    volume(
      "AAAAAAA" +
      (65 + i + (if i >= 14 { 1 } else { 0 })).unsafe_to_char().to_string(),
      "Smith",
      "2024",
    )
  })
  with_items((_, conn) => page(conn, values, 21), (items, _) => {
    let q = @zotctl.ItemQuery::new()
    let p = items.search(q)
    assert_eq(p.entries.length(), 20)
    assert_eq(p.next_start, Some(20))
    assert_eq(items.search(q, all=true).entries.length(), 21)
    assert_true(
      items.search(q, start=2147483647, limit=2147483647).entries.is_empty(),
    )
  })
}

///|
async test "Z017 invalid queries fail before discovery" {
  with_items((_, conn) => page(conn, [], 0), (items, requests) => {
    let q = @zotctl.ItemQuery::new()
    for
      bad in [
        { ..q, year: Some("2024..2020"), },
        { ..q, year: Some("023"), },
        { ..q, year: Some("2020..2021..2022"), },
        { ..q, author: Some(" \t"), },
        { ..q, sort: "title&foo=1", },
        { ..q, direction: Some("up"), },
      ] {
      assert_true(
        expect_failure(() => ignore(items.search(bad))).reason is InputError,
      )
    }
    for
      (start, limit, all) in [
        (Some(-1), None, false),
        (None, Some(0), false),
        (None, Some(1), true),
        (Some(0), None, true),
      ] {
      assert_true(
        expect_failure(() => ignore(items.search(q, start?, limit?, all~))).reason
        is InputError,
      )
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z017 list failures are not missing ancestors" {
  for status in [404, 304, 412, 401, 501] {
    with_items((_, conn) => conn.send_response(status, "Test"), (items, _) => {
      let f = expect_failure(() => {
        ignore(items.search(@zotctl.ItemQuery::new()))
      })
      assert_eq(f.http_status, Some(status))
      assert_true(
        match status {
          304 => f.reason is InvalidResponse
          412 => f.reason is InstanceChanged
          401 => f.reason is AuthRequired
          501 => f.reason is UnsupportedVersion
          _ => f.reason is HttpError
        },
      )
    })
  }
}

///|
async test "Z017 malformed parent on duplicate is still a protocol error" {
  with_items(
    (_, conn) => {
      page(
        conn,
        [
          volume("ABCD2345", "A", "2024"),
          record("ABCD2345", { "itemType": "note", "parentItem": "bad" }),
        ],
        2,
      )
    },
    (items, _) => {
      assert_true(
        expect_failure(() => ignore(items.search(@zotctl.ItemQuery::new()))).reason
        is InvalidResponse,
      )
    },
  )
}
