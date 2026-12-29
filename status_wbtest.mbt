///|
fn fixture() -> Reply {
  {
    status: 200,
    headers: {
      "x-zotero-version": "10.0.11",
      "Zotero-Api-Version": "3",
      "Zotero-Schema-Version": "44",
      "Zotero-Server-ID": "fixture-01",
    },
    body: b"Local API",
  }
}

///|
async test "Z001 lazy default client discovers service headers" {
  let requests = []
  let client = {
    ..Client::new(),
    send: (req, timeout) => {
      requests.push((req.url, timeout))
      fixture()
    },
  }
  assert_true(requests.is_empty())
  let info = client.server_info()
  assert_eq(requests, [("http://127.0.0.1:23119/api/", 10000)])
  assert_eq(info.desktop_version, "10.0.11")
  assert_eq(info.api_version, 3)
  assert_eq(info.zotero_schema_version, 44)
  assert_eq(info.server_id.0, "fixture-01")
}

///|
async fn failure(client : Client) -> Failure {
  try client.server_info() catch {
    ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected service failure")
  }
}

///|
async test "Z001 HTTP failures take precedence over missing headers" {
  for
    (status, reason) in [
      (403, ApiDisabled),
      (401, AuthRequired),
      (302, HttpError),
      (404, HttpError),
    ] {
    let client = {
      ..Client::new(),
      send: (_, _) => { status, headers: {}, body: b"", },
    }
    let f = failure(client)
    assert_eq(f.operation, "server_info")
    assert_true(f.reason == reason)
    assert_eq(f.http_status, Some(status))
  }
}

///|
async test "Z001 invalid root data is not a service" {
  let replies = [
    { ..fixture(), body: b"\xff", },
    { ..fixture(), body: b"\x00", },
  ]
  for name in fixture().headers.keys() {
    let missing = fixture()
    missing.headers.remove(name)
    replies.push(missing)
    let blank = fixture()
    blank.headers[name] = "  "
    replies.push(blank)
  }
  for
    (name, value) in [
      ("X-Zotero-Version", "10x"),
      ("Zotero-API-Version", "+3"),
      ("Zotero-Schema-Version", "4.4"),
    ] {
    let bad = fixture()
    bad.headers[@http.CaseInsensitiveString(name)] = value
    replies.push(bad)
  }
  for reply in replies {
    let f = failure({ ..Client::new(), send: (_, _) => reply, })
    assert_true(f.reason is InvalidResponse && f.http_status == Some(200))
  }
}

///|
async test "Z001 supports desktop 10 and API v3 only" {
  let r = fixture()
  let client = { ..Client::new(), send: (_, _) => r, }
  r.headers["X-Zotero-Version"] = "10.1.3"
  assert_eq(client.server_info().desktop_version, "10.1.3")
  for (desktop, api) in [("9.9", "3"), ("11.0", "3"), ("10.0.11", "2")] {
    r.headers["X-Zotero-Version"] = desktop
    r.headers["Zotero-API-Version"] = api
    assert_true(failure(client).reason is UnsupportedVersion)
  }
}

///|
async test "Z001 only the first valid instance can be used" {
  let r = fixture()
  let client = { ..Client::new(), send: (_, _) => r, }
  r.headers["Zotero-API-Version"] = "2"
  ignore(failure(client))
  r.headers["Zotero-API-Version"] = "3"
  r.headers["Zotero-Server-ID"] = "second"
  assert_eq(client.server_info().server_id.0, "second")
  r.headers["Zotero-Server-ID"] = "third"
  assert_true(failure(client).reason is InstanceChanged)
  r.headers["Zotero-Server-ID"] = "second"
  assert_eq(client.server_info().server_id.0, "second")
}

