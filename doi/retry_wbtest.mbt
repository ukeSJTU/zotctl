///|
async test "Resolver retries 429 502 503 504 at the current target with one chain budget" {
  for throttle in [429, 502, 503, 504] {
    let paths : Array[String] = []
    let waits : Array[Int32] = []
    with_doi_server(
      (request, conn) => {
        paths.push(request.path)
        match paths.length() {
          1 => {
            conn.send_response(throttle, "Unavailable")
            conn.end_response()
          }
          2 =>
            redirect_response(
              conn, "https://api.crossref.org/v1/works/10.42/example/transform",
            )
          _ => {
            conn.send_response(throttle, "Unavailable")
            conn.end_response()
          }
        }
      },
      (resolver, services) => {
        let resolver = {
          ..resolver,
          wait: millis => {
            waits.push(millis)
            @async.pause()
          },
        }
        assert_true(
          resolver.resolve("10.42/example").outcome
          is Failed(
            {
              reason: HttpStatus,
              source: Some(Crossref),
              http_status: Some(status),
              ..
            },
          ) &&
          status == throttle,
        )
        assert_eq(waits, [500, 1000])
        assert_eq(services, [
          "https://doi.org", "https://doi.org", "https://api.crossref.org", "https://api.crossref.org",
        ])
        assert_eq(paths, [
          "/10.42/example", "/10.42/example", "/v1/works/10.42/example/transform",
          "/v1/works/10.42/example/transform",
        ])
      },
    )
  }
}

///|
async test "Resolver retries an interrupted HTTP connection but not a malformed HTTP response" {
  for interrupted in [true, false] {
    let waits : Array[Int32] = []
    with_wire_doi_server(
      conn => if !interrupted { conn.write(b"HTTP/1.1 invalid\r\n\r\n") },
      (resolver, services) => {
        let resolver = {
          ..resolver,
          wait: millis => {
            waits.push(millis)
            @async.pause()
          },
        }
        let outcome = resolver.resolve("10.42/example").outcome
        if interrupted {
          assert_true(
            outcome is Failed({ reason: Transport, http_status: None, .. }),
          )
          assert_eq(services.length(), 3)
          assert_eq(waits, [500, 1000])
        } else {
          assert_true(outcome is Failed({ reason: InvalidHttpResponse, .. }))
          assert_eq(services.length(), 1)
          assert_eq(waits, [])
        }
      },
    )
  }
}

///|
async test "Resolver honors Retry-After seconds before the default backoff" {
  for seconds in ["2", "0", "bad"] {
    let calls = Ref(0)
    let now = Ref(1_767_225_600_000L)
    let waits : Array[Int32] = []
    with_doi_server(
      (_, conn) => {
        calls.val += 1
        if calls.val == 1 {
          conn.send_response(429, "Busy", extra_headers={
            "Retry-After": seconds,
          })
          conn.end_response()
        } else {
          serve_csl(conn, "{\"type\":\"book\",\"title\":\"retired throttle\"}")
        }
      },
      (resolver, _) => {
        let resolver = {
          ..resolver,
          now_ms: () => now.val,
          wait: millis => {
            waits.push(millis)
            now.val += millis.to_int64()
            @async.pause()
          },
        }
        assert_true(resolver.resolve("10.42/example").outcome is Resolved(_))
        assert_eq(calls.val, 2)
        assert_eq(
          waits,
          match seconds {
            "2" => [2000]
            "0" => []
            _ => [500]
          },
        )
      },
    )
  }
}

///|
async test "Resolver handles Retry-After HTTP dates as UTC like the root SDK" {
  let now = Ref(1_767_225_600_250L)
  let sleeps : Array[Int32] = []
  let replies = Ref(0)
  with_doi_server(
    (_, conn) => {
      replies.val += 1
      if replies.val == 1 {
        conn.send_response(503, "Wait", extra_headers={
          "Retry-After": "Thu, 01 Jan 2026 00:00:02 GMT",
        })
        conn.end_response()
      } else {
        serve_csl(conn, "{\"type\":\"book\",\"title\":\"date handled\"}")
      }
    },
    (resolver, _) => {
      let resolver = {
        ..resolver,
        now_ms: () => now.val,
        wait: millis => {
          sleeps.push(millis)
          now.val += millis.to_int64()
          @async.pause()
        },
      }
      assert_true(resolver.resolve("10.42/date").outcome is Resolved(_))
      assert_eq(sleeps, [1750])
    },
  )
}

