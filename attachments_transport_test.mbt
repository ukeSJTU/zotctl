///|
async fn with_raw_attachment_service(
  respond : async (@socket.Tcp) -> Unit,
  run : async (@zotctl.Client, Array[String]) -> Unit,
  instance~ : String = "groups-fixture",
  timeout_ms~ : Int32 = 10000,
  root_response? : Bytes,
) -> Unit {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let requests = []
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true) <| () => {
        for ;; {
          let conn = server.accept()
          tasks.spawn_bg(no_wait=true) <| () => {
            defer conn.close()
            guard conn.read_until(b"\r\n\r\n") is Some(raw) else {
              fail("expected attachment request headers")
            }
            let request = @utf8.decode(raw)
            let line = request.split("\r\n").next().unwrap().to_owned()
            requests.push(line)
            if line == "GET /api/ HTTP/1.1" {
              conn.write(
                root_response.unwrap_or(
                  @utf8.encode(
                    "HTTP/1.1 200 OK\r\nX-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\nZotero-Schema-Version: 44\r\nZotero-Server-ID: \{instance}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                  ),
                ),
              )
            } else {
              respond(conn)
            }
          }
        }
      }
      run(
        @zotctl.Client::new(
          base_url="http://\{server.local_addr()}/api/",
          timeout_ms~,
        ),
        requests,
      )
    }
  })
}

///|
fn raw_attachment_request(view : Bool) -> String {
  "GET \{attachment_path(view)} HTTP/1.1"
}

