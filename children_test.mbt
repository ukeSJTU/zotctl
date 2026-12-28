///|
fn child_row(
  key : String,
  kind : String,
  id : String,
  item_type : String,
  parent_json : String,
  version~ : String = "1",
) -> String {
  let inline_note = if item_type == "note" {
    ",\"note\":\"<p>Inline fixture note</p>\""
  } else {
    ""
  }
  let row =
    $|{"key":"\{key}","version":\{version},"library":{"type":"\{kind}","id":\{id}},"data":{"itemType":"\{item_type}","future":"fixture-\{id}","futureNumber":9007199254741011,"parentItem":\{parent_json}\{inline_note}}}
  row
}

///|
async test "Z045 Z046 children preserve direct rows and source across personal and two group libraries" {
  let book = @zotctl.ItemKey::parse("ABCD2345")
  let file = @zotctl.ItemKey::parse("FILE2345")
  let expected : Array[String] = ["/api/"]
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let (kind, id, prefix) = if req.path.has_prefix(PERSONAL_ITEMS) {
        ("user", "0", PERSONAL_ITEMS)
      } else if req.path.has_prefix(GROUP_B_ITEMS) {
        ("group", "7", GROUP_B_ITEMS)
      } else {
        ("group", "9007199254740993", GROUP_A_ITEMS)
      }
      if req.path == "\{prefix}/ABCD2345/children\{DEFAULT_ITEM_PAGE}" {
        let note = child_row(
          "NATE2345",
          kind,
          id,
          "note",
          "\"ABCD2345\"",
          version="9007199254740995",
        )
        let attachment = child_row(
          "FILE2345", kind, id, "attachment", "\"ABCD2345\"",
        )
        group_list_page(conn, body="[\{note},\{attachment},\{note}]", total="4")
      } else {
        assert_eq(req.path, "\{prefix}/FILE2345/children\{DEFAULT_ITEM_PAGE}")
        let annotation = child_row(
          "MARK2345", kind, id, "annotation", "\"FILE2345\"",
        )
        group_list_page(
          conn,
          body="[\{annotation}]",
          total="1",
          version="9007199254740998",
        )
      }
    },
    (client, requests) => {
      for
        (items, prefix, id) in [
          (client.personal_library().items(), PERSONAL_ITEMS, 0L),
          (group_b_items(client), GROUP_B_ITEMS, 7L),
          (group_a_items(client), GROUP_A_ITEMS, 9007199254740993L),
          (client.personal_library().items(), PERSONAL_ITEMS, 0L),
        ] {
        let direct = items.children(book)
        let marks = items.children(file)
        expected.push("\{prefix}/ABCD2345/children\{DEFAULT_ITEM_PAGE}")
        expected.push("\{prefix}/FILE2345/children\{DEFAULT_ITEM_PAGE}")
        assert_eq(
          direct.entries.map(item => {
            (item.key.0, item.item_type, item.version.0)
          }),
          [
            ("NATE2345", "note", 9007199254740995L),
            ("FILE2345", "attachment", 1L),
            ("NATE2345", "note", 9007199254740995L),
          ],
        )
        assert_eq(
          marks.entries.map(item => (item.key.0, item.item_type, item.version.0)),
          [("MARK2345", "annotation", 1L)],
        )
        assert_true(direct.entries[0].data is Note)
        assert_true(direct.entries[1].data is Attachment)
        assert_true(marks.entries[0].data is Annotation)
        assert_true(
          direct.entries[0].raw
          is {
            "data": { "note": String("<p>Inline fixture note</p>"), .. },
            ..
          },
        )
        assert_eq(
          (direct.start, direct.limit, direct.total, direct.next_start),
          (0, Some(20), 4, Some(3)),
        )
        assert_eq(
          (marks.start, marks.limit, marks.total, marks.next_start),
          (0, Some(20), 1, None),
        )
        assert_eq(direct.version.0, 9007199254740997L)
        assert_eq(marks.version.0, 9007199254740998L)
        for (page, parent) in [(direct, book), (marks, file)] {
          assert_eq(page.server_id.0, "groups-fixture")
          assert_true(page.sources.is_empty() && page.warnings.is_empty())
          for item in page.entries {
            assert_eq(item.server_id.0, page.server_id.0)
            match item.library {
              Personal => assert_eq(id, 0L)
              Group(group) => assert_eq(group.0, id)
            }
            guard item.raw
              is {
                "data": {
                  "parentItem": String(link),
                  "future": String(label),
                  "futureNumber": number,
                  ..
                },
                ..
              } else {
              fail("expected the original parent and unknown fields")
            }
            assert_eq(link, parent.0)
            assert_eq(label, "fixture-\{id}")
            assert_eq(number.stringify(), "9007199254741011")
          }
        }
      }
      assert_eq(requests.map(req => req.path), expected)
    },
  )
}

