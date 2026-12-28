///|
async fn with_note_update_service(
  respond : async (@http.RequestHeader, Bytes, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader], String) -> Unit,
  id~ : () -> String = () => "update-fixture",
  secret~ : String = "Secret1234",
  remember~ : Bool = false,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req)
        let body = conn.read_all()
        if req.meth is Get {
          assert_eq(body, b"")
          for
            h in [
              "Zotero-API-Key", "Zotero-Write-Token", "Cookie", "Authorization",
            ] {
            assert_true(req.headers.get(h) is None)
          }
        }
        match req.path {
          "/api/" => note_root(conn, id=id())
          "/api/local/authorize" => {
            assert_true(req.meth is Post)
            conn.send_response(200, "Allowed", extra_headers={
              "Zotero-Server-ID": id(),
            })
            let data : Json = { "key": secret, "remember": remember }
            conn.write(@utf8.encode(data.stringify()))
          }
          _ => respond(req, body, conn)
        }
        conn.end_response()
      })
    }
    let url = "http://\{server.local_addr()}/api/"
    run(@zotctl.Client::new(base_url=url), requests, url)
  }
}

///|
async test "notes.update refuses a target containing the complete grant key before I/O" {
  for
    (id, secret, key) in [
      ("fixture-Secret1234", "Secret1234", "ABCD2345"),
      ("update-fixture-1", "ABCD2345", "ABCD2345"),
    ] {
    with_note_update_service(
      (_, _, conn) => {
        note_detail(
          conn,
          { "itemType": "note", "note": "BeforeMark" },
          key~,
          instance=Some(id),
        )
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse(key),
          Html("AfterMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        guard (Ok(operation.submit(grant)) catch { e => Err(e) })
          is Err(@zotctl.ClientError(f)) else {
          fail("expected local refusal")
        }
        assert_true(f.reason is InputError)
        assert_eq(f.operation, "notes.update")
        assert_true(f.item_key is None)
        assert_false("\{Repr(f)}".contains(secret))
        assert_true(operation.outcome() is None)
        assert_true(requests.is_empty())
      },
      id=() => id,
      secret~,
    )
  }
}

///|
async test "notes.update re-reads an unchanged preview without consuming its grant" {
  with_note_update_service(
    (req, _, conn) => {
      assert_eq(req.path, "/api/users/0/items/ABCD2345")
      assert_true(req.meth is Get)
      note_detail(
        conn,
        { "itemType": "note", "note": "BeforeMark" },
        instance=Some("update-fixture-2"),
      )
    },
    (client, requests, _) => {
      let notes = client.personal_library().notes()
      let preview = notes.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        Html("BeforeMark"),
      )
      let grant = client.authorize("Fixture")
      let operation = notes.update(preview)
      requests.clear()
      assert_true(operation.submit(grant) is Unchanged)
      assert_true(operation.outcome() is Some(Unchanged))
      guard (Ok(operation.submit(grant)) catch { e => Err(e) })
        is Err(@zotctl.ClientError({ reason: InputError, .. })) else {
        fail("terminal operation accepted")
      }
      assert_true(notes.update(preview).submit(grant) is Unchanged)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/ABCD2345", "/api/", "/api/users/0/items/ABCD2345",
      ])
    },
    id=() => "update-fixture-2",
  )
}