///|
async test "Z001 retries transient reads only, with a fresh timeout" {
  for status in [403, 429, 502, 503, 504] {
    let waits = []
    let attempts = []
    let client = {
      ..Client::new(timeout_ms=321),
      wait: ms => waits.push(ms),
      send: (_, timeout) => {
        attempts.push(timeout)
        { ..fixture(), status, }
      },
    }
    assert_eq(failure(client).http_status, Some(status))
    if status == 403 {
      assert_eq(attempts, [321])
      assert_true(waits.is_empty())
    } else {
      assert_eq(attempts, [321, 321, 321])
      assert_eq(waits, [500, 1000])
    }
  }
}

///|
async test "Z001 disconnected reads recover; timeout and refusal remain distinct" {
  for scenario in ["recover", "timeout", "refused"] {
    let waits = []
    let client = {
      ..Client::new(),
      wait: ms => waits.push(ms),
      send: (_, _) => {
        if scenario == "timeout" {
          @async.with_timeout(1, () => @async.sleep(50))
        }
        if waits.is_empty() || scenario == "refused" {
          fail("disconnected")
        }
        fixture()
      },
    }
    if scenario == "recover" {
      assert_eq(client.server_info().api_version, 3)
      assert_eq(waits, [500])
    } else {
      let f = failure(client)
      assert_eq(f.http_status, None)
      assert_true(
        f.reason == (if scenario == "timeout" { Timeout } else { Connection }),
      )
      assert_eq(waits, [500, 1000])
    }
  }
}

///|
fn retry_fixture(
  status : Int32,
  header : String,
  waits : Array[Int32],
  start~ : Int64 = 784111767000L,
) -> Client raise {
  let mut now = start
  {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    wait: ms => {
      waits.push(ms)
      now += ms.to_int64()
    },
    send: (_, _) => {
      if waits.is_empty() {
        { status, headers: { "Retry-After": header }, body: b"", }
      } else {
        fixture()
      }
    },
  }
}

///|
async test "Z001 Retry-After overrides delay and caps automatic waiting" {
  for
    (header, expected) in [
      ("0", [0]),
      ("30", [30000]),
      ("31", []),
      ("-1", [500]),
      ("bad", [500]),
    ] {
    let waits = []
    let client = retry_fixture(503, header, waits)
    if expected.is_empty() {
      let f = failure(client)
      assert_eq(f.retry_after_seconds, Some(31N))
      assert_eq(f.http_status, Some(503))
    } else {
      assert_eq(client.server_info().api_version, 3)
    }
    assert_eq(waits, expected)
  }
}

///|
async test "Z001 Retry-After HTTP date uses UTC and rejects impossible dates" {
  for
    (header, expected) in [
      ("Sun, 06 Nov 1994 08:49:37 GMT", 10000),
      ("Sun, 31 Feb 1994 08:49:37 GMT", 500),
      ("Sat, 31 Dec 2016 23:59:60 GMT", 10000),
      ("Sat, 31 Dec 2016 23:58:60 GMT", 500),
    ] {
    let waits = []
    let client = retry_fixture(
      429,
      header,
      waits,
      start=if header.contains("2016") { 1483228790000L } else { 784111767000L },
    )
    assert_eq(client.server_info().api_version, 3)
    assert_eq(waits, [expected])
  }
}

///|
async test "Z001 localhost transport connects by loopback IP without DNS" {
  let endpoints = []
  let client = {
    ..Client::new(base_url="http://localhost:4567/api"),
    send: (req, _) => {
      endpoints.push(req.url)
      fixture()
    },
  }
  ignore(client.server_info())
  assert_eq(endpoints, ["http://127.0.0.1:4567/api/"])
}

///|
async test "Z001 long wait on last allowed response remains observable" {
  let waits = []
  let mut now = 0L
  let client = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    wait: ms => {
      waits.push(ms)
      now += ms.to_int64()
    },
    send: (_, _) => {
      let delay = if waits.length() == 2 { "60" } else { "1" }
      { status: 429, headers: { "Retry-After": delay }, body: b"", }
    },
  }
  assert_eq(failure(client).retry_after_seconds, Some(60N))
  assert_eq(waits, [1000, 1000])
}
