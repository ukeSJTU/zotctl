///|
const GROUP_SEARCH_SCAN = "?start=0&limit=100&sort=dateModified&direction=desc"

///|
fn search_record(
  key : String,
  data : Json,
  id~ : String = "9007199254740993",
  kind~ : String = "group",
  version~ : String = "2",
) -> String {
  let body =
    $|{"key":"\{key}","version":\{version},"library":{"type":"\{kind}","id":\{id}},"data":\{data.stringify()}}
  body
}

///|
async test "Z018 Z038 Items::search resolves same-key child hits in the selected library" {
  let personal_scan = PERSONAL_ITEMS + GROUP_SEARCH_SCAN
  let a_scan = GROUP_A_ITEMS +
    GROUP_SEARCH_SCAN +
    "&q=C%2B%2B%20%26%20%E4%B8%AD%25&qmode=titleCreatorYear"
  let b_scan = GROUP_B_ITEMS +
    "?start=0&limit=100&sort=title&direction=desc&q=C%2B%2B%20%26%20%E4%B8%AD%25&qmode=everything"
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let (kind, id, title, version, is_scan) = match req.path {
        p if p == personal_scan => ("user", "0", "Personal", "7", true)
        p if p == PERSONAL_ITEM_PATH => ("user", "0", "Personal", "7", false)
        p if p == a_scan =>
          ("group", "9007199254740993", "Group A", "9007199254740995", true)
        p if p == GROUP_A_ITEM_PATH =>
          ("group", "9007199254740993", "Group A", "9007199254740995", false)
        p if p == b_scan => ("group", "7", "Group B", "3", true)
        p if p == GROUP_B_ITEM_PATH => ("group", "7", "Group B", "3", false)
        _ => fail("unexpected search route")
      }
      if is_scan {
        let child = search_record(
          "NATE2345",
          { "itemType": "note", "parentItem": "ABCD2345" },
          kind~,
          id~,
        )
        group_list_page(conn, body="[\{child}]", total="1")
      } else {
        let book = search_record(
          "ABCD2345",
          {
            "itemType": "book",
            "title": title,
            "date": "2024",
            "creators": [{ "creatorType": "author", "lastName": "Smith" }],
          },
          kind~,
          id~,
          version~,
        )
        group_item_reply(conn, book, version)
      }
    },
    (client, requests) => {
      let keyword = "C++ & 中%"
      let a = group_a_items(client)
      let b = group_b_items(client)
      let personal = client.personal_library().items()
      let query = @zotctl.ItemQuery::new(keyword~, author="Smith", year="2024")
      assert_true(requests.is_empty())
      for
        (result, id, title, version) in [
          (
            personal.search(@zotctl.ItemQuery::new(fulltext=true)),
            0L,
            "Personal",
            7L,
          ),
          (a.search(query), 9007199254740993L, "Group A", 9007199254740995L),
          (
            b.search({
              ..query,
              fulltext: true,
              sort: "title",
              direction: Some("desc"),
            }),
            7L,
            "Group B",
            3L,
          ),
          (personal.search(@zotctl.ItemQuery::new()), 0L, "Personal", 7L),
        ] {
        guard result.entries is [item] else { fail("expected the owning book") }
        assert_eq(item.key.0, "ABCD2345")
        assert_true(item.data is Bibliography(book) && book.title == title)
        assert_true(
          if id == 0L {
            item.library is Personal
          } else {
            item.library is Group(group) && group.0 == id
          },
        )
        assert_eq(item.version.0, version)
        assert_eq(item.server_id.0, "groups-fixture")
        assert_eq(result.server_id.0, "groups-fixture")
        assert_eq(result.version.0, 9007199254740997L)
        assert_eq(result.sources.get("ABCD2345"), Some(["NATE2345"]))
        assert_eq(result.start, 0)
        assert_eq(result.limit, Some(20))
        assert_eq(result.total, 1)
        assert_eq(result.next_start, None)
        assert_true(result.warnings.is_empty())
      }
      assert_eq(requests.map(req => req.path), [
        "/api/",
        personal_scan,
        PERSONAL_ITEM_PATH,
        a_scan,
        GROUP_A_ITEM_PATH,
        b_scan,
        GROUP_B_ITEM_PATH,
        personal_scan,
        PERSONAL_ITEM_PATH,
      ])
    },
  )
}

///|
fn search_book(
  key : String,
  date : String,
  name : String,
  role~ : String = "author",
) -> String {
  search_record(key, {
    "itemType": "book",
    "title": key,
    "date": date,
    "creators": [{ "creatorType": role, "name": name }],
  })
}

