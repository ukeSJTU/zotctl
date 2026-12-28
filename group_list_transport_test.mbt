///|
async fn read_group_page(
  items : @zotctl.Items,
  cache : @zotctl.Page[@zotctl.Item],
  conditional : Bool,
) -> Unit {
  if conditional {
    ignore(items.list_if_modified(cache, limit=2, keyword="private-query"))
  } else {
    ignore(items.list(limit=2, keyword="private-query"))
  }
}

///|
async fn with_group_list_cache(
  run : async (@zotctl.Page[@zotctl.Item]) -> Unit,
) -> Unit {
  with_groups((_, conn) => group_list_page(conn), (source, _) => {
    run(group_a_items(source).list(limit=2, keyword="private-query"))
  })
}

///|
const GROUP_LIST_CHECK_PATH = "/api/groups/9007199254740993/items?start=0&limit=2&sort=dateModified&direction=desc&q=private-query&qmode=titleCreatorYear"

///|
fn list_operation(conditional : Bool) -> String {
  if conditional {
    "items.list_if_modified"
  } else {
    "items.list"
  }
}

///|
fn list_validator(conditional : Bool) -> String? {
  if conditional {
    Some("9007199254740997")
  } else {
    None
  }
}

///|
async test "Z018 ordinary and conditional 200 reject malformed pages before returning entries" {
  let good = group_page_book("AAAA2345", "private-body")
  let bad_object =
    #|{"key":"AAAA2345","version":1,"library":{"type":"group","id":9007199254740993},"data":{"key":"BBBB2345","itemType":"note","note":"private-body"}}
  let bad_parent =
    #|{"key":"AAAA2345","version":1,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"private-body","parentItem":"bad"}}
  let self_parent =
    #|{"key":"AAAA2345","version":1,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"private-body","parentItem":"AAAA2345"}}
  let user = item_detail_body("user", "9007199254740993", "1", "private-body")
  let adjacent = group_page_book(
    "AAAA2345",
    "private-body",
    id="9007199254740992",
  )
  with_group_list_cache(cache => {
    for
      (total, version, body) in [
        (Some("1"), Some("9"), "[\{user}]"),
        (Some("1"), Some("9"), "[\{adjacent}]"),
        (Some("2"), Some("9"), "[\{good},\{bad_object}]"),
        (Some("2"), Some("9"), "[\{good},\{bad_parent}]"),
        (Some("2"), Some("9"), "[\{good},\{self_parent}]"),
        (None, Some("9"), "[]"),
        (Some("-1"), Some("9"), "[]"),
        (Some("2147483648"), Some("9"), "[]"),
        (Some("0"), None, "[]"),
        (Some("0"), Some("1e2"), "[]"),
        (Some("0"), Some("9223372036854775808"), "[]"),
        (Some("3"), Some("9"), "[\{good},\{good},\{good}]"),
        (Some("1"), Some("9"), "[\{good},\{good}]"),
        (Some("1"), Some("9"), "[]"),
        (Some("0"), Some("9"), "{}"),
      ] {
      with_groups(
        (req, conn) => {
          assert_eq(req.path, GROUP_LIST_CHECK_PATH)
          let headers : Map[@http.CaseInsensitiveString, String] = Map([])
          if total is Some(n) {
            headers["Total-Results"] = n
          }
          if version is Some(n) {
            headers["Last-Modified-Version"] = n
          }
          conn.send_response(200, "Synthetic", extra_headers=headers)
          conn.text.write(body)
        },
        (client, requests) => {
          let items = group_a_items(client)
          for conditional in [false, true] {
            let f = expect_failure(() => {
              read_group_page(items, cache, conditional)
            })
            assert_list_failure(
              f,
              reason => reason is InvalidResponse,
              list_operation(conditional),
              Some(200),
            )
            assert_false("\{Repr(f)}".contains("private-query"))
            assert_false("\{Repr(f)}".contains("private-body"))
            check_item_request(
              requests.last().unwrap(),
              list_validator(conditional),
            )
          }
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_LIST_CHECK_PATH,
            GROUP_LIST_CHECK_PATH,
          ])
        },
      )
    }
  })
}

///|
async test "Z018 ordinary and conditional resource statuses keep diagnostics and never fall back" {
  with_group_list_cache(cache => {
    for status in [304, 404, 412] {
      with_groups(
        (_, conn) => {
          conn.send_response(status, "private-status")
          if status == 404 || status == 412 {
            conn.text.write("private-error-body")
          }
        },
        (client, requests) => {
          let items = group_a_items(client)
          for conditional in [false, true] {
            if status == 304 && conditional {
              assert_true(
                items.list_if_modified(cache, limit=2, keyword="private-query")
                is NotModified,
              )
            } else {
              let f = expect_failure(() => {
                read_group_page(items, cache, conditional)
              })
              assert_list_failure(
                f,
                reason => {
                  match status {
                    304 => reason is InvalidResponse
                    404 => reason is HttpError
                    _ => reason is InstanceChanged
                  }
                },
                list_operation(conditional),
                Some(status),
              )
              let diagnostic = "\{Repr(f)}"
              assert_false(diagnostic.contains("private-query"))
              assert_false(diagnostic.contains("private-status"))
              assert_false(diagnostic.contains("private-error-body"))
            }
            check_item_request(
              requests.last().unwrap(),
              list_validator(conditional),
            )
          }
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_LIST_CHECK_PATH,
            GROUP_LIST_CHECK_PATH,
          ])
        },
      )
    }
  })
}

