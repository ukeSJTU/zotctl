///|
async test "Items::search validates group filters and bounds before discovery" {
  with_groups((_, _) => fail("unexpected search request"), (client, requests) => {
    let items = group_a_items(client)
    let q = @zotctl.ItemQuery::new()
    for
      bad in [
        { ..q, author: Some(" \t "), },
        { ..q, year: Some("023"), },
        { ..q, year: Some("2024..2022"), },
        { ..q, sort: "title&extra=1", },
        { ..q, direction: Some("up"), },
      ] {
      let f = expect_failure(() => ignore(items.search(bad)))
      assert_list_failure(
        f,
        reason => reason is InputError,
        "items.search",
        None,
      )
    }
    for
      (start, limit, all) in [
        (Some(-1), None, false),
        (None, Some(0), false),
        (None, Some(-1), false),
        (Some(0), None, true),
        (None, Some(20), true),
      ] {
      let f = expect_failure(() => ignore(items.search(q, start?, limit?, all~)))
      assert_list_failure(
        f,
        reason => reason is InputError,
        "items.search",
        None,
      )
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Items::search preserves a failed group instance discovery diagnostic" {
  with_groups(
    (_, _) => fail("no search after discovery fails"),
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(
          group_a_items(client).search(
            @zotctl.ItemQuery::new(keyword="private-query"),
          ),
        )
      })
      assert_list_failure(
        f,
        reason => reason is ApiDisabled,
        "server_info",
        Some(403),
      )
      assert_false("\{Repr(f)}".contains("fixture-private-text"))
      assert_false("\{Repr(f)}".contains("private-query"))
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}

///|
const PRIVATE_GROUP_SEARCH_QUERY = "&q=private-query&qmode=titleCreatorYear"

///|
fn assert_search_diagnostic_is_redacted(f : @zotctl.Failure) -> Unit raise {
  let diagnostic = "\{Repr(f)}"
  assert_false(diagnostic.contains("private-query"))
  assert_false(diagnostic.contains("private-body"))
  assert_false(diagnostic.contains("private-status"))
}

///|
async test "Z018 Items::search maps group candidate HTTP errors as ordinary list failures" {
  let route = GROUP_A_ITEMS + GROUP_SEARCH_SCAN + PRIVATE_GROUP_SEARCH_QUERY
  let q = @zotctl.ItemQuery::new(keyword="private-query")
  for status in [404, 304, 412, 401, 501] {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        assert_eq(req.path, route)
        conn.send_response(status, "private-status")
        if status != 304 {
          conn.text.write("private-body")
        }
      },
      (client, requests) => {
        let f = expect_failure(() => ignore(group_a_items(client).search(q)))
        assert_list_failure(
          f,
          reason => {
            match status {
              404 => reason is HttpError
              304 => reason is InvalidResponse
              412 => reason is InstanceChanged
              401 => reason is AuthRequired
              _ => reason is UnsupportedVersion
            }
          },
          "items.search",
          Some(status),
        )
        assert_search_diagnostic_is_redacted(f)
        assert_eq(requests.map(req => req.path), ["/api/", route])
      },
    )
  }
}

///|
async test "Z018 Items::search rejects foreign or malformed later pages before any ancestor read" {
  let first = GROUP_A_ITEMS + GROUP_SEARCH_SCAN + PRIVATE_GROUP_SEARCH_QUERY
  let second = GROUP_A_ITEMS +
    "?start=1&limit=1&sort=dateModified&direction=desc" +
    PRIVATE_GROUP_SEARCH_QUERY
  let child = search_record("NATE2345", {
    "itemType": "note",
    "parentItem": "ABCD2345",
  })
  let q = @zotctl.ItemQuery::new(keyword="private-query")
  for
    malformed in [
      search_record(
        "NATE2346",
        { "itemType": "note", "note": "private-body" },
        id="9007199254740992",
      ),
      search_record("NATE2346", {
        "itemType": "note",
        "note": "private-body",
        "parentItem": "bad",
      }),
    ] {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        if req.path == first {
          group_list_page(conn, body="[\{child}]", total="2")
        } else {
          assert_eq(req.path, second)
          group_list_page(conn, body="[\{malformed}]", total="2")
        }
      },
      (client, requests) => {
        let f = expect_failure(() => ignore(group_a_items(client).search(q)))
        assert_list_failure(
          f,
          reason => reason is InvalidResponse,
          "items.search",
          Some(200),
        )
        assert_search_diagnostic_is_redacted(f)
        assert_eq(requests.map(req => req.path), ["/api/", first, second])
      },
    )
  }
}