///|
async test "notes.update stops at discovery when an unbound client finds a replacement instance" {
  let id = Ref("update-fixture-3")
  with_note_update_service(
    (_, _, conn) => {
      note_detail(
        conn,
        { "itemType": "note", "note": "BeforeMark" },
        instance=Some(id.val),
      )
    },
    (client, requests, url) => {
      let notes = client.personal_library().notes()
      let snapshot = notes.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        Html("BeforeMark"),
      )
      let grant = client.authorize("Fixture")
      let target = @zotctl.Client::new(base_url="http://127.0.0.1:1/api/")
        .personal_library()
        .notes()
        .update(snapshot)
      requests.clear()
      guard (Ok(target.submit(grant)) catch { e => Err(e) })
        is Err(@zotctl.ClientError({ reason: InstanceChanged, .. })) else {
        fail("foreign service accepted")
      }
      assert_true(requests.is_empty())
      assert_true(target.outcome() is None)
      id.val = "replacement-fixture"
      let rebound = @zotctl.Client::new(base_url=url)
        .personal_library()
        .notes()
        .update(snapshot)
      guard (Ok(rebound.submit(grant)) catch { e => Err(e) })
        is Err(@zotctl.ClientError({ reason: InstanceChanged, .. })) else {
        fail("replacement instance accepted")
      }
      assert_eq(requests.map(r => r.path), ["/api/"])
      assert_true(rebound.outcome() is None)
      id.val = "update-fixture-3"
      assert_true(notes.update(snapshot).submit(grant) is Unchanged)
    },
    id=() => id.val,
  )
}

///|
async test "notes.update rejects an old preview with a new instance grant without requests" {
  let id = Ref("old-preview-instance")
  with_note_update_service(
    (req, _, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          note_detail(
            conn,
            { "itemType": "note", "note": "BeforeMark" },
            instance=Some(id.val),
          )
        (Post, "/api/users/0/items") =>
          write_note_update_report(
            conn,
            {
              "successful": {},
              "success": {},
              "unchanged": { "0": "ABCD2345" },
              "failed": {},
            },
            id=id.val,
          )
        _ => fail("unexpected request")
      }
    },
    (old_client, requests, url) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let stale = old_client
        .personal_library()
        .notes()
        .preview_update(key, Html("AfterMark"))
      id.val = "new-grant-instance"
      let client = @zotctl.Client::new(base_url=url)
      let notes = client.personal_library().notes()
      let grant = client.authorize("Replacement fixture")
      assert_eq(grant.server_id.0, "new-grant-instance")
      assert_false(grant.remember)
      let operation = notes.update(stale)
      requests.clear()
      guard (Ok(operation.submit(grant)) catch { e => Err(e) })
        is Err(@zotctl.ClientError({ reason: InstanceChanged, .. })) else {
        fail("old preview accepted with a new instance grant")
      }
      assert_true(requests.is_empty())
      assert_true(operation.outcome() is None)
      let fresh = notes.preview_update(key, Html("AfterMark"))
      requests.clear()
      assert_true(notes.update(fresh).submit(grant) is Unchanged)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
      ])
      assert_true(requests[2].meth is Post)
    },
    id=() => id.val,
  )
}

///|
async test "notes.update reports version conflicts even when the old body is still equal" {
  let version = Ref(7L)
  with_note_update_service(
    (req, _, conn) => {
      assert_true(req.meth is Get)
      note_detail(
        conn,
        { "itemType": "note", "note": "BeforeMark" },
        version=version.val,
        instance=Some("update-fixture-4"),
      )
    },
    (client, requests, _) => {
      let notes = client.personal_library().notes()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let preview = notes.preview_update(key, Html("AfterMark"))
      let grant = client.authorize("Fixture")
      let op = notes.update(preview)
      version.val = 8L
      requests.clear()
      guard op.submit(grant) is VersionConflict(Current(current)) else {
        fail("expected current conflict evidence")
      }
      assert_eq(current.version.0, 8L)
      assert_true(
        current.same_parent && current.matches_before && !current.matches_after,
      )
      assert_true(op.outcome() is Some(VersionConflict(Current(_))))
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/ABCD2345",
      ])
      assert_true(
        notes
        .update(notes.preview_update(key, Html("BeforeMark")))
        .submit(grant)
        is Unchanged,
      )
    },
    id=() => "update-fixture-4",
  )
}

