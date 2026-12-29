///|
const RAW_PERSONAL_FILE_URL = "GET /api/users/0/items/ABCD2345/file/view/url HTTP/1.1"

///|
async fn stall_file_url_response(
  conn : @socket.Tcp,
  headers : String,
  partial_body~ : String = "",
  sent? : @async.Semaphore,
) -> Unit {
  conn.write(
    @utf8.encode(
      "HTTP/1.1 200 private-marker-status\r\n\{headers}Content-Length: 900\r\nConnection: close\r\n\r\n\{partial_body}",
    ),
  )
  if sent is Some(signal) {
    signal.release()
  }
  @async.sleep(6000)
}

///|
async fn expect_file_url_failure(
  client : @zotctl.Client,
  matches : (@zotctl.Reason) -> Bool,
  status : Int32?,
  delay~ : BigInt? = None,
) -> Unit {
  let f = expect_failure(() => ignore(read_personal_file_url(client)))
  assert_eq(f.operation, "attachments.file_url")
  assert_true(
    matches(f.reason),
    msg="unexpected failure reason: \{Repr(f.reason)}",
  )
  assert_eq(f.http_status, status)
  assert_eq(f.retry_after_seconds, delay)
  assert_true(f.item_key is None)
  let diagnostic = "\{Repr(f)}"
  for marker in ["private-marker", "groups-fixture", "ABCD2345", "file:///"] {
    assert_false(diagnostic.contains(marker))
  }
}

///|
async test "Attachments::file_url validates a 200 instance before media or a stalled body" {
  for
    (bound, headers, conflict) in [
      ("groups-fixture", "", false),
      ("groups-fixture", "Zotero-Server-ID:\r\n", false),
      ("groups-fixture", "Zotero-Server-ID: \t \r\n", false),
      ("groups-fixture", "Zotero-Server-ID: private-marker,A\r\n", false),
      ("A,B", "Zotero-Server-ID: A\r\nZotero-Server-ID: B\r\n", false),
      ("groups-fixture", "Zotero-Server-ID: private-marker-other\r\n", true),
    ] {
    with_raw_attachment_service(
      conn => {
        let media = if conflict {
          "application/private-marker"
        } else {
          "text/plain"
        }
        stall_file_url_response(conn, "\{headers}Content-Type: \{media}\r\n")
      },
      (client, requests) => {
        assert_eq(client.server_info().server_id.0, bound)
        @async.with_timeout(1200, () => {
          expect_file_url_failure(
            client,
            reason => {
              if conflict {
                reason is InstanceChanged
              } else {
                reason is InvalidResponse
              }
            },
            Some(200),
          )
        })
        assert_eq(requests, ["GET /api/ HTTP/1.1", RAW_PERSONAL_FILE_URL])
      },
      instance=bound,
    )
  }
}

///|
async test "Attachments::file_url rejects missing or ambiguous media before a stalled body" {
  for
    headers in [
      "", "Content-Type: application/private-marker\r\n", "Content-Type: text/plain\r\ncontent-type: text/plain\r\n",
      "Content-Type: text/plain; charset=latin1\r\n", "Content-Type: text/plain; charset=utf-8; charset=utf-8\r\n",
      "Content-Type: text/plain; charset=utf-8; boundary=private-marker\r\n", "Content-Type: text/plain; private-marker=utf-8\r\n",
      "Content-Type: text/plain;\r\n", "Content-Type: text/plain; charset='utf-8'\r\n",
      "Content-Type: text/plain; charset=\"utf-8\"=\"private-marker\"\r\n", "Content-Type: text/plain; charset=\u000bUTF-8\r\n",
    ] {
    with_raw_attachment_service(
      conn => {
        stall_file_url_response(
          conn,
          "Zotero-Server-ID: groups-fixture\r\n\{headers}",
        )
      },
      (client, requests) => {
        @async.with_timeout(1200, () => {
          expect_file_url_failure(
            client,
            reason => reason is InvalidResponse,
            Some(200),
          )
        })
        assert_eq(requests, ["GET /api/ HTTP/1.1", RAW_PERSONAL_FILE_URL])
      },
    )
  }
}

