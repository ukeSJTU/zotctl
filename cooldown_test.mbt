///|
async test "Z001 long cooldown blocks another client but not a different port" {
  reserve_loopback_listeners(count=2)
  let busy = listen_reserved_loopback_http()
  defer busy.close()
  let mut calls = 0
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| group => {
      group.spawn_bg(no_wait=true, () => {
        busy.run_forever((_, conn) => {
          calls += 1
          conn.send_response(503, "Busy", extra_headers={
            "Retry-After": "90",
            "X-Private": "SyntheticSecret",
          })
          conn.end_response()
        })
      })
      for
        url in [
          "http://\{busy.local_addr()}/api/",
          "http://localhost:\{busy.local_addr().port}/api",
        ] {
        let client = @zotctl.Client::new(base_url=url)
        try client.server_info() catch {
          @zotctl.ClientError(f) => {
            assert_true(f.reason is HttpError)
            assert_eq(
              f.http_status,
              if url.contains("localhost") {
                None
              } else {
                Some(503)
              },
            )
            assert_true(f.retry_after_seconds is Some(n) && n > 30 && n <= 90)
            assert_eq(f.operation, "server_info")
            assert_true(f.item_key is None)
          }
          e => raise e
        } noraise {
          _ => fail("expected cooldown")
        }
      }
      assert_eq(calls, 1)
    }
    // The busy listener has stopped, but its SDK cooldown is still active.
    let other = listen_reserved_loopback_http()
    defer other.close()
    let paths = []
    @async.with_task_group() <| group => {
      group.spawn_bg(no_wait=true, () => {
        other.run_forever((request, conn) => {
          paths.push(request.path)
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "other",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "X-Zotero-Version": "10.0.11",
          })
          conn.end_response()
        })
      })
      let independent = @zotctl.Client::new(
        base_url="http://\{other.local_addr()}/api/",
      )
      assert_eq(independent.server_info().server_id.0, "other")
      assert_eq(paths, ["/api/"])
    }
  })
}

///|
async test "Z001 changed identity on a bound root cannot throttle other clients" {
  let server = listen_loopback_http()
  let mut calls = 0
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((_, conn) => {
        calls += 1
        if calls == 2 {
          conn.send_response(503, "Busy", extra_headers={
            "Retry-After": "60",
            "Zotero-Server-ID": "changed",
          })
        } else {
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "original",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "X-Zotero-Version": "10.0.11",
          })
        }
        conn.end_response()
      })
    })
    let base_url = "http://\{server.local_addr()}/api/"
    let client = @zotctl.Client::new(base_url~)
    ignore(client.server_info())
    try client.server_info() catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is InstanceChanged)
        assert_eq(f.retry_after_seconds, None)
      }
      e => raise e
    } noraise {
      _ => fail("expected changed instance")
    }
    ignore(@zotctl.Client::new(base_url~).server_info())
    assert_eq(calls, 3)
  }
}