///|
async test "Z045 Z046 children reject every row outside the requested direct relationship" {
  let direct = child_row(
    "NATE2345", "group", "9007199254740993", "futureType", "\"ABCD2345\"",
  )
  let missing =
    #|{"key":"NATE2345","version":1,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"private-body"}}
  let variants = [
    missing,
    child_row("NATE2345", "group", "9007199254740993", "note", "null"),
    child_row("NATE2345", "group", "9007199254740993", "note", "\"bad\""),
    child_row("NATE2345", "group", "9007199254740993", "note", "\"NATE2345\""),
    child_row("ABCD2345", "group", "9007199254740993", "book", "\"BBBB2345\""),
    child_row("NATE2345", "group", "9007199254740993", "note", "\"BBBB2345\""),
    child_row(
      "MARK2345", "group", "9007199254740993", "annotation", "\"FILE2345\"",
    ),
    child_row(
      "NATE2345", "group", "9007199254740992", "futureType", "\"ABCD2345\"",
    ),
  ]
  let mut reply = "[\{direct}]"
  let parent = @zotctl.ItemKey::parse("ABCD2345")
  let group = "\{GROUP_A_ITEMS}/ABCD2345/children\{DEFAULT_ITEM_PAGE}"
  let personal = "\{PERSONAL_ITEMS}/ABCD2345/children\{DEFAULT_ITEM_PAGE}"
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == group {
        group_list_page(conn, body=reply, total="2")
      } else {
        assert_eq(req.path, personal)
        let user = child_row(
          "FILE2345", "user", "0", "attachment", "\"ABCD2345\"",
        )
        group_list_page(conn, body="[\{user},\{direct}]", total="2")
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let good = items.children(parent)
      guard good.entries is [item] else {
        fail("expected the unknown child type")
      }
      assert_eq(item.item_type, "futureType")
      assert_true(item.data is Unknown)
      assert_eq(good.next_start, Some(1))
      for invalid in variants {
        reply = "[\{direct},\{invalid}]"
        let f = expect_failure(() => ignore(items.children(parent)))
        assert_list_failure(
          f,
          reason => reason is InvalidResponse,
          "items.children",
          Some(200),
        )
        assert_false("\{Repr(f)}".contains("private-body"))
      }
      let f = expect_failure(() => {
        ignore(client.personal_library().items().children(parent))
      })
      assert_list_failure(
        f,
        reason => reason is InvalidResponse,
        "items.children",
        Some(200),
      )
      let expected = ["/api/", group]
      for _ in variants {
        expected.push(group)
      }
      expected.push(personal)
      assert_eq(requests.map(req => req.path), expected)
    },
  )
}

///|
async test "Z046 all children advance by received rows without growing the bound or following Link" {
  let first = "\{GROUP_A_ITEMS}/ABCD2345/children?start=0&limit=100&sort=title&direction=desc&since=0"
  let second = "\{GROUP_A_ITEMS}/ABCD2345/children?start=2&limit=4&sort=title&direction=desc&since=0"
  let last = "\{GROUP_A_ITEMS}/ABCD2345/children?start=4&limit=2&sort=title&direction=desc&since=0"
  let link = "<http://example.invalid/do-not-follow>; rel=\"next\""
  let note = child_row(
    "NATE2345",
    "group",
    "9007199254740993",
    "note",
    "\"ABCD2345\"",
    version="9007199254740995",
  )
  let duplicate = child_row(
    "NATE2345",
    "group",
    "9007199254740993",
    "futureType",
    "\"ABCD2345\"",
    version="9007199254740996",
  )
  let file = child_row(
    "FILE2345", "group", "9007199254740993", "attachment", "\"ABCD2345\"",
  )
  let other = child_row(
    "BBBB2345", "group", "9007199254740993", "note", "\"ABCD2345\"",
  )
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      match req.path {
        path if path == first =>
          group_list_page(
            conn,
            body="[\{note},\{file}]",
            total="6",
            version="9007199254740997",
            link~,
          )
        path if path == second =>
          group_list_page(
            conn,
            body="[\{duplicate},\{other}]",
            total="9",
            version="9007199254740998",
            link~,
          )
        path if path == last =>
          group_list_page(conn, total="3", version="9007199254740999", link~)
        _ => fail("unexpected child scan request")
      }
    },
    (client, requests) => {
      let page = group_a_items(client).children(
        @zotctl.ItemKey::parse("ABCD2345"),
        all=true,
        sort="title",
        direction="desc",
        since=0L,
      )
      assert_eq(
        page.entries.map(item => (item.key.0, item.item_type, item.version.0)),
        [
          ("NATE2345", "note", 9007199254740995L),
          ("FILE2345", "attachment", 1L),
          ("BBBB2345", "note", 1L),
        ],
      )
      assert_eq(page.entries[0].raw.stringify(), note)
      assert_eq(
        (page.start, page.limit, page.total, page.next_start),
        (0, None, 3, None),
      )
      assert_eq(page.server_id.0, "groups-fixture")
      assert_eq(page.version.0, 9007199254740999L)
      assert_eq(page.warnings, ["LIBRARY_CHANGED"])
      assert_true(page.sources.is_empty())
      assert_eq(requests.map(req => req.path), ["/api/", first, second, last])
    },
  )
}

