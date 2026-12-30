///|
async fn with_tag_write_service(
  respond : async (@http.RequestHeader, @http.ServerConnection, @http.Headers) -> Unit,
  exercise : async (@zotctl.Client) -> Unit,
  schema_version~ : () -> Int32 = () => 44,
) -> Unit {
  let server = listen_loopback_http()
  // The SDK shares its write gate by server ID, not by listener address.
  let server_id = "tag-write-fixture-\{server.local_addr().port}"
  @async.with_timeout(7000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          let headers : @http.Headers = { "Zotero-Server-ID": server_id }
          if req.meth is Get && req.path == "/api/" {
            headers["X-Zotero-Version"] = "10.0.11"
            headers["Zotero-API-Version"] = "3"
            headers["Zotero-Schema-Version"] = schema_version().to_string()
            tag_test_reply(conn, headers, "")
          } else {
            respond(req, conn, headers)
          }
        })
      })
      exercise(
        @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      )
    })
  })
}

///|
async test "independent tag write fixtures advertise different server IDs" {
  let ids = []
  for _ in 0..<2 {
    with_tag_write_service(
      (_, _, _) => fail("expected only discovery requests"),
      client => ids.push(client.server_info().server_id.0),
    )
  }
  if ids[0] == ids[1] {
    fail("independent tag fixtures advertised the same server ID: \{ids[0]}")
  }
}

///|
async test "one tag write fixture keeps its server ID through discovery and authorization" {
  with_tag_write_service(
    (request, conn, headers) => {
      assert_true(request.meth is Post)
      assert_eq(request.path, "/api/local/authorize")
      ignore(conn.read_all())
      tag_test_reply(
        conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
      )
    },
    client => {
      let discovered = client.server_info().server_id.0
      assert_eq(client.authorize("Synthetic grant").server_id.0, discovered)
      assert_eq(client.server_info().server_id.0, discovered)
    },
  )
}

///|
async fn tag_test_request_text(conn : @http.ServerConnection) -> String {
  @utf8.decode(conn.read_all())
}

///|
async fn tag_test_reply(
  conn : @http.ServerConnection,
  headers : @http.Headers,
  body : String,
) -> Unit {
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
fn tag_test_key() -> @zotctl.ItemKey raise @zotctl.ClientError {
  @zotctl.ItemKey::parse("NATE2345")
}