///|
async test "notes.update posts just key, exact positive version and replacement for standalone and child notes" {
  for child in [false, true] {
    let parent = "EFGH2345"
    let old : Json = {
      "itemType": "note",
      "note": "BeforeMark",
      "tags": [{ "tag": "TagMarker" }],
      "deleted": false,
    }
    let normalized : Json = { "itemType": "note", "note": "NormalizedMarker" }
    if child && old is Object(fields) && normalized is Object(next) {
      fields["parentItem"] = Json::string(parent)
      next["parentItem"] = Json::string(parent)
    }
    with_note_update_service(
      (req, body, conn) => {
        if req.meth is Get {
          assert_eq(req.path, "/api/users/0/items/ABCD2345")
          note_detail(
            conn,
            old,
            version=9007199254740993L,
            instance=Some("update-fixture-5"),
          )
        } else {
          assert_true(req.meth is Post)
          assert_eq(req.path, "/api/users/0/items")
          let text = @utf8.decode(body)
          let doc = @json.parse(
            text,
            preserve_number_repr=true,
            reject_duplicate_keys=true,
          )
          guard doc is Array([Object(fields)]) && fields.length() == 3 else {
            fail("unexpected patch fields")
          }
          assert_eq(fields["key"], Json::string("ABCD2345"))
          assert_eq(fields["version"].stringify(), "9007199254740993")
          assert_eq(fields["note"], Json::string("<p>第二行 &amp; B</p>"))
          assert_eq(
            req.headers.get("Content-Length"),
            Some(body.length().to_string()),
          )
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(
            req.headers.get("Zotero-Server-ID"),
            Some("update-fixture-5"),
          )
          assert_true(req.headers.get("Zotero-API-Key") == Some("Secret1234"))
          for
            name in [
              "If-Unmodified-Since-Version", "Zotero-Write-Token", "Cookie", "Authorization",
            ] {
            assert_true(req.headers.get(name) is None)
          }
          let item : Json = {
            "key": "ABCD2345",
            "version": Json::number(9007199254740994.0, repr="9007199254740994"),
            "library": { "type": "user", "id": 77 },
            "data": normalized,
          }
          write_note_update_report(
            conn,
            {
              "successful": { "0": item },
              "success": { "0": "ABCD2345" },
              "unchanged": {},
              "failed": {},
            },
            version="9007199254740995",
            id="update-fixture-5",
          )
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Text("第二行 & B"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        guard operation.submit(grant) is Updated(version) else {
          fail("expected an acknowledged update")
        }
        assert_eq(version.0, 9007199254740994L)
        assert_true(operation.outcome() is Some(Updated(_)))
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
        ])
        guard (Ok(notes.update(preview).submit(grant)) catch { e => Err(e) })
          is Err(@zotctl.ClientError({ reason: AuthRequired, .. })) else {
          fail("one-shot grant still available")
        }
        assert_eq(requests.length(), 3)
      },
      id=() => "update-fixture-5",
    )
  }
}

///|
async fn write_note_update_report(
  conn : @http.ServerConnection,
  report : Json,
  version~ : String = "9",
  id~ : String,
) -> Unit {
  conn.send_response(200, "Report", extra_headers={
    "Zotero-Server-ID": id,
    "Last-Modified-Version": version,
  })
  conn.write(@utf8.encode(report.stringify()))
}

///|
async test "notes.update reports unchanged, deleted and failed positions without another read" {
  for code in [0, 404, 409] {
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          note_detail(
            conn,
            { "itemType": "note", "note": "BeforeMark" },
            instance=Some("update-fixture-6"),
          )
        } else {
          let unchanged : Json = if code == 0 {
            { "0": "ABCD2345" }
          } else {
            {}
          }
          let failed : Json = if code == 0 {
            {}
          } else {
            {
              "0": {
                "key": "ABCD2345",
                "code": code,
                "message": "UntrustedMessageMarker",
              },
            }
          }
          write_note_update_report(
            conn,
            {
              "successful": {},
              "success": {},
              "unchanged": unchanged,
              "failed": failed,
            },
            id="update-fixture-6",
          )
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("AfterMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        match (code, operation.submit(grant)) {
          (0, Unchanged) | (404, NotFound) | (409, Failed(409)) => ()
          _ => fail("unexpected result for position")
        }
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
        ])
      },
      id=() => "update-fixture-6",
    )
  }
}

