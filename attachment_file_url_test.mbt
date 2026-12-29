///|
const PERSONAL_FILE_URL = "/api/users/0/items/ABCD2345/file/view/url"

///|
const GROUP_FILE_URL = "/api/groups/9007199254740993/items/ABCD2345/file/view/url"

///|
async test "Z101 Z102 Attachments::file_url reads only the selected library and preserves the exact URL" {
  let urls = [
    "file:///example/%e4%b8%ad%20space%2C%25+name.pdf", "file:///C:/Example/view.pdf",
  ]
  for bound in [false, true] {
    with_groups(
      (req, conn) => {
        assert_true(req.meth is Get)
        assert_eq(conn.read_all(), b"")
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        for
          name in [
            "Authorization", "Cookie", "Zotero-API-Key", "Zotero-Local-API-Key",
            "Zotero-Write-Token", "If-Match", "If-None-Match", "If-Modified-Since",
            "If-Unmodified-Since", "If-Modified-Since-Version", "If-Unmodified-Since-Version",
          ] {
          assert_eq(req.headers.get(@http.CaseInsensitiveString(name)), None)
        }
        let i = match req.path {
          PERSONAL_FILE_URL => 0
          GROUP_FILE_URL => 1
          _ => fail("unexpected resource request")
        }
        conn.send_response(200, "OK", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Content-Type": "text/plain",
        })
        conn.text.write(urls[i])
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("9007199254740993")
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let personal = client.personal_library().attachments()
        let group = client.group_library(id).attachments()
        assert_true(requests.is_empty())
        if bound {
          assert_eq(client.server_info().server_id.0, "groups-fixture")
        }
        let personal_result = personal.file_url(key)
        let group_result = group.file_url(key)
        assert_true(personal_result.library is Personal)
        assert_true(
          group_result.library is Group(group_id) && group_id.0 == id.0,
        )
        for i, result in [personal_result, group_result] {
          assert_eq(result.url, urls[i])
          assert_eq(result.key.0, key.0)
          assert_eq(result.server_id.0, "groups-fixture")
        }
        assert_eq(requests.map(req => req.path), [
          "/api/",
          PERSONAL_FILE_URL,
          GROUP_FILE_URL,
        ])
      },
    )
  }
}

///|
async fn read_personal_file_url(
  client : @zotctl.Client,
) -> @zotctl.AttachmentLocation {
  client
  .personal_library()
  .attachments()
  .file_url(@zotctl.ItemKey::parse("ABCD2345"))
}

///|
async test "Attachments::file_url preserves discovery failure without a resource request" {
  with_groups(
    (_, _) => fail("unexpected request after failed discovery"),
    (client, requests) => {
      let f = expect_failure(() => ignore(read_personal_file_url(client)))
      assert_eq(f.operation, "server_info")
      assert_true(f.reason is ApiDisabled)
      assert_eq(f.http_status, Some(403))
      assert_true(f.item_key is None && f.retry_after_seconds is None)
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}

///|
async test "Attachments::file_url rejects invalid bodies even with a valid Location" {
  for
    body in [
      "", "relative/private-marker", "file://remote/private-marker", "file:///",
      "file:////private-marker", "file:///private-marker,part", "file:///private-marker%g0",
      "file:///private-marker%00", "\uFEFFfile:///private-marker", " file:///private-marker",
      "file:///private-marker\t", "file:///private-marker\n", "file:///private-marker\r\n",
      "file:///private-marker\nfile:///private-marker-two",
    ] {
    with_groups(
      (_, conn) => {
        conn.send_response(200, "private-marker-status", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Content-Type": "text/plain",
          "Location": "file:///private-marker-fallback",
        })
        conn.text.write(body)
      },
      (client, requests) => {
        expect_file_url_failure(
          client,
          reason => reason is InvalidResponse,
          Some(200),
        )
        assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
      },
    )
  }
}

///|
async test "Attachments::file_url rejects 201 with a valid media type and URL" {
  with_groups(
    (_, conn) => {
      conn.send_response(201, "private-marker-status", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Content-Type": "text/plain",
      })
      conn.text.write("file:///private-marker-body")
    },
    (client, requests) => {
      expect_file_url_failure(
        client,
        reason => reason is InvalidResponse,
        Some(201),
      )
      assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
    },
  )
}