///|
async test "Resolver caps cooldown waits at 30 seconds and reports arbitrary-precision remainder" {
  let huge = "9223372036854775808123456789"
  let now = Ref(1000L)
  with_doi_server(
    (_, conn) => {
      conn.send_response(429, "Busy", extra_headers={ "Retry-After": huge })
      conn.end_response()
    },
    (resolver, services) => {
      let resolver = {
        ..resolver,
        now_ms: () => now.val,
        wait: _ => abort("over-cap wait must not run"),
      }
      let expected = 9223372036854775808123456789N
      let initial = resolver.resolve("10.42/first").outcome
      assert_true(
        initial
        is Failed(
          {
            reason: Cooldown,
            source: Some(DoiOrg),
            http_status: Some(429),
            retry_after_seconds: Some(delay),
          },
        ) &&
        delay == expected,
      )
      now.val += 1500L
      let after = resolver.resolve("10.42/second").outcome
      assert_true(
        after
        is Failed(
          {
            reason: Cooldown,
            source: None,
            http_status: None,
            retry_after_seconds: Some(delay),
          },
        ) &&
        delay == expected - 1N,
      )
      assert_eq(services, ["https://doi.org"])
    },
  )
}

///|
async test "Resolver rechecks cooldown after acquiring a slot and after sleeping without shortening it" {
  for peer_seconds in ["1", "4"] {
    let now = Ref(0L)
    let seen_waits : Array[Int32] = []
    let entered = @async.Semaphore(6, initial_value=0)
    let first = @async.Semaphore(1, initial_value=0)
    let peer = @async.Semaphore(1, initial_value=0)
    let sleeping = @async.Semaphore(6, initial_value=0)
    let wake = @async.Semaphore(5, initial_value=0)
    let paths : Array[String] = []
    with_doi_server(
      (request, conn) => {
        paths.push(request.path)
        if paths.length() <= 2 {
          entered.release()
          let seconds = if request.path == "/10.42/a" {
            first.acquire()
            "3"
          } else {
            peer.acquire()
            peer_seconds
          }
          conn.send_response(429, "Wait", extra_headers={
            "Retry-After": seconds,
          })
          conn.end_response()
        } else {
          serve_csl(conn, "{\"type\":\"book\",\"title\":\"cooled\"}")
        }
      },
      (resolver, _) => {
        let resolver = {
          ..resolver,
          now_ms: () => now.val,
          wait: ms => {
            seen_waits.push(ms)
            sleeping.release()
            wake.acquire()
          },
        }
        @async.with_timeout(1000, () => {
          @async.with_task_group(group => {
            let batch = group.spawn(() => {
              resolver.resolve_many(["10.42/a", "10.42/b", "10.42/c"])
            })
            entered.acquire()
            entered.acquire()
            first.release()
            sleeping.acquire()
            sleeping.acquire()
            // c was queued on the request gate, not on a timer, when a published cooling.
            assert_eq(paths.length(), 2)
            peer.release()
            sleeping.acquire()
            assert_eq(
              seen_waits,
              if peer_seconds == "1" {
                [3000, 3000, 3000]
              } else {
                [3000, 3000, 4000]
              },
            )
            now.val = 3000L
            if peer_seconds == "4" {
              wake.release()
              wake.release()
              sleeping.acquire()
              sleeping.acquire()
              assert_eq(seen_waits, [3000, 3000, 4000, 1000, 1000])
              assert_eq(paths.length(), 2)
              now.val = 4000L
            }
            for _ in 0..<3 {
              wake.release()
            }
            assert_true(
              batch.wait().iter().all(result => result.outcome is Resolved(_)),
            )
          })
        })
      },
    )
    assert_eq(paths.length(), 5)
  }
}