///|
async test "notes.update checks conflicts and invalid reports once without attributing the observed body" {
  for
    (code, check) in [
      (412, "after"),
      (412, "before"),
      (404, "missing"),
      (404, "unidentified"),
      (404, "invalid"),
    ] {
    let posted = Ref(false)
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Post {
          posted.val = true
          let key = if code == 404 { "EFGH2345" } else { "ABCD2345" }
          write_note_update_report(
            conn,
            {
              "successful": {},
              "success": {},
              "unchanged": {},
              "failed": {
                "0": {
                  "key": key,
                  "code": code,
                  "message": "UntrustedMessageMarker",
                },
              },
            },
            id="update-fixture-7",
          )
        } else if !posted.val {
          note_detail(
            conn,
            { "itemType": "note", "note": "BeforeMark" },
            instance=Some("update-fixture-7"),
          )
        } else {
          match check {
            "after" =>
              note_detail(
                conn,
                {
                  "itemType": "note",
                  "note": "AfterMark",
                  "parentItem": "EFGH2345",
                },
                version=9L,
                instance=Some("update-fixture-7"),
              )
            "before" =>
              note_detail(
                conn,
                { "itemType": "note", "note": "BeforeMark" },
                version=8L,
                instance=Some("update-fixture-7"),
              )
            "missing" =>
              conn.send_response(404, "Gone", extra_headers={
                "Zotero-Server-ID": "update-fixture-7",
              })
            "unidentified" => conn.send_response(404, "Gone")
            _ =>
              note_detail(
                conn,
                { "itemType": "note", "note": "AfterMark", "deleted": true },
                instance=Some("update-fixture-7"),
              )
          }
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("AfterMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        match (check, operation.submit(grant)) {
          ("after", VersionConflict(Current(view))) => {
            assert_eq(view.version.0, 9L)
            assert_false(view.same_parent || view.matches_before)
            assert_true(view.matches_after)
          }
          ("before", VersionConflict(Current(view))) => {
            assert_eq(view.version.0, 8L)
            assert_true(
              view.same_parent && view.matches_before && !view.matches_after,
            )
          }
          (_, Unknown(value)) => {
            assert_eq(value.failure.operation, "notes.update")
            assert_true(value.failure.reason is InvalidResponse)
            assert_eq(value.failure.http_status, Some(200))
            assert_eq(value.index, 0)
            assert_eq(value.version.0, 7L)
            assert_eq(value.key.0, "ABCD2345")
            assert_eq(value.server_id.0, "update-fixture-7")
            assert_true(value.library is Personal)
            if check == "missing" {
              assert_true(value.check is Missing)
            } else {
              assert_true(value.check is NotChecked)
            }
          }
          _ => fail("incorrect interpretation of report")
        }
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items", "/api/",
          "/api/users/0/items/ABCD2345",
        ])
      },
      id=() => "update-fixture-7",
    )
  }
}