///|
async test "Z018 explicit foreign 200 is rejected before reading the stalled page body" {
  with_group_list_cache(cache => {
    for conditional in [false, true] {
      with_raw_group_service(
        conn => {
          conn.write(
            b"HTTP/1.1 200 OK\r\nZotero-Server-ID: foreign\r\nLast-Modified-Version: 10\r\nTotal-Results: 0\r\nContent-Length: 500\r\nConnection: close\r\n\r\n",
          )
          @async.sleep(6000)
        },
        (client, requests) => {
          let f = expect_failure(() => {
            read_group_page(group_a_items(client), cache, conditional)
          })
          assert_list_failure(
            f,
            reason => reason is InstanceChanged,
            list_operation(conditional),
            Some(200),
          )
          assert_true(f.retry_after_seconds is None)
          assert_eq(requests, [
            "GET /api/ HTTP/1.1",
            "GET \{GROUP_LIST_CHECK_PATH} HTTP/1.1",
          ])
        },
      )
    }
  })
}

///|
async test "Z018 explicit foreign 304 and 503 neither retry nor rebind nor publish cooldown" {
  with_group_list_cache(cache => {
    for status in [304, 503] {
      for conditional in [false, true] {
        let mut attempts = 0
        with_groups(
          (req, conn) => {
            attempts += 1
            assert_eq(req.path, GROUP_LIST_CHECK_PATH)
            if attempts == 1 {
              check_item_request(req, list_validator(conditional))
              conn.send_response(status, "Foreign", extra_headers={
                "Zotero-Server-ID": "foreign",
                "Retry-After": "3600",
              })
            } else {
              check_item_request(req, None)
              group_list_page(conn)
            }
          },
          (client, requests) => {
            let items = group_a_items(client)
            let f = expect_failure(() => {
              read_group_page(items, cache, conditional)
            })
            assert_list_failure(
              f,
              reason => reason is InstanceChanged,
              list_operation(conditional),
              Some(status),
            )
            assert_true(f.retry_after_seconds is None)
            assert_eq(requests.map(req => req.path), [
              "/api/",
              GROUP_LIST_CHECK_PATH,
            ])
            let p = items.list(limit=2, keyword="private-query")
            assert_eq(p.server_id.0, "groups-fixture")
            assert_eq(requests.map(req => req.path), [
              "/api/",
              GROUP_LIST_CHECK_PATH,
              GROUP_LIST_CHECK_PATH,
            ])
          },
        )
      }
    }
  })
}

///|
async test "Z018 same-instance zero-delay retries keep the conditional page validator" {
  with_group_list_cache(cache => {
    for conditional in [false, true] {
      let mut attempts = 0
      with_groups(
        (req, conn) => {
          assert_eq(req.path, GROUP_LIST_CHECK_PATH)
          check_item_request(req, list_validator(conditional))
          attempts += 1
          if attempts == 1 {
            conn.send_response(503, "Retry", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Retry-After": "0",
            })
          } else {
            group_list_page(conn)
          }
        },
        (client, requests) => {
          read_group_page(group_a_items(client), cache, conditional)
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_LIST_CHECK_PATH,
            GROUP_LIST_CHECK_PATH,
          ])
        },
      )
    }
  })
}

///|
async test "Z018 Items::list all retries only its interrupted page" {
  let first = GROUP_A_ITEMS +
    "?start=0&limit=100&sort=dateModified&direction=desc"
  let next = GROUP_A_ITEMS + "?start=1&limit=1&sort=dateModified&direction=desc"
  let mut later_attempts = 0
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      if req.path == first {
        let row = group_page_book("AAAA2345", "First")
        group_list_page(conn, body="[\{row}]", total="2")
      } else {
        assert_eq(req.path, next)
        later_attempts += 1
        if later_attempts == 1 {
          conn.send_response(503, "Retry", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Retry-After": "0",
          })
        } else {
          let row = group_page_book("BBBB2345", "Second")
          group_list_page(conn, body="[\{row}]", total="2")
        }
      }
    },
    (client, requests) => {
      let p = group_a_items(client).list(all=true)
      assert_eq(p.entries.map(item => item.key.0), ["AAAA2345", "BBBB2345"])
      assert_eq(requests.map(req => req.path), ["/api/", first, next, next])
    },
  )
}
