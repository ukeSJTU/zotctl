///|
async fn check_import_cooldown_read(stage : String) -> Unit {
  let server = listen_loopback_http()
  defer server.close()
  assert_registered_loopback_fixture(server.local_addr())
  let base_url = "http://\{server.local_addr()}/api/"
  let mut authorized = false
  let mut posts = 0
  let matched : Array[String] = []
  let mut requests = 0
  @async.with_task_group(tasks => {
    tasks.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        requests += 1
        let path = req.path
        let headers : @http.Headers = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": if authorized && stage == "schema" {
            "45"
          } else {
            "44"
          },
          "Zotero-Server-ID": "import-cooldown",
          "Last-Modified-Version": "5",
          "Total-Results": "0",
        }
        let read_stage = if path == "/api/" {
          "discovery"
        } else if path == "/api/schema" {
          "schema"
        } else if path.contains("/collections?") {
          "collections"
        } else if path.has_suffix("&format=versions") {
          "witness"
        } else {
          "body"
        }
        let cooling = if stage is ("recovery" | "checkpoint") {
          posts > 0 && req.meth is Get
        } else {
          authorized && req.meth is Get && read_stage == stage
        }
        if cooling {
          matched.push(read_stage)
          headers["Retry-After"] = "9876543"
          conn.send_response(429, "Synthetic cooldown", extra_headers=headers)
        } else if path == "/api/local/authorize" {
          ignore(conn.read_all())
          conn.send_response(200, "Grant", extra_headers=headers)
          conn.write(b"{\"key\":\"9876543\",\"remember\":false}")
        } else if req.meth is Post {
          posts += 1
          ignore(conn.read_all())
          if stage == "checkpoint" {
            headers["Last-Modified-Version"] = "6"
            conn.send_response(200, "Created", extra_headers=headers)
            conn.write(
              b"{\"successful\":{\"0\":{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}}},\"success\":{\"0\":\"AAAA2345\"},\"failed\":{},\"unchanged\":{}}",
            )
          } else {
            conn.send_response(412, "Synthetic unknown", extra_headers=headers)
          }
        } else {
          conn.send_response(200, "Synthetic", extra_headers=headers)
          conn.write(
            match read_stage {
              "schema" =>
                b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}] }"
              "witness" => b"{}"
              "body" | "collections" => b"[]"
              _ => b""
            },
          )
        }
        conn.end_response()
      })
    })
    let client = @zotctl.Client::new(base_url~)
    let snapshot = client
      .group_library(@zotctl.GroupId::parse("7"))
      .items()
      .scan_import(with_schema=true)
    let (snapshot, _) = if stage == "collections" {
      snapshot.bind_collections()
    } else {
      (snapshot, None)
    }
    let batch = snapshot.create_batch([
      @zotctl.NewItem::book({ "title": "First" }),
    ])
    let grant = client.authorize_import("Synthetic import")
    authorized = true
    if stage == "recovery" {
      assert_true(
        batch.submit(grant) is [Unknown({ checked_complete: false, .. })],
      )
      assert_eq(posts, 1)
      assert_eq(matched, ["discovery"])
    } else if stage == "checkpoint" {
      assert_true(batch.submit(grant) is [Created(_, _)])
      let failure = expect_failure(() => ignore(batch.import_checkpoint()))
      assert_eq(failure.http_status, Some(429))
      assert_true(failure.retry_after_seconds is None)
      assert_eq(posts, 1)
      assert_eq(matched, ["discovery"])
    } else {
      let failure = expect_failure(() => ignore(batch.submit(grant)))
      assert_eq(failure.http_status, Some(429))
      assert_true(failure.retry_after_seconds is None)
      assert_eq(posts, 0)
      assert_eq(matched, [stage])
    }
    let before = requests
    let blocked = expect_failure(() => {
      ignore(@zotctl.Client::new(base_url~).server_info())
    })
    assert_true(blocked.retry_after_seconds is None)
    assert_eq(requests, before)
  })
}

///|
async test "Import post-grant discovery 429 keeps the shared cooldown private" {
  check_import_cooldown_read("discovery")
}

///|
async test "Import post-grant Schema 429 keeps the shared cooldown private" {
  check_import_cooldown_read("schema")
}

///|
async test "Import post-grant witness 429 keeps the shared cooldown private" {
  check_import_cooldown_read("witness")
}

///|
async test "Import post-grant body 429 keeps the shared cooldown private" {
  check_import_cooldown_read("body")
}

///|
async test "Import post-grant collections 429 keeps the shared cooldown private" {
  check_import_cooldown_read("collections")
}

///|
async test "Import recovery 429 cannot disclose the grant in a later request" {
  check_import_cooldown_read("recovery")
}

///|
async test "Import continuation checkpoint 429 keeps the shared cooldown private" {
  check_import_cooldown_read("checkpoint")
}