///|
async test "Z046 nonempty, empty and all children pages cannot be conditional list caches" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let live_path = "\{GROUP_A_ITEMS}/ABCD2345/children?start=2&limit=5&sort=title&direction=asc&since=9007199254740995"
  let empty_path = "\{GROUP_A_ITEMS}/BBBB2345/children\{DEFAULT_ITEM_PAGE}"
  let all_path = "\{GROUP_A_ITEMS}/ABCD2345/children?start=0&limit=100&sort=dateModified&direction=desc"
  let note = child_row(
    "NATE2345", "group", "9007199254740993", "note", "\"ABCD2345\"",
  )
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      match req.path {
        path if path == live_path =>
          group_list_page(conn, body="[\{note}]", total="3")
        path if path == empty_path => group_list_page(conn)
        path if path == all_path =>
          group_list_page(conn, body="[\{note}]", total="1")
        _ => fail("unexpected conditional or fallback request")
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let parent = @zotctl.ItemKey::parse("ABCD2345")
      let live = items.children(
        parent,
        start=2,
        limit=5,
        sort="title",
        since=9007199254740995L,
      )
      let empty = items.children(@zotctl.ItemKey::parse("BBBB2345"))
      let all = items.children(parent, all=true)
      assert_eq(live.entries.length(), 1)
      assert_true(empty.entries.is_empty())
      assert_eq(
        (empty.start, empty.limit, empty.total, empty.next_start),
        (0, Some(20), 0, None),
      )
      assert_eq(all.entries.length(), 1)
      for p in [live, empty, all] {
        assert_eq(p.version.0, 9007199254740997L)
        assert_eq(p.server_id.0, "groups-fixture")
      }
      let fresh = @zotctl.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let unbound = group_a_items(fresh)
      let invalid : Array[async () -> Unit] = [
        () => {
          ignore(
            unbound.list_if_modified(
              live,
              start=2,
              limit=5,
              sort="title",
              since=9007199254740995L,
            ),
          )
        },
        () => ignore(unbound.list_if_modified(empty)),
        () => ignore(unbound.list_if_modified(all)),
      ]
      for run in invalid {
        let f = expect_failure(run)
        assert_list_failure(
          f,
          reason => reason is InputError,
          "items.list_if_modified",
          None,
        )
      }
      assert_eq(requests.map(req => req.path), [
        "/api/", live_path, empty_path, all_path,
      ])
    },
    server~,
  )
}