///|
async test "Attachments::file_url rejects a 302 without following the loopback Location" {
  let target = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  with_groups(
    (_, conn) => conn.send_response(200, "unexpected redirected request"),
    (_, target_requests) => {
      with_groups(
        (_, conn) => {
          conn.send_response(302, "private-marker-status", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Location": "http://\{target.local_addr()}/private-marker-target",
          })
        },
        (client, requests) => {
          expect_file_url_failure(
            client,
            reason => reason is InvalidResponse,
            Some(302),
          )
          assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
        },
      )
      assert_true(target_requests.is_empty())
    },
    server=target,
  )
}

///|
async test "Attachments::file_url maps HTTP failures without item keys and prioritizes instance conflicts" {
  for
    (status, instance) in [
      (304, "groups-fixture"),
      (304, "private-marker-other"),
      (304, ""),
      (404, "groups-fixture"),
      (404, "private-marker-other"),
      (404, ""),
      (400, ""),
      (401, ""),
      (403, ""),
      (412, ""),
      (501, ""),
    ] {
    with_groups(
      (_, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Location": "file:///private-marker-location",
          "X-Message": "private-marker-header",
        }
        if !instance.is_empty() {
          headers["Zotero-Server-ID"] = instance
        }
        conn.send_response(
          status,
          "private-marker-status",
          extra_headers=headers,
        )
        if status != 304 {
          conn.text.write("private-marker-body")
        }
      },
      (client, requests) => {
        expect_file_url_failure(
          client,
          reason => {
            if instance == "private-marker-other" {
              reason is InstanceChanged
            } else {
              match status {
                304 => reason is InvalidResponse
                401 => reason is AuthRequired
                412 => reason is InstanceChanged
                501 => reason is UnsupportedVersion
                _ => reason is HttpError
              }
            }
          },
          Some(status),
        )
        assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
      },
    )
  }
}

///|
async test "Attachments::file_url retries only the original read and only shares a same-instance cooldown" {
  for (conflict, delay) in [(true, 45), (false, 0), (false, 45)] {
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    let mut attempts = 0
    let url = "file:///example/retry.pdf"
    with_groups(
      (req, conn) => {
        assert_true(req.meth is Get)
        assert_eq(req.path, PERSONAL_FILE_URL)
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        assert_eq(conn.read_all(), b"")
        attempts += 1
        if attempts == 1 {
          conn.send_response(503, "private-marker-status", extra_headers={
            "Zotero-Server-ID": if conflict {
              "private-marker-other"
            } else {
              "groups-fixture"
            },
            "Retry-After": delay.to_string(),
          })
        } else {
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Content-Type": "text/plain",
          })
          conn.text.write(url)
        }
      },
      (client, requests) => {
        let next = @zotctl.Client::new(
          base_url="http://\{server.local_addr()}/api/",
        )
        if conflict {
          expect_file_url_failure(
            client,
            reason => reason is InstanceChanged,
            Some(503),
          )
          assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
          let result = read_personal_file_url(client)
          assert_eq(result.server_id.0, "groups-fixture")
          assert_eq(result.url, url)
          // A new client also verifies that no shared cooldown was published.
          assert_eq(read_personal_file_url(next).url, url)
          assert_eq(requests.map(req => req.path), [
            "/api/",
            PERSONAL_FILE_URL,
            PERSONAL_FILE_URL,
            "/api/",
            PERSONAL_FILE_URL,
          ])
        } else if delay == 0 {
          assert_eq(read_personal_file_url(client).url, url)
          assert_eq(requests.map(req => req.path), [
            "/api/",
            PERSONAL_FILE_URL,
            PERSONAL_FILE_URL,
          ])
        } else {
          expect_file_url_failure(
            client,
            reason => reason is HttpError,
            Some(503),
            delay=Some(45N),
          )
          let blocked = @async.with_timeout(1000, () => {
            expect_failure(() => ignore(read_personal_file_url(next)))
          })
          assert_eq(blocked.operation, "server_info")
          assert_true(
            blocked.reason is HttpError &&
            blocked.http_status is None &&
            blocked.item_key is None,
          )
          assert_true(
            blocked.retry_after_seconds is Some(seconds) &&
            seconds > 30N &&
            seconds <= 45N,
          )
          assert_eq(requests.map(req => req.path), ["/api/", PERSONAL_FILE_URL])
        }
      },
      server~,
    )
  }
}