///|
async test "attachment 302 rejects missing, blank, or ambiguous instance headers before identity comparison" {
  for view in [false, true] {
    for
      (bound, headers) in [
        ("groups-fixture", ""),
        ("groups-fixture", "Zotero-Server-ID:\r\n"),
        ("groups-fixture", "Zotero-Server-ID: \t  \r\n"),
        ("groups-fixture", "Zotero-Server-ID: private-marker,A\r\n"),
        ("groups-fixture", "Zotero-Server-ID: A\r\nZotero-Server-ID: B\r\n"),
        ("A,B", "Zotero-Server-ID: A\r\nZotero-Server-ID: B\r\n"),
      ] {
      with_raw_attachment_service(
        conn => {
          conn.write(
            @utf8.encode(
              "HTTP/1.1 302 private-marker-status\r\n\{headers}Location: file:///private-marker-path\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            ),
          )
        },
        (client, requests) => {
          assert_eq(client.server_info().server_id.0, bound)
          assert_personal_attachment_error(
            client,
            view,
            reason => reason is InvalidResponse,
            Some(302),
          )
          assert_eq(requests, [
            "GET /api/ HTTP/1.1",
            raw_attachment_request(view),
          ])
        },
        instance=bound,
      )
    }
  }
}

///|
async test "attachment reads decide from headers even when the body stalls" {
  for view in [false, true] {
    for
      (status, conflict) in [
        (302, false),
        (200, false),
        (200, true),
        (304, false),
        (304, true),
      ] {
      let instance = if conflict {
        "private-marker-other-instance"
      } else {
        "groups-fixture"
      }
      with_raw_attachment_service(
        conn => {
          conn.write(
            @utf8.encode(
              "HTTP/1.1 \{status} private-marker-status\r\nZotero-Server-ID: \{instance}\r\nLocation: file:///private-marker-path\r\nContent-Length: 900\r\nConnection: close\r\n\r\n",
            ),
          )
          @async.sleep(6000)
        },
        (client, requests) => {
          let attachments = client.personal_library().attachments()
          @async.with_timeout(1200, () => {
            if status == 302 {
              assert_eq(
                read_attachment_location(attachments, view).url,
                "file:///private-marker-path",
              )
            } else {
              assert_personal_attachment_error(
                client,
                view,
                reason => {
                  if conflict {
                    reason is InstanceChanged
                  } else {
                    reason is InvalidResponse
                  }
                },
                Some(status),
              )
            }
          })
          assert_eq(requests, [
            "GET /api/ HTTP/1.1",
            raw_attachment_request(view),
          ])
        },
      )
    }
  }
}

///|
async test "attachment reads surface malformed UTF-8 headers once without guessing status" {
  for view in [false, true] {
    with_raw_attachment_service(
      conn => {
        conn.write(
          b"HTTP/1.1 302 private-marker-status\r\nZotero-Server-ID: groups-fixture\r\nLocation: file:///\xffprivate-marker-path\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
      },
      (client, requests) => {
        assert_personal_attachment_error(
          client,
          view,
          reason => reason is InvalidResponse,
          None,
        )
        assert_eq(requests, ["GET /api/ HTTP/1.1", raw_attachment_request(view)])
      },
    )
  }
}

///|
async test "duplicate Location headers are not a single attachment URL" {
  for view in [false, true] {
    with_raw_attachment_service(
      conn => {
        conn.write(
          b"HTTP/1.1 302 private-marker-status\r\nZotero-Server-ID: groups-fixture\r\nLocation: file:///private-marker-one\r\nlocation: file:///private-marker-two\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
      },
      (client, requests) => {
        assert_personal_attachment_error(
          client,
          view,
          reason => reason is InvalidResponse,
          Some(302),
        )
        assert_eq(requests, ["GET /api/ HTTP/1.1", raw_attachment_request(view)])
      },
    )
  }
}

///|
async test "attachment reads do not follow a Location to another loopback listener" {
  let target = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let location = "http://\{target.local_addr()}/private-marker-target"
  with_groups(
    (_, conn) => conn.send_response(200, "unexpected redirected request"),
    (_, target_requests) => {
      for view in [false, true] {
        for status in [302, 301, 307, 308] {
          with_groups(
            (_, conn) => {
              conn.send_response(status, "private-marker-status", extra_headers={
                "Zotero-Server-ID": "groups-fixture",
                "Location": location,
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
      assert_eq(target_requests.length(), 0)
    },
    server=target,
  )
}

///|
async test "conflicting attachment 302 and 503 take priority without retry, rebind, or cooldown" {
  for view in [false, true] {
    for status in [302, 503] {
      let mut attempts = 0
      with_groups(
        (_, conn) => {
          attempts += 1
          if attempts == 1 {
            conn.send_response(status, "private-marker-status", extra_headers={
              "Zotero-Server-ID": "private-marker-other-instance",
              "Location": "file:///private-marker-path",
              "Retry-After": "45",
            })
          } else {
            conn.send_response(302, "Found", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Location": "file:///example/path",
            })
          }
        },
        (client, requests) => {
          let attachments = client.personal_library().attachments()
          assert_personal_attachment_error(
            client,
            view,
            reason => reason is InstanceChanged,
            Some(status),
          )
          assert_eq(requests.map(req => req.path), [
            "/api/",
            attachment_path(view),
          ])
          assert_eq(
            read_attachment_location(attachments, view).server_id.0,
            "groups-fixture",
          )
          assert_eq(requests.map(req => req.path), [
            "/api/",
            attachment_path(view),
            attachment_path(view),
          ])
          for req in requests[1:] {
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("groups-fixture"),
            )
          }
        },
      )
    }
  }
}

///|
async test "same-instance 503 retries the attachment resource or publishes a shared long cooldown" {
  for view in [false, true] {
    for delay in [0, 45] {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      let mut attempts = 0
      with_groups(
        (req, conn) => {
          assert_true(req.meth is Get)
          assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(conn.read_all(), b"")
          attempts += 1
          if attempts == 1 {
            conn.send_response(503, "private-marker-status", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Retry-After": delay.to_string(),
            })
          } else {
            conn.send_response(302, "Found", extra_headers={
              "Zotero-Server-ID": "groups-fixture",
              "Location": "file:///example/path",
            })
          }
        },
        (client, requests) => {
          let attachments = client.personal_library().attachments()
          if delay == 0 {
            assert_eq(
              read_attachment_location(attachments, view).url,
              "file:///example/path",
            )
            assert_eq(requests.map(req => req.path), [
              "/api/",
              attachment_path(view),
              attachment_path(view),
            ])
          } else {
            assert_personal_attachment_error(
              client,
              view,
              reason => reason is HttpError,
              Some(503),
              delay=Some(45N),
            )
            let next = @zotctl.Client::new(
              base_url="http://\{server.local_addr()}/api/",
            )
            let blocked = @async.with_timeout(1000, () => {
              expect_failure(() => {
                ignore(
                  read_attachment_location(
                    next.personal_library().attachments(),
                    view,
                  ),
                )
              })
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
            assert_eq(requests.map(req => req.path), [
              "/api/",
              attachment_path(view),
            ])
          }
        },
        server~,
      )
    }
  }
}

///|
async test "attachment response-header timeout exhausts only the resource attempts" {
  for view in [false, true] {
    with_raw_attachment_service(
      _ => @async.sleep(6000),
      (client, requests) => {
        assert_personal_attachment_error(
          client,
          view,
          reason => reason is Timeout,
          None,
        )
        let resource = raw_attachment_request(view)
        assert_eq(requests, ["GET /api/ HTTP/1.1", resource, resource, resource])
      },
      timeout_ms=200,
    )
  }
}

///|
async test "external cancellation after the first attachment request propagates without retry" {
  for view in [false, true] {
    let started = @async.Semaphore(1, initial_value=0)
    with_raw_attachment_service(
      _ => {
        started.release()
        @async.sleep(6000)
      },
      (client, requests) => {
        @async.with_task_group() <| tasks => {
          let task = tasks.spawn(allow_failure=true) <| () => {
            read_attachment_location(
              client.personal_library().attachments(),
              view,
            )
          }
          started.acquire()
          task.cancel()
          try task.wait() catch {
            @async.WaitedTaskAlreadyCancelled => ()
            e => raise e
          } noraise {
            _ => fail("cancelled read unexpectedly returned a location")
          }
        }
        assert_eq(requests, ["GET /api/ HTTP/1.1", raw_attachment_request(view)])
      },
    )
  }
}
