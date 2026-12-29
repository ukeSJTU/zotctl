///|
async fn read_group_item(
  items : @zotctl.Items,
  cache : @zotctl.Item,
  conditional : Bool,
) -> Unit {
  if conditional {
    ignore(items.get_if_modified(cache.key, cache))
  } else {
    ignore(items.get(cache.key))
  }
}

///|
async test "Z038 discovery failures and detail 404 or 412 never fall back" {
  let id = @zotctl.GroupId::parse("7")
  let key = @zotctl.ItemKey::parse("ABCD2345")
  with_groups(
    (_, conn) => {
      group_item_reply(conn, item_detail_body("group", "7", "7", "Cache"), "7")
    },
    (source, _) => {
      let cache = source.group_library(id).items().get(key)
      for conditional in [false, true] {
        with_groups(
          (_, _) => fail("unexpected detail request after failed discovery"),
          (target, requests) => {
            let f = expect_failure(() => {
              read_group_item(
                target.group_library(id).items(),
                cache,
                conditional,
              )
            })
            assert_true(
              f.reason is ApiDisabled &&
              f.http_status == Some(403) &&
              f.item_key is None,
            )
            assert_eq(f.operation, "server_info")
            assert_eq(requests.map(req => req.path), ["/api/"])
          },
          root=403,
        )
        for status in [404, 412] {
          with_groups(
            (req, conn) => {
              check_item_request(
                req,
                if conditional {
                  Some("7")
                } else {
                  None
                },
              )
              conn.send_response(status, "item-status-marker")
              conn.text.write("item-body-marker")
            },
            (target, requests) => {
              let f = expect_failure(() => {
                read_group_item(
                  target.group_library(id).items(),
                  cache,
                  conditional,
                )
              })
              assert_eq(
                f.operation,
                if conditional {
                  "items.get_if_modified"
                } else {
                  "items.get"
                },
              )
              assert_eq(f.http_status, Some(status))
              let diagnostic = "\{Repr(f)}"
              assert_false(diagnostic.contains("item-status-marker"))
              assert_false(diagnostic.contains("item-body-marker"))
              assert_true(f.item_key is Some(missing) && missing.0 == key.0)
              assert_true(
                if status == 404 {
                  f.reason is NotFound
                } else {
                  f.reason is InstanceChanged
                },
              )
              assert_eq(requests.map(req => req.path), [
                "/api/",
                GROUP_B_ITEM_PATH,
              ])
            },
          )
        }
      }
    },
  )
}

///|
async test "Z038 same-instance zero-delay retry keeps the exact detail request" {
  let id = @zotctl.GroupId::parse("7")
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let valid = item_detail_body("group", "7", "7", "Cache")
  with_groups((_, conn) => group_item_reply(conn, valid, "7"), (source, _) => {
    let cache = source.group_library(id).items().get(key)
    for conditional in [false, true] {
      let mut attempts = 0
      with_groups(
        (req, conn) => {
          check_item_request(req, if conditional { Some("7") } else { None })
          attempts += 1
          if attempts == 1 {
            conn.send_response(503, "Retry", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Retry-After": "0",
            })
          } else if conditional {
            conn.send_response(304, "Not Modified")
          } else {
            group_item_reply(conn, valid, "7")
          }
        },
        (target, requests) => {
          let items = target.group_library(id).items()
          if conditional {
            assert_true(items.get_if_modified(key, cache) is NotModified)
          } else {
            assert_eq(items.get(key).version.0, 7L)
          }
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_B_ITEM_PATH,
            GROUP_B_ITEM_PATH,
          ])
        },
      )
    }
  })
}

///|
async test "Z038 conflicting 304 and 503 do not retry, rebind, or publish cooldown" {
  let id = @zotctl.GroupId::parse("7")
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let valid = item_detail_body("group", "7", "7", "Cache")
  for conditional in [false, true] {
    for status in [304, 503] {
      let mut attempts = 0
      with_groups(
        (req, conn) => {
          attempts += 1
          let expected = if attempts == 2 && conditional {
            Some("7")
          } else {
            None
          }
          check_item_request(req, expected)
          if attempts == 2 {
            conn.send_response(status, "fixture-private-text", extra_headers={
              "Zotero-Server-ID": "other-server",
              "Retry-After": "3600",
            })
          } else {
            group_item_reply(conn, valid, "7")
          }
        },
        (client, requests) => {
          let items = client.group_library(id).items()
          let cache = items.get(key)
          let f = expect_failure(() => {
            read_group_item(items, cache, conditional)
          })
          assert_true(
            f.reason is InstanceChanged &&
            f.http_status == Some(status) &&
            f.retry_after_seconds is None &&
            f.item_key is None,
          )
          assert_eq(
            f.operation,
            if conditional {
              "items.get_if_modified"
            } else {
              "items.get"
            },
          )
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_B_ITEM_PATH,
            GROUP_B_ITEM_PATH,
          ])
          let after = items.get(key)
          assert_eq(after.server_id.0, "groups-fixture")
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_B_ITEM_PATH,
            GROUP_B_ITEM_PATH,
            GROUP_B_ITEM_PATH,
          ])
        },
      )
    }
  }
}

///|
async test "Z038 conflicting 200 headers end ordinary and conditional reads even when the body stalls" {
  let id = @zotctl.GroupId::parse("7")
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let body = item_detail_body("group", "7", "7", "Cache")
  with_groups((_, conn) => group_item_reply(conn, body, "7"), (source, _) => {
    let cache = source.group_library(id).items().get(key)
    for conditional in [false, true] {
      with_raw_group_service(
        conn => {
          conn.write(
            b"HTTP/1.1 200 OK\r\nZotero-Server-ID: other-server\r\nLast-Modified-Version: 7\r\nContent-Length: 500\r\nConnection: close\r\n\r\n",
          )
          // A client waiting for the body would hit the fixture timeout.
          @async.sleep(6000)
        },
        (client, requests) => {
          let f = expect_failure(() => {
            read_group_item(
              client.group_library(id).items(),
              cache,
              conditional,
            )
          })
          assert_true(f.reason is InstanceChanged && f.http_status == Some(200))
          assert_eq(
            f.operation,
            if conditional {
              "items.get_if_modified"
            } else {
              "items.get"
            },
          )
          assert_true(f.item_key is None && f.retry_after_seconds is None)
          assert_eq(requests, [
            "GET /api/ HTTP/1.1", "GET /api/groups/7/items/ABCD2345 HTTP/1.1",
          ])
        },
        inspect_detail=request => {
          let lines = request.to_lower().split("\r\n").to_array()
          assert_true(
            lines.any(line => line == "zotero-server-id: groups-fixture"),
          )
          assert_true(lines.any(line => line == "zotero-api-version: 3"))
          let conditions = lines.filter(line => line.has_prefix("if-"))
          assert_eq(
            conditions,
            if conditional {
              ["if-modified-since-version: 7"]
            } else {
              []
            },
          )
        },
      )
    }
  })
}
