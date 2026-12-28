///|
async test "Z038 same library cache works on another client with exact validator" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let id = @zotctl.GroupId::parse("9007199254740993")
  let cached_version = "9007199254740995"
  with_groups(
    (_, conn) => {
      group_item_reply(
        conn,
        item_detail_body("group", "9007199254740993", cached_version, "Before"),
        cached_version,
      )
    },
    (source, _) => {
      let cached = source.group_library(id).items().get(key)
      with_groups(
        (req, conn) => {
          assert_eq(req.path, GROUP_A_ITEM_PATH)
          assert_eq(conn.read_all(), b"")
          let expected = if req.headers.get("If-Modified-Since-Version") is None {
            None
          } else {
            Some(cached_version)
          }
          check_item_request(req, expected)
          conn.send_response(304, "Not modified")
        },
        (target, requests) => {
          let items = target.group_library(id).items()
          assert_true(items.get_if_modified(key, cached) is NotModified)
          let f = expect_failure(() => ignore(items.get(key)))
          assert_true(f.reason is InvalidResponse && f.http_status == Some(304))
          assert_eq(f.operation, "items.get")
          assert_eq(requests.map(req => req.path), [
            "/api/",
            GROUP_A_ITEM_PATH,
            GROUP_A_ITEM_PATH,
          ])
          check_item_request(requests[1], Some(cached_version))
          check_item_request(requests[2], None)
        },
      )
      with_groups(
        (req, conn) => {
          check_item_request(req, Some(cached_version))
          group_item_reply(
            conn,
            item_detail_body(
              "group", "9007199254740993", "9007199254740996", "After",
            ),
            "9007199254740996",
          )
        },
        (target, requests) => {
          guard target.group_library(id).items().get_if_modified(key, cached)
            is Modified(item) else {
            fail("expected refreshed detail")
          }
          assert_true(item.library is Group(g) && g.0 == id.0)
          assert_eq(item.version.0, 9007199254740996L)
          assert_eq(item.server_id.0, cached.server_id.0)
          assert_true(item.data is Bibliography(data) && data.title == "After")
          assert_eq(requests.map(req => req.path), ["/api/", GROUP_A_ITEM_PATH])
        },
      )
    },
  )
}

///|
async test "Z037 Z038 typed cache scope rejects all cross-library directions before discovery" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  let other_key = @zotctl.ItemKey::parse("EFGH5678")
  let group_a = @zotctl.GroupId::parse("9007199254740993")
  let group_b = @zotctl.GroupId::parse("7")
  let forged : Json = { "type": "group", "id": 7 }
  for cached_version in ["7", "0"] {
    with_groups(
      (req, conn) => {
        let (kind, id) = match req.path {
          PERSONAL_ITEM_PATH => ("user", "0")
          GROUP_A_ITEM_PATH => ("group", "9007199254740993")
          GROUP_B_ITEM_PATH => ("group", "7")
          _ => fail("unexpected cache seed route")
        }
        group_item_reply(
          conn,
          item_detail_body(kind, id, cached_version, "Cache"),
          cached_version,
        )
      },
      (client, _) => {
        let caches = [
          client.personal_library().items().get(key),
          client.group_library(group_a).items().get(key),
          client.group_library(group_b).items().get(key),
        ]
        for cached in caches {
          guard cached.raw is Object(fields) else {
            fail("expected raw object")
          }
          fields["library"] = forged
        }
        with_groups(
          (req, conn) => {
            assert_eq(req.path, GROUP_A_ITEM_PATH)
            check_item_request(req, Some("7"))
            conn.send_response(304, "Not Modified")
          },
          (target, requests) => {
            let handles = [
              target.personal_library().items(),
              target.group_library(group_a).items(),
              target.group_library(group_b).items(),
            ]
            for bound in [false, true] {
              if bound {
                ignore(target.server_info())
              }
              for source, cached in caches {
                for dest, handle in handles {
                  if source == dest {
                    continue
                  }
                  for requested in [key, other_key] {
                    let f = expect_failure(() => {
                      ignore(handle.get_if_modified(requested, cached))
                    })
                    assert_true(
                      if requested.0 != key.0 || cached_version == "0" {
                        f.reason is InputError
                      } else {
                        f.reason is LibraryMismatch
                      },
                    )
                    assert_eq(f.operation, "items.get_if_modified")
                    assert_true(f.http_status is None && f.item_key is None)
                  }
                }
              }
              assert_eq(
                requests.map(req => req.path),
                if bound {
                  ["/api/"]
                } else {
                  []
                },
              )
            }
            if cached_version == "7" {
              assert_true(
                handles[1].get_if_modified(key, caches[1]) is NotModified,
              )
              assert_eq(requests.map(req => req.path), [
                "/api/",
                GROUP_A_ITEM_PATH,
              ])
            }
          },
        )
      },
    )
  }
}

///|
async test "Z038 same library cache from another instance stops before detail" {
  let id = @zotctl.GroupId::parse("7")
  let key = @zotctl.ItemKey::parse("ABCD2345")
  with_groups(
    (_, conn) => {
      group_item_reply(conn, item_detail_body("group", "7", "7", "Cache"), "7")
    },
    (source, _) => {
      let cache = source.group_library(id).items().get(key)
      for bound in [false, true] {
        with_groups(
          (_, _) => fail("unexpected detail request"),
          (target, requests) => {
            if bound {
              ignore(target.server_info())
            }
            let wrong_library = expect_failure(() => {
              ignore(
                target.personal_library().items().get_if_modified(key, cache),
              )
            })
            assert_true(wrong_library.reason is LibraryMismatch)
            assert_eq(requests.length(), if bound { 1 } else { 0 })
            let items = target.group_library(id).items()
            for _ in 0..<2 {
              let f = expect_failure(() => {
                ignore(items.get_if_modified(key, cache))
              })
              assert_true(
                f.reason is InstanceChanged &&
                f.http_status is None &&
                f.item_key is None,
              )
              assert_eq(f.operation, "items.get_if_modified")
              assert_eq(requests.map(req => req.path), ["/api/"])
            }
          },
          instance="other-server",
        )
      }
    },
  )
}
