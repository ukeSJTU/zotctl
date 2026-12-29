///|
async fn read_attachment_location(
  attachments : @zotctl.Attachments,
  view : Bool,
) -> @zotctl.AttachmentLocation {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  if view {
    attachments.view_location(key)
  } else {
    attachments.file_location(key)
  }
}

///|
async test "Z095 Z096 Z099 Z100 locations preserve the URL and request identity across libraries" {
  let urls = [
    "file:///example/%e4%b8%ad%20space%2C%25+name.pdf", "file:///C:/Example/view.pdf",
    "file:///example/group%20file.pdf", "file:///example/group%20view.pdf",
  ]
  let mut next = 0
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(conn.read_all(), b"")
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      for
        name in [
          "Authorization", "Cookie", "Zotero-API-Key", "Zotero-Local-API-Key", "Zotero-Write-Token",
          "If-Match", "If-None-Match", "If-Modified-Since", "If-Unmodified-Since",
          "If-Modified-Since-Version", "If-Unmodified-Since-Version",
        ] {
        assert_eq(req.headers.get(@http.CaseInsensitiveString(name)), None)
      }
      guard urls.get(next) is Some(url) else {
        fail("unexpected extra attachment location request")
      }
      conn.send_response(302, "Found", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Location": url,
      })
      next += 1
    },
    (client, requests) => {
      let id = @zotctl.GroupId::parse("9007199254740993")
      let personal = client.personal_library().attachments()
      let group = client.group_library(id).attachments()
      assert_true(requests.is_empty())
      assert_eq(client.server_info().server_id.0, "groups-fixture")
      let results = [
        read_attachment_location(personal, false),
        read_attachment_location(personal, true),
        read_attachment_location(group, false),
        read_attachment_location(group, true),
      ]
      for i, result in results {
        assert_eq(result.url, urls[i])
        assert_eq(result.key.0, "ABCD2345")
        assert_eq(result.server_id.0, "groups-fixture")
        if i < 2 {
          assert_true(result.library is Personal)
        } else {
          assert_true(
            result.library is Group(group_id) && group_id.0 == 9007199254740993L,
          )
        }
      }
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items/ABCD2345/file", "/api/users/0/items/ABCD2345/file/view",
        "/api/groups/9007199254740993/items/ABCD2345/file", "/api/groups/9007199254740993/items/ABCD2345/file/view",
      ])
    },
  )
}

///|
async test "attachment discovery binds once and preserves root errors" {
  for root in [200, 403] {
    for view in [false, true] {
      with_groups(
        (_, conn) => {
          conn.send_response(302, "Found", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Location": "file:///example/path",
          })
        },
        (client, requests) => {
          let attachments = client.personal_library().attachments()
          assert_true(requests.is_empty())
          if root == 200 {
            assert_eq(
              read_attachment_location(attachments, view).server_id.0,
              "groups-fixture",
            )
            assert_eq(requests.map(req => req.path), [
              "/api/",
              attachment_path(view),
            ])
          } else {
            let f = expect_failure(() => {
              ignore(read_attachment_location(attachments, view))
            })
            assert_eq(f.operation, "server_info")
            assert_true(
              f.reason is ApiDisabled &&
              f.http_status == Some(403) &&
              f.item_key is None,
            )
            assert_eq(requests.map(req => req.path), ["/api/"])
          }
        },
        root~,
      )
    }
  }
}

///|
fn attachment_path(view : Bool) -> String {
  if view {
    "/api/users/0/items/ABCD2345/file/view"
  } else {
    "/api/users/0/items/ABCD2345/file"
  }
}

