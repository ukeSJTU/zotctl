///|
const EXPECTED_HTML : String = "<p>A &amp; &lt;B&gt;<br>第二行</p>"

///|
fn initial_books() -> Map[String, Json] {
  {
    "AAAA2345": { "itemType": "book", "title": "First" },
    "BBBB2345": { "itemType": "book", "title": "Second" },
    "CCCC2345": {
      "itemType": "note",
      "parentItem": "AAAA2345",
      "note": "old A",
      "version": 7,
    },
    "DDDD2345": {
      "itemType": "note",
      "parentItem": "BBBB2345",
      "note": "old B",
      "version": 7,
    },
  }
}

///|
fn envelope(key : String, data : Json) -> Json {
  {
    "key": key,
    "version": 7,
    "library": { "type": "user", "id": 0 },
    "data": data,
  }
}

///|
fn alter_detail(mode : String, key : String, data : Json) -> Json {
  match mode {
    "wrong-key" => envelope("GGGG2345", data)
    "body" =>
      envelope(key, {
        "itemType": "note",
        "parentItem": "AAAA2345",
        "note": "different",
      })
    "parent" =>
      envelope(key, {
        "itemType": "note",
        "parentItem": "BBBB2345",
        "note": EXPECTED_HTML,
      })
    _ => envelope(key, data)
  }
}

///|
async test "read back the returned key with Notes::get without modifying either older note" {
  for
    (key, mode) in [
      ("EEEE2345", "match"),
      ("FFFF2345", "match"),
      ("EEEE2345", "gone"),
      ("EEEE2345", "other"),
      ("EEEE2345", "wrong-key"),
      ("EEEE2345", "body"),
      ("EEEE2345", "parent"),
    ] {
    let records = initial_books()
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    let trace = []
    let expected : Json = {
      "itemType": "note",
      "parentItem": "AAAA2345",
      "note": EXPECTED_HTML,
    }
    let other = initial_books()
    let mut active = ("A:1", records)
    @async.with_task_group() <| group => {
      group.spawn_bg(no_wait=true) <| () => {
        server.run_forever() <| ((req, conn) => {
          let (id, current) = active
          let body = conn.read_all()
          let verb = match req.meth {
            Get => "GET "
            Post => "POST "
            _ => fail("unexpected HTTP method")
          }
          trace.push(verb + req.path)
          for
            h in [
              "Authorization", "Cookie", "If-Match", "If-None-Match", "If-Modified-Since-Version",
              "If-Unmodified-Since-Version",
            ] {
            assert_true(req.headers.get(h) is None)
          }
          if req.path != "/api/users/0/items" {
            assert_true(
              req.headers.get("Zotero-API-Key") is None &&
              req.headers.get("Zotero-Write-Token") is None,
            )
          }
          if req.path != "/api/" {
            assert_true(req.headers.get("Zotero-Server-ID") == Some("A:1"))
          }
          let readback = req.path == "/api/users/0/items/" + key
          if readback && mode == "gone" {
            conn.send_response(404, "Gone", extra_headers={
              "Zotero-Server-ID": "A:1",
            })
            conn.end_response()
            return
          }
          conn.send_response(200, "Synthetic", extra_headers={
            "Zotero-Server-ID": id,
            "Zotero-API-Version": "3",
            "X-Zotero-Version": "10.0.11",
            "Zotero-Schema-Version": "44",
            "Last-Modified-Version": "7",
          })
          match (req.meth, req.path) {
            (Get, "/api/") => ()
            (Post, "/api/local/authorize") =>
              conn.write(b"{\"key\":\"SyntheticOnly\",\"remember\":false}")
            (Post, "/api/users/0/items") => {
              assert_true(
                req.headers.get("Zotero-API-Key") == Some("SyntheticOnly"),
              )
              guard req.headers.get("Zotero-Write-Token") is Some(token) else {
                fail("no token")
              }
              assert_true(
                token.length() >= 5 &&
                token.length() <= 32 &&
                token
                .iter()
                .all(c => c is ('a'..<='z' | 'A'..<='Z' | '0'..<='9')),
              )
              assert_true(req.headers.get("Zotero-API-Version") == Some("3"))
              guard @json.parse(@utf8.decode(body)) is [entry] else {
                fail("not a single create")
              }
              assert_eq(entry, expected)
              assert_false(current.contains(key))
              current[key] = entry
              let report : Json = {
                "successful": { "0": envelope(key, entry) },
                "success": { "0": key },
                "failed": {},
                "unchanged": {},
              }
              conn.write(@utf8.encode(report.stringify()))
            }
            (Get, path) => {
              let target = if path == "/api/users/0/items/AAAA2345" {
                "AAAA2345"
              } else {
                key
              }
              assert_eq(path, "/api/users/0/items/" + target)
              let found = match current.get(target) {
                None if readback && id == "B:1" => Some(expected)
                existing => existing
              }
              guard found is Some(data) else { fail("missing record") }
              let returned = if readback {
                alter_detail(mode, key, data)
              } else {
                envelope(target, data)
              }
              conn.write(@utf8.encode(returned.stringify()))
            }
            _ => fail("unexpected request")
          }
          conn.end_response()
        })
      }
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.personal_library()
      let items = library.items()
      let draft = @sdk.NewItem::note(
        Text("A & <B>\n第二行"),
        parent=@sdk.ItemKey::parse("AAAA2345"),
      )
      let preview = items.preview_create(draft)
      assert_true(preview.library is Personal && preview.server_id.0 == "A:1")
      assert_eq(preview.after, expected)
      assert_eq(records, initial_books())
      assert_eq(trace, ["GET /api/", "GET /api/users/0/items/AAAA2345"])
      let grant = client.authorize("Example")
      let op = items.create(draft)
      guard op.submit(grant) is Created(created, _) else {
        fail("not confirmed")
      }
      if mode == "other" {
        active = ("B:1", other)
      }
      let verified = try library.notes().get(created) catch {
        @sdk.ClientError(f) => {
          assert_true(
            match mode {
              "gone" => f.reason is NotFound
              "other" => f.reason is InstanceChanged
              "wrong-key" => f.reason is InvalidResponse
              _ => false
            },
          )
          false
        }
        e => raise e
      } noraise {
        detail => {
          assert_true(mode is ("match" | "body" | "parent"))
          detail.item.server_id.0 == preview.server_id.0 &&
          detail.item.library is Personal &&
          detail.item.key.0 == created.0 &&
          detail.parent.map(key => key.0) == Some("AAAA2345") &&
          detail.note == EXPECTED_HTML
        }
      }
      assert_eq(verified, mode == "match")
      assert_true(
        op.outcome() is Some(Created(saved, _)) && saved.0 == created.0,
      )
      let after = initial_books()
      after[created.0] = expected
      assert_eq(records, after)
      assert_eq(other, initial_books())
      assert_eq(records.length(), 5)
      assert_eq(trace, [
        "GET /api/",
        "GET /api/users/0/items/AAAA2345",
        "POST /api/local/authorize",
        "GET /api/",
        "GET /api/users/0/items/AAAA2345",
        "POST /api/users/0/items",
        "GET /api/users/0/items/" + created.0,
      ])
    }
  }
}