///|
async test "Attachments::file_url accepts ASCII case and OWS around a single UTF-8 charset" {
  let url = "file:///C:/example/%2C+%e4%b8%ad.pdf"
  for
    media in [
      "text/plain;charset=utf-8", " TeXt/PlAiN \t;\t ChArSeT \t= \t\"UtF-8\" \t",
    ] {
    with_raw_attachment_service(
      conn => {
        conn.write(
          @utf8.encode(
            "HTTP/1.1 200 OK\r\nZotero-Server-ID: groups-fixture\r\nContent-Type: \{media}\r\nContent-Length: \{url.length()}\r\nConnection: close\r\n\r\n\{url}",
          ),
        )
      },
      (client, requests) => {
        assert_eq(read_personal_file_url(client).url, url)
        assert_eq(requests, ["GET /api/ HTTP/1.1", RAW_PERSONAL_FILE_URL])
      },
    )
  }
}

///|
async test "Attachments::file_url rejects invalid header or body UTF-8 once with only a known status" {
  for
    (response, status) in [
      (
        b"HTTP/1.1 200 private-marker-status\r\nZotero-Server-ID: groups-fixture\r\nContent-Type: text/plain\xffprivate-marker\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        None,
      ),
      (
        b"HTTP/1.1 200 private-marker-status\r\nZotero-Server-ID: groups-fixture\r\nContent-Type: text/plain\r\nContent-Length: 27\r\nConnection: close\r\n\r\nfile:///\xffprivate-marker.pdf",
        Some(200),
      ),
    ] {
    with_raw_attachment_service(conn => conn.write(response), (client, requests) => {
      expect_file_url_failure(
        client,
        reason => reason is InvalidResponse,
        status,
      )
      assert_eq(requests, ["GET /api/ HTTP/1.1", RAW_PERSONAL_FILE_URL])
    })
  }
}

///|
const FILE_URL_SUCCESS_HEADERS = "Zotero-Server-ID: groups-fixture\r\nContent-Type: text/plain\r\n"

///|
async test "Attachments::file_url body timeout exhausts only three exact resource attempts and keeps 200" {
  with_raw_attachment_service(
    conn => {
      stall_file_url_response(
        conn,
        FILE_URL_SUCCESS_HEADERS,
        partial_body="file:///private-marker",
      )
    },
    (client, requests) => {
      expect_file_url_failure(client, reason => reason is Timeout, Some(200))
      assert_eq(requests, [
        "GET /api/ HTTP/1.1",
        RAW_PERSONAL_FILE_URL,
        RAW_PERSONAL_FILE_URL,
        RAW_PERSONAL_FILE_URL,
      ])
    },
    timeout_ms=200,
  )
}

///|
async test "Attachments::file_url propagates external cancellation during a partial body without retry" {
  let partial_sent = @async.Semaphore(1, initial_value=0)
  with_raw_attachment_service(
    conn => {
      stall_file_url_response(
        conn,
        FILE_URL_SUCCESS_HEADERS,
        partial_body="file:///private-marker",
        sent=partial_sent,
      )
    },
    (client, requests) => {
      @async.with_task_group() <| tasks => {
        let task = tasks.spawn(allow_failure=true) <| () => {
          read_personal_file_url(client)
        }
        partial_sent.acquire()
        // Yield after the server has sent headers and only part of the body.
        @async.sleep(20)
        task.cancel()
        try task.wait() catch {
          @async.WaitedTaskAlreadyCancelled => ()
          e => raise e
        } noraise {
          _ => fail("cancelled read unexpectedly returned a URL")
        }
      }
      assert_eq(requests, ["GET /api/ HTTP/1.1", RAW_PERSONAL_FILE_URL])
    },
  )
}