///|
async test "notes.update classifies whole-request refusal, cooldown and redirects without replay" {
  for
    (status, instance, retry, kind, paths) in [
      (401, "update-fixture-8", "", "auth", 3),
      (403, "update-fixture-8", "", "readonly", 3),
      (501, "update-fixture-8", "", "version", 3),
      (412, "", "", "instance", 3),
      (429, "update-fixture-8", "45", "rejected", 3),
      (503, "update-fixture-8", "45", "http", 3),
      (503, "other-fixture", "45", "switched", 3),
      (412, "other-fixture", "", "switched", 3),
      (302, "update-fixture-8", "", "http", 5),
      (204, "update-fixture-8", "", "invalid", 5),
      (200, "", "", "invalid", 5),
    ] {
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          note_detail(
            conn,
            { "itemType": "note", "note": "BeforeMark" },
            instance=Some("update-fixture-8"),
          )
        } else {
          let headers : Map[@http.CaseInsensitiveString, String] = {
            "Location": "/MustNotFollowMarker",
          }
          if instance != "" {
            headers["Zotero-Server-ID"] = instance
          }
          if retry != "" {
            headers["Retry-After"] = retry
          }
          conn.send_response(
            status,
            "UntrustedStatusMarker",
            extra_headers=headers,
          )
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("AfterMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        let result = Ok(operation.submit(grant)) catch { e => Err(e) }
        let f = match (result, operation.outcome()) {
          (Err(@zotctl.ClientError(error)), Some(Rejected(saved))) => {
            assert_eq(saved.http_status, error.http_status)
            assert_true(
              kind
              is ("auth" | "readonly" | "version" | "instance" | "rejected"),
            )
            saved
          }
          (Ok(Unknown(info)), Some(Unknown(_))) => info.failure
          _ => fail("incorrect whole-request outcome")
        }
        assert_true(
          match (kind, f.reason) {
            ("auth", AuthRequired)
            | ("readonly", ReadOnly)
            | ("version", UnsupportedVersion)
            | ("instance" | "switched", InstanceChanged)
            | ("rejected" | "http", HttpError)
            | ("invalid", InvalidResponse) => true
            _ => false
          },
        )
        assert_eq(f.http_status, Some(status))
        assert_eq(
          f.retry_after_seconds,
          if retry != "" && kind != "switched" {
            Some(45N)
          } else {
            None
          },
        )
        assert_eq(requests.length(), paths)
        assert_eq(requests.filter(r => r.meth is Post).map(r => r.path), [
          "/api/users/0/items",
        ])
        if kind == "switched" {
          ignore(client.server_info()) // Foreign Retry-After must not block the original service.
        }
        for
          marker in [
            "Secret1234", "BeforeMark", "AfterMark", "MustNotFollowMarker", "UntrustedStatusMarker",
          ] {
          assert_false("\{Repr(f)}".contains(marker))
        }
      },
      id=() => "update-fixture-8",
    )
  }
}

///|
async test "notes.update preserves pre-read failures and refuses same-version body or parent drift" {
  let id = "update-invalid-preflight"
  for
    mode in [
      "missing", "body", "parent", "wrong-key", "wrong-library", "trashed", "wrong-instance",
    ] {
    let mut preparing = true
    with_note_update_service(
      (req, _, conn) => {
        assert_true(req.meth is Get)
        if preparing {
          note_detail(
            conn,
            {
              "itemType": "note",
              "note": "BeforeMark",
              "parentItem": "EFGH2345",
            },
            instance=Some(id),
          )
        } else if mode == "missing" {
          conn.send_response(404, "Gone")
        } else {
          let data : Json = {
            "itemType": "note",
            "note": if mode == "body" {
              "ExternalBodyMarker"
            } else {
              "BeforeMark"
            },
            "parentItem": if mode == "parent" {
              "QRST2345"
            } else {
              "EFGH2345"
            },
            "deleted": mode == "trashed",
          }
          note_detail(
            conn,
            data,
            key=if mode == "wrong-key" { "BCDE2345" } else { "ABCD2345" },
            library={
              "type": if mode == "wrong-library" {
                "group"
              } else {
                "user"
              },
              "id": 77,
            },
            instance=Some(if mode == "wrong-instance" { "foreign" } else { id }),
          )
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("BeforeMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        preparing = false
        requests.clear()
        guard (Ok(operation.submit(grant)) catch { e => Err(e) })
          is Err(@zotctl.ClientError(f)) else {
          fail("invalid pre-read accepted")
        }
        assert_true(
          match (mode, f.reason, f.operation) {
            ("missing", @zotctl.Reason::NotFound, "items.get")
            | ("wrong-instance", InstanceChanged, "items.get")
            | ("wrong-key" | "wrong-library", InvalidResponse, "items.get")
            | ("body" | "parent", InvalidResponse, "notes.update")
            | ("trashed", InputError, "notes.update") => true
            _ => false
          },
        )
        assert_true(operation.outcome() is None)
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345",
        ])
        assert_false("\{Repr(f)}".contains("ExternalBodyMarker"))
        preparing = true
        assert_true(operation.submit(grant) is Unchanged)
      },
      id=() => id,
    )
  }
}

