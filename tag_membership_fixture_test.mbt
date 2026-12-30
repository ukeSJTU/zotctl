///|
async fn with_tag_write_service(
  respond : async (@http.RequestHeader, @http.ServerConnection, @http.Headers) -> Unit,
  exercise : async (@zotctl.Client) -> Unit,
  schema_version~ : () -> Int32 = () => 44,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_timeout(7000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          let headers : @http.Headers = {
            "Zotero-Server-ID": "tag-write-fixture",
          }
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