///|
async fn assert_personal_attachment_error(
  client : @zotctl.Client,
  view : Bool,
  matches : (@zotctl.Reason) -> Bool,
  status : Int32?,
  delay~ : BigInt? = None,
) -> Unit {
  let f = expect_failure(() => {
    ignore(
      read_attachment_location(client.personal_library().attachments(), view),
    )
  })
  assert_eq(
    f.operation,
    if view {
      "attachments.view_location"
    } else {
      "attachments.file_location"
    },
  )
  assert_true(matches(f.reason))
  assert_eq(f.http_status, status)
  assert_eq(f.retry_after_seconds, delay)
  assert_true(f.item_key is None)
  let diagnostic = "\{Repr(f)}"
  assert_false(diagnostic.contains("private-marker"))
  assert_false(diagnostic.contains("groups-fixture"))
  assert_false(diagnostic.contains("ABCD2345"))
}

///|
async test "only unambiguous local file URI syntax succeeds for either attachment read" {
  let invalid = [
    None,
    Some(""),
    Some("file://local/private-marker"),
    Some("FILE:///private-marker"),
    Some("file:/private-marker"),
    Some("file:///"),
    Some("file:////private-marker"),
    Some("file:///private-marker,part"),
    Some("file:///private-marker part"),
    Some("file:///private-marker\tpart"),
    Some("file:///private-marker\\part"),
    Some("file:///private-marker文"),
    Some("file:///private-marker?query"),
    Some("file:///private-marker#fragment"),
    Some("file:///private-marker%"),
    Some("file:///private-marker%0"),
    Some("file:///private-marker%g0"),
    Some("file:///private-marker%00"),
    Some("file:///private-marker[part]"),
  ]
  let valid = "file:///C:/Example/-._~!$&'()*+;=:@/%2c%25%ff"
  for view in [false, true] {
    let mut count = 0
    with_groups(
      (_, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "groups-fixture",
        }
        if (if count < invalid.length() { invalid[count] } else { Some(valid) })
          is Some(url) {
          headers["Location"] = url
        }
        count += 1
        conn.send_response(302, "private-marker-status", extra_headers=headers)
        conn.text.write("private-marker-body")
      },
      (client, requests) => {
        let attachments = client.personal_library().attachments()
        for i in 0..<invalid.length() {
          assert_personal_attachment_error(
            client,
            view,
            reason => reason is InvalidResponse,
            Some(302),
          )
          assert_eq(requests.length(), i + 2)
        }
        let result = read_attachment_location(attachments, view)
        assert_eq(result.url, valid)
        assert_eq(requests.length(), invalid.length() + 2)
        assert_eq(requests[0].path, "/api/")
        assert_true(
          requests[1:].iter().all(req => req.path == attachment_path(view)),
        )
      },
    )
  }
}

///|
async test "non-redirect success and unrequested redirect statuses are invalid attachment replies" {
  for view in [false, true] {
    for status in [200, 201, 204, 300, 304] {
      with_groups(
        (_, conn) => {
          conn.send_response(status, "private-marker-status", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Location": "file:///private-marker-path",
          })
        },
        (client, requests) => {
          assert_personal_attachment_error(
            client,
            view,
            reason => reason is InvalidResponse,
            Some(status),
          )
          assert_eq(requests.map(req => req.path), [
            "/api/",
            attachment_path(view),
          ])
        },
      )
    }
  }
}

///|
async test "attachment HTTP failures are not item-detail or write-permission errors" {
  for view in [false, true] {
    for status in [400, 401, 403, 404, 410, 412, 500, 501] {
      with_groups(
        (_, conn) => {
          conn.send_response(status, "private-marker-status", extra_headers={
            "Location": "file:///private-marker-path",
            "X-Message": "private-marker-header",
          })
          conn.text.write("private-marker-body")
        },
        (client, requests) => {
          assert_personal_attachment_error(
            client,
            view,
            reason => {
              match status {
                401 => reason is AuthRequired
                412 => reason is InstanceChanged
                501 => reason is UnsupportedVersion
                _ => reason is HttpError
              }
            },
            Some(status),
          )
          assert_eq(requests.map(req => req.path), [
            "/api/",
            attachment_path(view),
          ])
        },
      )
    }
  }
}
