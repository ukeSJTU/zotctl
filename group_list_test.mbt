///|
const GROUP_A_ITEMS = "/api/groups/9007199254740993/items"

///|
const GROUP_B_ITEMS = "/api/groups/7/items"

///|
const PERSONAL_ITEMS = "/api/users/0/items"

///|
const DEFAULT_ITEM_PAGE = "?start=0&limit=20&sort=dateModified&direction=desc"

///|
fn group_a_items(client : @zotctl.Client) -> @zotctl.Items raise {
  client.group_library(@zotctl.GroupId::parse("9007199254740993")).items()
}

///|
fn group_b_items(client : @zotctl.Client) -> @zotctl.Items raise {
  client.group_library(@zotctl.GroupId::parse("7")).items()
}

///|
async fn group_list_page(
  conn : @http.ServerConnection,
  body~ : String = "[]",
  total~ : String = "0",
  version~ : String = "9007199254740997",
  link? : String,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Total-Results": total,
    "Last-Modified-Version": version,
  }
  if link is Some(url) {
    headers["Link"] = url
  }
  conn.send_response(200, "Synthetic", extra_headers=headers)
  conn.text.write(body)
}

///|
async test "Z018 Z024 Items::list alternates exact library routes and preserves protocol entries" {
  let first = GROUP_A_ITEMS +
    "?start=2&limit=5&sort=title&direction=desc&since=0&q=%E4%B9%A6%20%2B%26%2F%25&qmode=titleCreatorYear"
  let top = GROUP_A_ITEMS +
    "/top?start=0&limit=20&sort=dateModified&direction=desc&since=9007199254740995"
  let outside = GROUP_B_ITEMS +
    "?start=8&limit=20&sort=dateModified&direction=desc"
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == PERSONAL_ITEMS + DEFAULT_ITEM_PAGE {
        let p = item_detail_body("user", "0", "7", "Personal")
        group_list_page(conn, body="[\{p}]", total="1")
      } else if req.path == first {
        let book = item_detail_body(
          "group", "9007199254740993", "9007199254740995", "Group A",
        )
        let child =
          #|{"key":"NATE2345","version":8,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","parentItem":"ABCD2345"}}
        let duplicate = item_detail_body(
          "group", "9007199254740993", "9007199254740996", "Group A duplicate",
        )
        group_list_page(conn, body="[\{book},\{child},\{duplicate}]", total="9")
      } else if req.path == GROUP_B_ITEMS + DEFAULT_ITEM_PAGE {
        let b = item_detail_body("group", "7", "2", "Group B")
        group_list_page(conn, body="[\{b}]", total="1")
      } else if req.path == top {
        let attachment =
          #|[{"key":"FILE2345","version":3,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"attachment"}}]
        group_list_page(conn, body=attachment, total="1")
      } else {
        assert_eq(req.path, outside)
        group_list_page(conn, total="1")
      }
    },
    (client, requests) => {
      let personal = client.personal_library().items()
      let a = group_a_items(client)
      let b = group_b_items(client)
      assert_true(requests.is_empty())
      let personal_page = personal.list()
      let a_page = a.list(
        start=2,
        limit=5,
        sort="title",
        direction="desc",
        since=0L,
        keyword="书 +&/%",
      )
      let b_page = b.list()
      let top_page = a.list(top=true, since=9007199254740995L)
      let empty_page = b.list(start=8)
      ignore(personal.list())
      guard personal_page.entries is [personal_item] else {
        fail("expected one personal item")
      }
      guard a_page.entries is [a_item, child, duplicate] else {
        fail("expected a book, a child and a second copy of the book")
      }
      guard b_page.entries is [b_item] else {
        fail("expected one group B item")
      }
      guard top_page.entries is [attachment] else {
        fail("expected one top-level attachment")
      }
      assert_eq(a_page.entries.map(item => (item.key.0, item.version.0)), [
        ("ABCD2345", 9007199254740995L),
        ("NATE2345", 8L),
        ("ABCD2345", 9007199254740996L),
      ])
      assert_true(child.data is Note)
      assert_true(attachment.data is Attachment)
      assert_true(personal_item.library is Personal)
      assert_true(b_item.library is Group(group) && group.0 == 7L)
      for item in a_page.entries + top_page.entries {
        assert_true(
          item.library is Group(group) && group.0 == 9007199254740993L,
        )
      }
      for
        (entry, title) in [
          (personal_item, "Personal"),
          (a_item, "Group A"),
          (duplicate, "Group A duplicate"),
          (b_item, "Group B"),
        ] {
        assert_eq(entry.key.0, "ABCD2345")
        assert_true(entry.data is Bibliography(book) && book.title == title)
      }
      assert_eq(
        [personal_item.version.0, b_item.version.0, attachment.version.0],
        [7L, 2L, 3L],
      )
      for p in [personal_page, a_page, b_page, top_page, empty_page] {
        assert_eq(p.server_id.0, "groups-fixture")
        assert_eq(p.version.0, 9007199254740997L)
        assert_true(p.sources.is_empty() && p.warnings.is_empty())
        for item in p.entries {
          assert_eq(item.server_id.0, p.server_id.0)
        }
      }
      assert_eq(
        (a_page.start, a_page.limit, a_page.total, a_page.next_start),
        (2, Some(5), 9, Some(5)),
      )
      assert_eq(
        (
          empty_page.start,
          empty_page.limit,
          empty_page.total,
          empty_page.next_start,
        ),
        (8, Some(20), 1, None),
      )
      assert_true(empty_page.entries.is_empty())
      for p in [personal_page, b_page, top_page] {
        assert_eq(
          (p.start, p.limit, p.total, p.next_start),
          (0, Some(20), 1, None),
        )
      }
      assert_eq(requests.map(req => req.path), [
        "/api/",
        PERSONAL_ITEMS + DEFAULT_ITEM_PAGE,
        first,
        GROUP_B_ITEMS + DEFAULT_ITEM_PAGE,
        top,
        outside,
        PERSONAL_ITEMS + DEFAULT_ITEM_PAGE,
      ])
    },
  )
}