///|
struct GroupSearchAncestorFailureCase {
  name : String
  respond : async (@http.ServerConnection) -> Unit
  matches_reason : (@zotctl.Reason) -> Bool
  status : Int32
  item_key : String?
}

///|
async test "Z018 Items::search propagates group ancestor detail failures without a partial page" {
  let route = GROUP_A_ITEMS + GROUP_SEARCH_SCAN + PRIVATE_GROUP_SEARCH_QUERY
  let q = @zotctl.ItemQuery::new(keyword="private-query")
  let direct = search_book("EFGH2345", "2024", "Alex Smith")
  let child = search_record("NATE2345", {
    "itemType": "note",
    "parentItem": "ABCD2345",
  })
  let cases : Array[GroupSearchAncestorFailureCase] = [
    {
      name: "missing ancestor",
      respond: conn => {
        conn.send_response(404, "private-status")
        conn.text.write("private-body")
      },
      matches_reason: reason => reason is NotFound,
      status: 404,
      item_key: Some("ABCD2345"),
    },
    {
      name: "wrong library",
      respond: conn => {
        group_item_reply(
          conn,
          search_record(
            "ABCD2345",
            { "itemType": "book", "title": "private-body" },
            id="9007199254740992",
          ),
          "2",
        )
      },
      matches_reason: reason => reason is InvalidResponse,
      status: 200,
      item_key: None,
    },
    {
      name: "wrong key",
      respond: conn => {
        group_item_reply(
          conn,
          search_record("EFGH2345", {
            "itemType": "book",
            "title": "private-body",
          }),
          "2",
        )
      },
      matches_reason: reason => reason is InvalidResponse,
      status: 200,
      item_key: None,
    },
    {
      name: "foreign instance with malformed body",
      respond: conn => {
        conn.send_response(200, "private-status", extra_headers={
          "Last-Modified-Version": "2",
          "Zotero-Server-ID": "another-instance",
        })
        conn.text.write("private-body")
      },
      matches_reason: reason => reason is InstanceChanged,
      status: 200,
      item_key: None,
    },
  ]
  for fixture in cases {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        if req.path == route {
          group_list_page(conn, body="[\{direct},\{child}]", total="2")
        } else {
          assert_eq(req.path, GROUP_A_ITEM_PATH)
          (fixture.respond)(conn)
        }
      },
      (client, requests) => {
        let f = expect_failure(() => ignore(group_a_items(client).search(q)))
        assert_true((fixture.matches_reason)(f.reason), msg=fixture.name[:])
        assert_eq(f.operation, "items.get", msg=fixture.name)
        assert_eq(f.http_status, Some(fixture.status), msg=fixture.name)
        assert_eq(
          f.item_key.map(key => key.0),
          fixture.item_key,
          msg=fixture.name,
        )
        assert_search_diagnostic_is_redacted(f)
        assert_eq(requests.map(req => req.path), [
          "/api/",
          route,
          GROUP_A_ITEM_PATH,
        ])
      },
    )
  }
}

///|
async test "Z018 Items::search rejects a cycle between a candidate and fetched ancestor" {
  let route = GROUP_A_ITEMS + GROUP_SEARCH_SCAN + PRIVATE_GROUP_SEARCH_QUERY
  let detail = GROUP_A_ITEMS + "/FILE2345"
  let q = @zotctl.ItemQuery::new(keyword="private-query")
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      if req.path == route {
        let note = search_record("NATE2345", {
          "itemType": "note",
          "parentItem": "FILE2345",
          "note": "private-body",
        })
        group_list_page(conn, body="[\{note}]", total="1")
      } else {
        assert_eq(req.path, detail)
        let parent = search_record("FILE2345", {
          "itemType": "attachment",
          "parentItem": "NATE2345",
          "title": "private-body",
        })
        group_item_reply(conn, parent, "2")
      }
    },
    (client, requests) => {
      let f = expect_failure(() => ignore(group_a_items(client).search(q)))
      assert_list_failure(
        f,
        reason => reason is InvalidResponse,
        "items.search",
        Some(200),
      )
      assert_search_diagnostic_is_redacted(f)
      assert_eq(requests.map(req => req.path), ["/api/", route, detail])
    },
  )
}