///|
async test "Z018 Items::search scans before same-library ancestor merging and result paging" {
  let query_params = "&sort=title&direction=asc&q=hit&qmode=titleCreatorYear"
  let first = GROUP_A_ITEMS + "?start=0&limit=100" + query_params
  let second = GROUP_A_ITEMS + "?start=4&limit=6" + query_params
  let third = GROUP_A_ITEMS + "?start=8&limit=2" + query_params
  let attachment = GROUP_A_ITEMS + "/FILE2345"
  let q = @zotctl.ItemQuery::new(keyword="hit", sort="title")
  let filtered = {
    ..q,
    author: Some("  ALEx\t SMITH "),
    year: Some("2022..2024"),
  }
  let children = { ..q, include_children: true, }
  let filtered_children = { ..filtered, include_children: true, }
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let link = "</api/users/0/items>; rel=\"next\""
      if req.path == first {
        let annotation = search_record("ANNA2345", {
          "itemType": "annotation",
          "parentItem": "FILE2345",
        })
        let direct = search_book("EFGH2345", "2024", "Alex   Smith")
        let independent = search_record("FREE2345", { "itemType": "attachment" })
        let shares_book = search_record("NATE2345", {
          "itemType": "note",
          "parentItem": "ABCD2345",
        })
        group_list_page(
          conn,
          body="[\{annotation},\{direct},\{independent},\{shares_book}]",
          total="10",
          version="11",
          link~,
        )
      } else if req.path == second {
        let candidate_parent = search_record("NATE2346", {
          "itemType": "note",
          "parentItem": "EFGH2345",
        })
        let duplicate = search_book("EFGH2345", "1999", "Different copy")
        let editor = search_book(
          "EDIT2345",
          "2023",
          "Alex Smith",
          role="editor",
        )
        let wrong_year = search_book("DATE2345", "2021", "Alex Smith")
        group_list_page(
          conn,
          body="[\{candidate_parent},\{duplicate},\{editor},\{wrong_year}]",
          total="14",
          version="12",
          link~,
        )
      } else if req.path == third {
        let wrong_author = search_book("NAME2345", "2023", "Alex White")
        let duplicate = search_record("ANNA2345", {
          "itemType": "annotation",
          "parentItem": "FAKE2345",
        })
        group_list_page(
          conn,
          body="[\{wrong_author},\{duplicate}]",
          total="14",
          version="13",
          link~,
        )
      } else if req.path == attachment {
        group_item_reply(
          conn,
          search_record("FILE2345", {
            "itemType": "attachment",
            "parentItem": "ABCD2345",
          }),
          "2",
        )
      } else {
        assert_eq(req.path, GROUP_A_ITEM_PATH)
        group_item_reply(
          conn,
          search_book("ABCD2345", "May 2022", "alex Smith"),
          "2",
        )
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      ignore(client.server_info())
      for
        (query, start, limit, all, entries, total, next) in [
          (
            filtered,
            None,
            Some(1),
            false,
            [("ABCD2345", ["ANNA2345", "NATE2345"])],
            2,
            Some(1),
          ),
          (
            filtered,
            Some(1),
            Some(1),
            false,
            [("EFGH2345", ["EFGH2345", "NATE2346"])],
            2,
            None,
          ),
          (filtered, Some(5), Some(1), false, [], 2, None),
          (
            filtered,
            None,
            None,
            true,
            [
              ("ABCD2345", ["ANNA2345", "NATE2345"]),
              ("EFGH2345", ["EFGH2345", "NATE2346"]),
            ],
            2,
            None,
          ),
          (
            q,
            None,
            None,
            false,
            [
              ("ABCD2345", ["ANNA2345", "NATE2345"]),
              ("EFGH2345", ["EFGH2345", "NATE2346"]),
              ("EDIT2345", ["EDIT2345"]),
              ("DATE2345", ["DATE2345"]),
              ("NAME2345", ["NAME2345"]),
            ],
            5,
            None,
          ),
          (
            children,
            None,
            None,
            false,
            [
              ("ANNA2345", ["ANNA2345"]),
              ("EFGH2345", ["EFGH2345"]),
              ("FREE2345", ["FREE2345"]),
              ("NATE2345", ["NATE2345"]),
              ("NATE2346", ["NATE2346"]),
              ("EDIT2345", ["EDIT2345"]),
              ("DATE2345", ["DATE2345"]),
              ("NAME2345", ["NAME2345"]),
            ],
            8,
            None,
          ),
          (
            filtered_children,
            None,
            None,
            false,
            [
              ("ANNA2345", ["ANNA2345"]),
              ("EFGH2345", ["EFGH2345"]),
              ("NATE2345", ["NATE2345"]),
              ("NATE2346", ["NATE2346"]),
            ],
            4,
            None,
          ),
        ] {
        requests.clear()
        let result = items.search(query, start?, limit?, all~)
        assert_eq(
          result.entries.map(item => item.key.0),
          entries.map(entry => entry.0),
        )
        assert_eq(result.sources.length(), entries.length())
        for (key, source_keys) in entries {
          assert_eq(result.sources.get(key), Some(source_keys))
        }
        assert_eq(result.total, total)
        assert_eq(result.start, start.unwrap_or(0))
        assert_eq(
          result.limit,
          if all {
            None
          } else {
            Some(limit.unwrap_or(20))
          },
        )
        assert_eq(result.next_start, next)
        assert_eq(result.version.0, 13L)
        assert_eq(result.server_id.0, "groups-fixture")
        assert_eq(result.warnings, ["LIBRARY_CHANGED"])
        assert_eq(requests.map(req => req.path), [
          first,
          second,
          third,
          attachment,
          GROUP_A_ITEM_PATH,
        ])
      }
    },
  )
}

///|
async test "Z018 Items::search returns a bound empty scan that cannot revalidate a list" {
  let route = GROUP_A_ITEMS + GROUP_SEARCH_SCAN
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(req.path, route)
      group_list_page(conn)
    },
    (client, requests) => {
      let empty = group_a_items(client).search(@zotctl.ItemQuery::new())
      assert_eq(empty.server_id.0, "groups-fixture")
      assert_eq(empty.version.0, 9007199254740997L)
      assert_eq(empty.start, 0)
      assert_eq(empty.limit, Some(20))
      assert_eq(empty.total, 0)
      assert_eq(empty.next_start, None)
      assert_true(
        empty.entries.is_empty() &&
        empty.sources.is_empty() &&
        empty.warnings.is_empty(),
      )
      assert_eq(requests.map(req => req.path), ["/api/", route])
      with_groups((_, _) => fail("search result must not revalidate"), (
        unbound,
        unused,
      ) => {
        let failure = expect_failure(() => {
          ignore(group_a_items(unbound).list_if_modified(empty))
        })
        assert_list_failure(
          failure,
          reason => reason is InputError,
          "items.list_if_modified",
          None,
        )
        assert_true(unused.is_empty())
      })
    },
  )
}
