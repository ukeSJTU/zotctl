///|
async fn replace_text(client : @sdk.Client) -> Unit {
  let library = client.personal_library()
  let text = library.fulltext()
  let first = @sdk.ItemKey::parse("ABCD2345")
  let second = @sdk.ItemKey::parse("EFGH2345")
  let update = @sdk.FulltextUpdate::new(first, "  First 𝄞\n")
  let single = text.preview_put(update)
  guard single.entries[0].disposition is NeedsWrite else {
    fail("fixture did not need the expected PUT")
  }
  let receipt = text.put(single, client.authorize("Offline fulltext example"))
  guard receipt.entries[0].outcome is Written &&
    text.get(first) is Read(saved) &&
    saved.content == "  First 𝄞\n" else {
    fail("PUT not confirmed; do not replay")
  }

  // The condition comes from this same library, not from text.get/changes.
  let version = library.items().list(limit=1).version
  let preview = text.preview_write_many(
    [
      @sdk.FulltextUpdate::new(first, "Revised text\n", indexed_pages=1L),
      @sdk.FulltextUpdate::new(second, ""),
    ],
    version,
  )
  let operation = preview.operation()
  let report = operation.submit(client.authorize("Offline fulltext example"))
  guard report.entries.iter().all(row => row.outcome is Written) &&
    report.library_version is Some(written) &&
    text.get(first) is Read(revised) &&
    revised.content == "Revised text\n" &&
    revised.indexed_pages == Some(1L) &&
    text.get(second) is Read(empty) &&
    empty.content.is_empty() else {
    fail("batch not confirmed; inspect the report before deciding what to do")
  }
  println(
    "Confirmed and read back one PUT and two POST entries (library version \{written.0}).",
  )
}

///|
const INSTANCE = "fulltext-example"

///|
const GRANT = "SyntheticFulltextGrant"

///|
async fn response(
  conn : @http.ServerConnection,
  status : Int32,
  version~ : Int32,
  body? : Json,
  count? : Int32,
) -> Unit {
  let headers : @http.Headers = {
    "Zotero-Server-ID": INSTANCE,
    "Last-Modified-Version": version.to_string(),
  }
  if count is Some(n) {
    headers["Total-Results"] = n.to_string()
  }
  conn.send_response(status, "Synthetic", extra_headers=headers)
  if body is Some(json) {
    conn.text.write(json.stringify())
  }
}

///|
fn check_write(request : @http.RequestHeader) -> Unit raise {
  guard request.headers.get("Zotero-API-Key") == Some(GRANT) &&
    request.headers.get("Zotero-API-Version") == Some("3") &&
    request.headers.get("Zotero-Server-ID") == Some(INSTANCE) &&
    request.headers.get("Content-Type") == Some("application/json") else {
    fail("unexpected write headers")
  }
}

///|
fn main {
  // The example owns its service and grants. It never opens Zotero or a keyring.
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let cache : Map[String, (Json, Int32)] = Map([])
  let mut version = 73
  let mut puts = 0
  let mut batches = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => {
        match (request.path, request.meth) {
          ("/api/", Get) =>
            conn.send_response(200, "Synthetic", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "Zotero-Server-ID": INSTANCE,
            })
          ("/api/local/authorize", Post) => {
            ignore(conn.read_all())
            response(conn, 200, version~, body={
              "key": GRANT,
              "remember": false,
            })
          }
          (path, Get) if path.has_prefix("/api/users/0/items?") =>
            response(conn, 200, version~, body=[], count=0)
          ("/api/users/0/fulltext", Post) => {
            check_write(request)
            guard request.headers.get("If-Unmodified-Since-Version") ==
              Some("74") &&
              @json.parse(conn.text.read_all()) is Array(rows) &&
              rows.length() == 2 else {
              fail("expected one batch with the library version from list")
            }
            batches += 1
            let successful : Map[String, Json] = Map([])
            for i, row in rows {
              guard row is Object(fields) &&
                fields.get("key") is Some(String(key)) else {
                fail("missing batch key")
              }
              fields.remove("key")
              version += 1
              cache[key] = (row, version)
              successful[i.to_string()] = { "key": key }
            }
            response(conn, 200, version~, body={
              "successful": Json::object(successful),
              "failed": {},
              "unchanged": {},
            })
          }
          (path, verb) if path.has_prefix("/api/users/0/items/") => {
            let key = path.split("/").to_array()[5].to_owned()
            guard key is ("ABCD2345" | "EFGH2345") else {
              fail("unexpected fixture attachment")
            }
            match (path.has_suffix("/fulltext"), verb) {
              (false, Get) =>
                response(conn, 200, version=41, body={
                  "key": key,
                  "version": 41,
                  "library": { "type": "user", "id": 31 },
                  "data": {
                    "itemType": "attachment",
                    "linkMode": "imported_file",
                    "contentType": "application/pdf",
                  },
                })
              (true, Get) =>
                if cache.get(key) is Some((body, observed)) {
                  response(conn, 200, version=observed, body~)
                } else {
                  response(conn, 404, version~)
                }
              (true, Put) => {
                check_write(request)
                let body = @json.parse(conn.text.read_all())
                guard request.headers.get("If-Unmodified-Since-Version") is None &&
                  body is Object(fields) &&
                  !fields.contains("key") else {
                  fail("expected unconditional PUT without a body key")
                }
                puts += 1
                version += 1
                cache[key] = (body, version)
                response(conn, 204, version~)
              }
              _ => fail("unexpected item request")
            }
          }
          _ => fail("unexpected request")
        }
      })
    })
    @async.with_timeout(4000, () => {
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      replace_text(client)
      assert_eq((puts, batches), (1, 1))
    })
  })
}