///|
async test "Z045 children reject invalid options before any discovery" {
  let parent = @zotctl.ItemKey::parse("ABCD2345")
  with_groups((_, _) => fail("unexpected resource"), (client, requests) => {
    let items = client.personal_library().items()
    let invalid : Array[async () -> Unit] = [
      () => ignore(items.children(parent, start=-1)),
      () => ignore(items.children(parent, limit=0)),
      () => ignore(items.children(parent, limit=-1)),
      () => ignore(items.children(parent, sort="bad")),
      () => ignore(items.children(parent, direction="up")),
      () => ignore(items.children(parent, since=-1L)),
      () => ignore(items.children(parent, all=true, start=0)),
      () => ignore(items.children(parent, all=true, limit=20)),
    ]
    for run in invalid {
      let f = expect_failure(run)
      assert_list_failure(
        f,
        reason => reason is InputError,
        "items.children",
        None,
      )
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z045 children use list page bounds and required headers" {
  let parent = @zotctl.ItemKey::parse("ABCD2345")
  let path = "\{PERSONAL_ITEMS}/ABCD2345/children?start=0&limit=1&sort=dateModified&direction=desc"
  let beyond = "\{PERSONAL_ITEMS}/ABCD2345/children?start=8&limit=1&sort=dateModified&direction=desc"
  let child = child_row("NATE2345", "user", "0", "note", "\"ABCD2345\"")
  for
    (total, version, body) in [
      (None, Some("9"), "[]"),
      (Some("0"), None, "[]"),
      (Some("0"), Some("9"), "{\"unexpected\":\"private-body\"}"),
      (Some("1"), Some("9"), "[]"),
      (Some("2"), Some("9"), "[\{child},\{child}]"),
      (Some("0"), Some("9"), "[\{child}]"),
    ] {
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        assert_eq(conn.read_all(), b"")
        if req.path == beyond {
          group_list_page(conn, total="2")
        } else {
          assert_eq(req.path, path)
          let headers : Map[@http.CaseInsensitiveString, String] = Map([])
          if total is Some(value) {
            headers["Total-Results"] = value
          }
          if version is Some(value) {
            headers["Last-Modified-Version"] = value
          }
          conn.send_response(200, "Synthetic", extra_headers=headers)
          conn.text.write(body)
        }
      },
      (client, requests) => {
        let items = client.personal_library().items()
        let f = expect_failure(() => ignore(items.children(parent, limit=1)))
        assert_list_failure(
          f,
          reason => reason is InvalidResponse,
          "items.children",
          Some(200),
        )
        assert_false("\{Repr(f)}".contains("private-body"))
        let empty = items.children(parent, start=8, limit=1)
        assert_true(empty.entries.is_empty())
        assert_eq(
          (empty.start, empty.limit, empty.total, empty.next_start),
          (8, Some(1), 2, None),
        )
        assert_eq(requests.map(req => req.path), ["/api/", path, beyond])
      },
    )
  }
}

///|
async test "Z046 all children validate a repeated key on a later page before deduplication" {
  let first = "\{GROUP_A_ITEMS}/ABCD2345/children?start=0&limit=100&sort=title&direction=desc&since=9007199254740995"
  let next = "\{GROUP_A_ITEMS}/ABCD2345/children?start=1&limit=1&sort=title&direction=desc&since=9007199254740995"
  let note = child_row(
    "NATE2345", "group", "9007199254740993", "note", "\"ABCD2345\"",
  )
  let wrong = child_row(
    "NATE2345", "group", "9007199254740993", "note", "\"FILE2345\"",
  )
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      match req.path {
        path if path == first =>
          group_list_page(conn, body="[\{note}]", total="2")
        path if path == next =>
          group_list_page(conn, body="[\{wrong}]", total="2")
        _ => fail("unexpected child scan request")
      }
    },
    (client, requests) => {
      let parent = @zotctl.ItemKey::parse("ABCD2345")
      let f = expect_failure(() => {
        ignore(
          group_a_items(client).children(
            parent,
            all=true,
            sort="title",
            direction="desc",
            since=9007199254740995L,
          ),
        )
      })
      assert_list_failure(
        f,
        reason => reason is InvalidResponse,
        "items.children",
        Some(200),
      )
      assert_eq(requests.map(req => req.path), ["/api/", first, next])
    },
  )
}

///|
async test "Z045 all children retain binding and library version when the first resource page is empty" {
  let path = "\{PERSONAL_ITEMS}/ABCD2345/children?start=0&limit=100&sort=dateModified&direction=desc"
  with_groups(
    (req, conn) => {
      assert_eq(req.path, path)
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      group_list_page(conn)
    },
    (client, requests) => {
      let p = client
        .personal_library()
        .items()
        .children(@zotctl.ItemKey::parse("ABCD2345"), all=true)
      assert_eq((p.start, p.limit, p.total, p.next_start), (0, None, 0, None))
      assert_true(
        p.entries.is_empty() && p.warnings.is_empty() && p.sources.is_empty(),
      )
      assert_eq(p.server_id.0, "groups-fixture")
      assert_eq(p.version.0, 9007199254740997L)
      assert_eq(requests.map(req => req.path), ["/api/", path])
    },
  )
}