///|
async test "notes.update keeps report anomalies unknown even when the read-back matches the replacement" {
  let id = "update-invalid-success"
  for
    mode in [
      "wrong-key", "wrong-parent", "wrong-library", "old-version", "above-library",
      "no-version", "overflow", "wrong-index", "overlap", "duplicate", "bad-utf8",
      "noninteger-code",
    ] {
    let posted = Ref(false)
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          note_detail(
            conn,
            {
              "itemType": "note",
              "note": if posted.val {
                "AfterMark"
              } else {
                "BeforeMark"
              },
            },
            version=if posted.val { 12L } else { 7L },
            instance=Some(id),
          )
        } else {
          posted.val = true
          let headers : Map[@http.CaseInsensitiveString, String] = {
            "Zotero-Server-ID": id,
          }
          match mode {
            "no-version" => ()
            "overflow" =>
              headers["Last-Modified-Version"] = "9223372036854775808"
            _ => headers["Last-Modified-Version"] = "9"
          }
          conn.send_response(200, "Report", extra_headers=headers)
          let key = if mode == "wrong-key" { "EFGH2345" } else { "ABCD2345" }
          let index = if mode == "wrong-index" { "1" } else { "0" }
          let data : Json = if mode == "wrong-parent" {
            {
              "itemType": "note",
              "note": "AfterMark",
              "parentItem": "QRST2345",
            }
          } else {
            { "itemType": "note", "note": "AfterMark" }
          }
          let item : Json = {
            "key": key,
            "version": match mode {
              "old-version" => 7
              "above-library" => 10
              _ => 8
            },
            "library": {
              "type": if mode == "wrong-library" {
                "group"
              } else {
                "user"
              },
              "id": 77,
            },
            "data": data,
          }
          let unchanged : Json = if mode == "overlap" {
            { "0": "ABCD2345" }
          } else {
            {}
          }
          let report : Json = {
            "successful": Json::object(Map([(index, item)])),
            "success": Json::object(Map([(index, Json::string(key))])),
            "unchanged": unchanged,
            "failed": {},
          }
          conn.write(
            match mode {
              "duplicate" =>
                @utf8.encode(
                  "{\"failed\":{}," + report.stringify()[1:].to_owned(),
                )
              "bad-utf8" => b"\xFF"
              "noninteger-code" =>
                b"{\"successful\":{},\"success\":{},\"unchanged\":{},\"failed\":{\"0\":{\"key\":\"ABCD2345\",\"code\":404.0,\"message\":\"ServiceMarker\"}}}"
              _ => @utf8.encode(report.stringify())
            },
          )
        }
      },
      (client, requests, _) => {
        let notes = client.personal_library().notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("AfterMark"),
        )
        let grant = client.authorize("Fixture")
        let operation = notes.update(preview)
        requests.clear()
        guard operation.submit(grant)
          is Unknown(
            {
              failure: { reason: InvalidResponse, http_status: Some(200), .. },
              check: Current(c),
              ..
            },
          ) else {
          fail("trusted malformed report: " + mode)
        }
        assert_true(c.matches_after && !c.matches_before && c.same_parent)
        assert_eq(c.version.0, 12L)
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items", "/api/",
          "/api/users/0/items/ABCD2345",
        ])
      },
      id=() => id,
    )
  }
}
