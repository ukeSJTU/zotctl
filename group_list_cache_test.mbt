///|
fn group_page_targets(client : @zotctl.Client) -> Array[@zotctl.Items] raise {
  [
    client.personal_library().items(),
    group_a_items(client),
    group_b_items(client),
  ]
}

///|
async test "Z018 Items::list_if_modified rejects empty pages in all six cross-library directions" {
  with_groups((_, conn) => group_list_page(conn), (source, source_requests) => {
    let items = group_page_targets(source)
    let pages = []
    for reader in items {
      pages.push(reader.list())
    }
    for p in pages {
      assert_true(p.entries.is_empty())
    }
    with_groups((_, _) => fail("unexpected resource request"), (fresh, requests) => {
      for targets in [group_page_targets(fresh), items] {
        for i, target in targets {
          for j, p in pages {
            if i == j {
              continue
            }
            let f = expect_failure(() => ignore(target.list_if_modified(p)))
            assert_list_failure(
              f,
              reason => reason is LibraryMismatch,
              "items.list_if_modified",
              None,
            )
          }
        }
      }
      assert_true(requests.is_empty())
      assert_eq(source_requests.length(), 4)
    })
  })
}

///|
async test "Z018 Items::list_if_modified checks single-page options and positive version before library" {
  with_groups(
    (req, conn) => {
      group_list_page(
        conn,
        version=if req.path.contains("q=zero") { "0" } else { "9" },
      )
    },
    (client, requests) => {
      let source = group_a_items(client)
      let single = source.list(sort="title")
      let zero = source.list(keyword="zero")
      let all = source.list(all=true)
      let search = client
        .personal_library()
        .items()
        .search(@zotctl.ItemQuery::new())
      let check : async (@zotctl.Items) -> Unit = target => {
        let invalid : Array[async () -> Unit] = [
          () => ignore(target.list_if_modified(single, sort="bad")),
          () => ignore(target.list_if_modified(single, sort="creator")),
          () => {
            ignore(
              target.list_if_modified(single, sort="title", direction="bad"),
            )
          },
          () => {
            ignore(
              target.list_if_modified(single, sort="title", direction="desc"),
            )
          },
          () => ignore(target.list_if_modified(single, sort="title", top=true)),
          () => {
            ignore(
              target.list_if_modified(single, sort="title", keyword="changed"),
            )
          },
          () => ignore(target.list_if_modified(single, sort="title", since=0L)),
          () => ignore(target.list_if_modified(single, sort="title", since=-1L)),
          () => ignore(target.list_if_modified(single, sort="title", start=-1)),
          () => ignore(target.list_if_modified(single, sort="title", start=1)),
          () => ignore(target.list_if_modified(single, sort="title", limit=0)),
          () => ignore(target.list_if_modified(single, sort="title", limit=10)),
          () => ignore(target.list_if_modified(zero, keyword="zero")),
          () => ignore(target.list_if_modified(all)),
          () => ignore(target.list_if_modified(search)),
        ]
        for read in invalid {
          assert_list_failure(
            expect_failure(read),
            reason => reason is InputError,
            "items.list_if_modified",
            None,
          )
        }
      }
      let before = requests.length()
      check(group_b_items(client))
      assert_eq(requests.length(), before)
      with_groups((_, _) => fail("unexpected resource request"), (
        fresh,
        fresh_requests,
      ) => {
        check(group_b_items(fresh))
        assert_true(fresh_requests.is_empty())
      })
    },
  )
}

///|
async test "Z018 Items::list_if_modified ignores mutated entries and can revalidate a newly empty page" {
  let path = GROUP_A_ITEMS +
    "/top?start=0&limit=20&sort=title&direction=asc&since=0"
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      if req.path == path {
        let row = group_page_book("AAAA2345", "Cached")
        group_list_page(conn, body="[\{row}]", total="1")
      } else {
        assert_eq(req.path, PERSONAL_ITEMS + DEFAULT_ITEM_PAGE)
        let row = item_detail_body("user", "0", "7", "Other library")
        group_list_page(conn, body="[\{row}]", total="1")
      }
    },
    (source, _) => {
      let p = group_a_items(source).list(top=true, sort="title", since=0L)
      let wrong = source.personal_library().items().list()
      guard p.entries is [_] && wrong.entries is [personal_item] else {
        fail("expected one item from each library before replacing the entry")
      }
      p.entries[0] = personal_item
      with_groups(
        (req, conn) => {
          assert_eq(req.path, path)
          match req.headers.get("If-Modified-Since-Version") {
            Some("9007199254740997") =>
              group_list_page(conn, version="9007199254740998")
            Some("9007199254740998") => conn.send_response(304, "Not Modified")
            _ =>
              fail("expected an exact library validator, not the item version")
          }
          check_item_request(req, req.headers.get("If-Modified-Since-Version"))
        },
        (target, requests) => {
          let personal = target.personal_library().items()
          let group_a = group_a_items(target)
          let f = expect_failure(() => {
            ignore(
              personal.list_if_modified(p, top=true, sort="title", since=0L),
            )
          })
          assert_list_failure(
            f,
            reason => reason is LibraryMismatch,
            "items.list_if_modified",
            None,
          )
          let missing_since = expect_failure(() => {
            ignore(group_a.list_if_modified(p, top=true, sort="title"))
          })
          assert_list_failure(
            missing_since,
            reason => reason is InputError,
            "items.list_if_modified",
            None,
          )
          assert_true(requests.is_empty())
          guard group_a.list_if_modified(
              p,
              top=true,
              sort="title",
              direction="asc",
              since=0L,
            )
            is Modified(empty) else {
            fail("expected changed page")
          }
          assert_eq(empty.version.0, 9007199254740998L)
          assert_true(
            empty.entries.is_empty() &&
            empty.total == 0 &&
            empty.next_start is None,
          )
          assert_true(
            group_a.list_if_modified(empty, top=true, sort="title", since=0L)
            is NotModified,
          )
          assert_eq(requests.map(req => req.path), ["/api/", path, path])
        },
      )
    },
  )
}

///|
async test "Z018 Items::list_if_modified checks instance last and preserves discovery errors" {
  with_groups((_, conn) => group_list_page(conn), (source, _) => {
    let p = group_a_items(source).list()
    for (root, instance) in [(200, "different"), (403, "groups-fixture")] {
      with_groups(
        (_, _) => fail("unexpected resource request"),
        (target, requests) => {
          let group_a = group_a_items(target)
          let read = () => ignore(group_a.list_if_modified(p))
          let f = expect_failure(read)
          if root == 403 {
            assert_list_failure(
              f,
              reason => reason is ApiDisabled,
              "server_info",
              Some(403),
            )
          } else {
            assert_list_failure(
              f,
              reason => reason is InstanceChanged,
              "items.list_if_modified",
              None,
            )
            assert_list_failure(
              expect_failure(read),
              reason => reason is InstanceChanged,
              "items.list_if_modified",
              None,
            )
          }
          assert_eq(requests.map(req => req.path), ["/api/"])
        },
        root~,
        instance~,
      )
    }
  })
}
