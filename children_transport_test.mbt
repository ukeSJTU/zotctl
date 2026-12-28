///|
async test "Z045 all children retries only the same later page on matching instance 503" {
  let first = "\{PERSONAL_ITEMS}/ABCD2345/children?start=0&limit=100&sort=dateModified&direction=desc"
  let next = "\{PERSONAL_ITEMS}/ABCD2345/children?start=1&limit=1&sort=dateModified&direction=desc"
  let note = child_row("NATE2345", "user", "0", "note", "\"ABCD2345\"")
  let file = child_row("FILE2345", "user", "0", "attachment", "\"ABCD2345\"")
  let mut attempts = 0
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      if req.path == first {
        group_list_page(conn, body="[\{note}]", total="2")
      } else {
        assert_eq(req.path, next)
        attempts += 1
        if attempts == 1 {
          conn.send_response(503, "Busy", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Retry-After": "0",
          })
        } else {
          group_list_page(conn, body="[\{file}]", total="2")
        }
      }
    },
    (client, requests) => {
      let page = client
        .personal_library()
        .items()
        .children(@zotctl.ItemKey::parse("ABCD2345"), all=true)
      assert_eq(page.entries.map(item => item.key.0), ["NATE2345", "FILE2345"])
      assert_eq(page.server_id.0, "groups-fixture")
      assert_eq(page.version.0, 9007199254740997L)
      assert_true(page.warnings.is_empty())
      assert_eq(requests.map(req => req.path), ["/api/", first, next, next])
    },
  )
}

///|
async test "Z046 children reject a foreign 200 at the headers and retain the original binding" {
  let path = "\{GROUP_A_ITEMS}/ABCD2345/children\{DEFAULT_ITEM_PAGE}"
  let mut attempts = 0
  let release = @async.Semaphore(1, initial_value=0)
  with_raw_group_service(
    conn => {
      attempts += 1
      if attempts == 1 {
        conn.write(
          b"HTTP/1.1 200 Private-Status\r\nZotero-Server-ID: foreign\r\nContent-Length: 500\r\nConnection: close\r\n\r\n",
        )
        // The body remains unavailable until the caller observes the error.
        release.acquire()
      } else {
        conn.write(
          b"HTTP/1.1 200 OK\r\nZotero-Server-ID: groups-fixture\r\nTotal-Results: 0\r\nLast-Modified-Version: 9007199254740997\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]",
        )
      }
    },
    (client, requests) => {
      let items = group_a_items(client)
      let parent = @zotctl.ItemKey::parse("ABCD2345")
      let f = expect_failure(() => ignore(items.children(parent)))
      assert_list_failure(
        f,
        reason => reason is InstanceChanged,
        "items.children",
        Some(200),
      )
      assert_true(f.retry_after_seconds is None)
      assert_false("\{Repr(f)}".contains("Private-Status"))
      assert_eq(requests, ["GET /api/ HTTP/1.1", "GET \{path} HTTP/1.1"])
      release.release()
      let page = items.children(parent)
      assert_eq(page.server_id.0, "groups-fixture")
      assert_eq(page.version.0, 9007199254740997L)
      assert_eq(requests, [
        "GET /api/ HTTP/1.1",
        "GET \{path} HTTP/1.1",
        "GET \{path} HTTP/1.1",
      ])
    },
    inspect_detail=request => {
      let request = request.to_lower()
      assert_true(request.contains("\r\nzotero-server-id: groups-fixture\r\n"))
      assert_true(request.contains("\r\nzotero-api-version: 3\r\n"))
      for
        header in [
          "authorization", "zotero-api-key", "zotero-write-token", "cookie",
        ] {
        assert_false(request.contains("\r\n\{header}:"))
      }
      assert_false(request.contains("\r\nif-"))
    },
  )
}

///|
async test "Z046 children map collection statuses without fallback, rebinding or foreign cooldown" {
  let path = "\{GROUP_B_ITEMS}/ABCD2345/children\{DEFAULT_ITEM_PAGE}"
  for status in [404, 412, 304, 503] {
    let mut attempts = 0
    with_groups(
      (req, conn) => {
        assert_eq(req.path, path)
        check_item_request(req, None)
        assert_eq(conn.read_all(), b"")
        attempts += 1
        if attempts == 1 {
          let headers : Map[@http.CaseInsensitiveString, String] = {
            "Zotero-Server-ID": "groups-fixture",
          }
          if status == 503 {
            headers["Zotero-Server-ID"] = "foreign"
            headers["Retry-After"] = "60"
          }
          conn.send_response(status, "private-status", extra_headers=headers)
          if status != 304 {
            conn.text.write("private-body")
          }
        } else {
          group_list_page(conn)
        }
      },
      (client, requests) => {
        let items = group_b_items(client)
        let parent = @zotctl.ItemKey::parse("ABCD2345")
        let f = expect_failure(() => ignore(items.children(parent)))
        assert_list_failure(
          f,
          reason => {
            match status {
              404 => reason is HttpError
              304 => reason is InvalidResponse
              _ => reason is InstanceChanged
            }
          },
          "items.children",
          Some(status),
        )
        assert_true(f.retry_after_seconds is None)
        assert_false("\{Repr(f)}".contains("private-"))
        assert_eq(requests.map(req => req.path), ["/api/", path])
        let p = items.children(parent)
        assert_eq(p.server_id.0, "groups-fixture")
        assert_eq(requests.map(req => req.path), ["/api/", path, path])
      },
    )
  }
}

///|
async test "Z045 children preserve root discovery failures without probing a resource" {
  with_groups(
    (_, _) => fail("unexpected resource request"),
    (client, requests) => {
      let parent = @zotctl.ItemKey::parse("ABCD2345")
      let f = expect_failure(() => {
        ignore(client.personal_library().items().children(parent))
      })
      assert_list_failure(
        f,
        reason => reason is ApiDisabled,
        "server_info",
        Some(403),
      )
      assert_false("\{Repr(f)}".contains("fixture-private-text"))
      assert_eq(requests.map(req => req.path), ["/api/"])
      assert_true(requests[0].meth is Get)
    },
    root=403,
  )
}