///|
async test "Resolver keeps two cooled tasks from blocking ready work on another agency" {
  let now = Ref(0L)
  let agency_entered = @async.Semaphore(1, initial_value=0)
  let agency_release = @async.Semaphore(1, initial_value=0)
  let cooling = @async.Semaphore(2, initial_value=0)
  let wake = @async.Semaphore(2, initial_value=0)
  let agency_requests = Ref(0)
  let throttled = Ref(false)
  with_doi_server(
    (request, conn) => {
      if request.path == "/10.42/agency" {
        redirect_response(
          conn, "https://api.crossref.org/v1/works/10.42/agency/transform",
        )
      } else if request.path.has_prefix("/v1/works/") {
        agency_requests.val += 1
        if agency_requests.val == 1 {
          agency_entered.release()
          agency_release.acquire()
          conn.send_response(502, "Retry")
          conn.end_response()
        } else {
          serve_csl(conn, "{\"type\":\"book\",\"title\":\"agency\"}")
        }
      } else if !throttled.val {
        throttled.val = true
        conn.send_response(429, "Wait", extra_headers={ "Retry-After": "2" })
        conn.end_response()
      } else {
        serve_csl(conn, "{\"type\":\"book\",\"title\":\"finished cooling\"}")
      }
    },
    (resolver, _) => {
      let resolver = {
        ..resolver,
        now_ms: () => now.val,
        wait: ms => {
          if ms == 2000 {
            cooling.release()
            wake.acquire()
          } else {
            @async.pause()
          }
        },
      }
      @async.with_timeout(1000, () => {
        @async.with_task_group(group => {
          let ready = group.spawn(() => resolver.resolve("10.42/agency"))
          agency_entered.acquire()
          let primer = group.spawn(() => resolver.resolve("10.42/cooling"))
          cooling.acquire()
          let later = group.spawn(() => resolver.resolve("10.42/also-cooling"))
          cooling.acquire()
          agency_release.release()
          assert_true(
            ready.wait().outcome is Resolved({ source: Crossref, .. }),
          )
          assert_eq(now.val, 0L)
          now.val = 2000L
          wake.release()
          wake.release()
          assert_true(primer.wait().outcome is Resolved(_))
          assert_true(later.wait().outcome is Resolved(_))
        })
      })
    },
  )
}

///|
async test "Resolver deduplicated failures use one retry budget and accept a 30-second cooldown" {
  let now = Ref(0L)
  let sleeps : Array[Int32] = []
  with_doi_server(
    (_, conn) => {
      conn.send_response(503, "Retry", extra_headers={ "Retry-After": "30" })
      conn.end_response()
    },
    (resolver, services) => {
      let resolver = {
        ..resolver,
        now_ms: () => now.val,
        wait: ms => {
          sleeps.push(ms)
          now.val += ms.to_int64()
          @async.pause()
        },
      }
      let results = resolver.resolve_many(["10.42/EXAMPLE", "doi:10.42/example"])
      assert_eq(sleeps, [30000, 30000])
      assert_eq(services.length(), 3)
      for result in results {
        assert_true(
          result.outcome
          is Failed(
            {
              reason: HttpStatus,
              source: Some(DoiOrg),
              http_status: Some(503),
              retry_after_seconds: Some(30N),
            },
          ),
        )
      }
      assert_eq(results[1].duplicate_of, Some(0))
    },
  )
}

///|
async test "Resolver honors only HTTP OWS around Retry-After on the wire" {
  for
    fixture in [
      (" \t 60 \t", true),
      ("\t Thu, 01 Jan 2026 00:01:00 GMT\t ", true),
      (" 6\t0 ", false),
      (" \u{00A0}60\t", false),
    ] {
    let (value, valid) = fixture
    let waits : Array[Int32] = []
    let count = Ref(0)
    with_wire_doi_server(
      conn => {
        count.val += 1
        if count.val == 1 {
          conn.write(
            @utf8.encode(
              "HTTP/1.1 429 Too Many Requests\r\nRetry-After:\{value}\r\nContent-Length: 0\r\n\r\n",
            ),
          )
        } else {
          conn.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        }
      },
      (resolver, services) => {
        let resolver = {
          ..resolver,
          now_ms: () => 1_767_225_600_000L,
          wait: ms => {
            waits.push(ms)
            @async.pause()
          },
        }
        let result = resolver.resolve("10.42/ows")
        if valid {
          assert_true(
            result.outcome
            is Failed(
              {
                reason: Cooldown,
                source: Some(DoiOrg),
                http_status: Some(429),
                retry_after_seconds: Some(60N),
              },
            ),
          )
          assert_true(
            resolver.resolve("10.42/shared").outcome
            is Failed(
              {
                reason: Cooldown,
                source: None,
                retry_after_seconds: Some(60N),
                ..
              },
            ),
          )
          assert_eq(waits, [])
          assert_eq(services.length(), 1)
        } else {
          assert_true(
            result.outcome
            is Failed(
              {
                reason: HttpStatus,
                http_status: Some(404),
                retry_after_seconds: None,
                ..
              },
            ),
          )
          assert_eq(waits, [500])
          assert_eq(services.length(), 2)
        }
      },
    )
  }
}