///|
fn group_page_book(
  key : String,
  title : String,
  id~ : String = "9007199254740993",
) -> String {
  let body =
    $|{"key":"\{key}","version":1,"library":{"type":"group","id":\{id}},"data":{"itemType":"book","title":"\{title}"}}
  body
}

///|
async test "Z018 Z024 Items::list all keeps first copies and never expands its offset bound" {
  for mode in ["growth", "shrink", "foreign"] {
    let base = GROUP_A_ITEMS + "/top?"
    let query = "&sort=title&direction=asc&since=0&q=A%2BB&qmode=titleCreatorYear"
    let first = base + "start=0&limit=100" + query
    let second = base + "start=2&limit=2" + query
    let third = base + "start=3&limit=1" + query
    with_groups(
      (req, conn) => {
        check_item_request(req, None)
        let link = "</api/users/0/items>; rel=\"next\""
        if req.path == first {
          let a = group_page_book("AAAA2345", "First")
          let b = group_page_book("BBBB2345", "Second")
          group_list_page(
            conn,
            body="[\{a},\{b}]",
            total="4",
            version="11",
            link~,
          )
        } else if req.path == second {
          let row = group_page_book(
            "AAAA2345",
            "Duplicate",
            id=if mode == "foreign" { "7" } else { "9007199254740993" },
          )
          group_list_page(
            conn,
            body="[\{row}]",
            total=if mode == "shrink" { "3" } else { "6" },
            version="12",
            link~,
          )
        } else {
          assert_eq(req.path, third)
          let row = group_page_book("CCCC2345", "Third")
          group_list_page(conn, body="[\{row}]", total="6", version="13", link~)
        }
      },
      (client, requests) => {
        let items = group_a_items(client)
        let read : async () -> @zotctl.Page[@zotctl.Item] = () => {
          items.list(all=true, top=true, since=0L, sort="title", keyword="A+B")
        }
        if mode == "foreign" {
          let f = expect_failure(() => ignore(read()))
          assert_list_failure(
            f,
            reason => reason is InvalidResponse,
            "items.list",
            Some(200),
          )
        } else {
          let p = read()
          let keys = if mode == "shrink" {
            ["AAAA2345", "BBBB2345"]
          } else {
            ["AAAA2345", "BBBB2345", "CCCC2345"]
          }
          assert_eq(p.entries.map(item => item.key.0), keys)
          assert_true(
            p.entries is [{ data: Bibliography(book), .. }, ..] &&
            book.title == "First",
          )
          assert_eq(p.version.0, if mode == "shrink" { 12L } else { 13L })
          assert_eq(
            (p.total, p.start, p.limit, p.next_start),
            (keys.length(), 0, None, None),
          )
          assert_eq(p.warnings, ["LIBRARY_CHANGED"])
          assert_eq(p.server_id.0, "groups-fixture")
          assert_true(p.sources.is_empty())
        }
        let expected = ["/api/", first, second]
        if mode == "growth" {
          expected.push(third)
        }
        assert_eq(requests.map(req => req.path), expected)
      },
    )
  }
}

///|
fn assert_list_failure(
  f : @zotctl.Failure,
  matches : (@zotctl.Reason) -> Bool,
  operation : String,
  status : Int32?,
) -> Unit raise {
  assert_true(matches(f.reason))
  assert_eq(f.operation, operation)
  assert_eq(f.http_status, status)
  assert_true(f.item_key is None)
}

///|
async test "Items::list group validates paging arguments before discovering the instance" {
  with_groups((_, _) => fail("unexpected resource request"), (client, requests) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let invalid : Array[async () -> Unit] = [
      () => ignore(items.list(sort="invalid")),
      () => ignore(items.list(direction="invalid")),
      () => ignore(items.list(start=-1)),
      () => ignore(items.list(since=-1L)),
      () => ignore(items.list(limit=0)),
      () => ignore(items.list(limit=-1)),
      () => ignore(items.list(all=true, start=0)),
      () => ignore(items.list(all=true, limit=20)),
    ]
    for read in invalid {
      assert_list_failure(
        expect_failure(read),
        reason => reason is InputError,
        "items.list",
        None,
      )
    }
    assert_true(requests.is_empty())
  })
}
