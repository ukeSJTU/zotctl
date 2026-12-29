///|
async fn upload_fixture_transaction(
  run : async (@zotctl.Client, @zotctl.UploadSession) -> Unit,
  application~ : async (@http.RequestHeader, @http.ServerConnection) -> Unit = upload_fixture_permit,
  transfer~ : async (@http.ServerConnection) -> Unit = conn => {
    upload_fixture_reply(conn, 201, { "Zotero-Server-ID": "upload-fixture" })
  },
  registration~ : async (@http.ServerConnection) -> Unit = conn => {
    upload_fixture_reply(conn, 204, {
      "Zotero-Server-ID": "upload-fixture",
      "Last-Modified-Version": "24",
    })
  },
  detail~ : async (@http.ServerConnection) -> Unit = conn => {
    upload_fixture_item(conn, mode="imported_file", deleted=false)
  },
  root~ : async (@http.ServerConnection) -> Unit = upload_fixture_root,
  reusable~ : Bool = false,
  grant_key~ : (Int32) -> String = n => "FixtureApiKey\{n}",
  grant_instance~ : (Int32) -> String = _ => "upload-fixture",
  on_base~ : (String) -> Unit = _ => (),
) -> Array[String] {
  let writes = []
  let mut applied = false
  let mut grants = 0
  with_upload_server(
    (req, conn) => {
      match req.path {
        "/api/" => {
          assert_true(req.meth is Get)
          root(conn)
        }
        "/api/users/0/items/ABCD2345" => {
          assert_true(req.meth is Get)
          detail(conn)
        }
        "/api/local/authorize" => {
          writes.push("authorize")
          grants += 1
          upload_fixture_grant(
            conn,
            grant_key(grants),
            reusable,
            instance=grant_instance(grants),
          )
        }
        "/api/users/0/items/ABCD2345/file" => {
          assert_true(req.meth is Post)
          ignore(conn.read_all())
          if !applied {
            applied = true
            writes.push("apply")
            application(req, conn)
          } else {
            writes.push("register")
            registration(conn)
          }
        }
        path if path == "/api/local/uploads/" + UPLOAD_FIXTURE_KEY => {
          writes.push("transfer")
          assert_true(req.meth is Post)
          assert_eq(conn.read_all(), b"abc")
          transfer(conn)
        }
        _ => fail("unexpected route")
      }
    },
    base => {
      let client = @zotctl.Client::new(base_url=base)
      let session = client
        .personal_library()
        .attachments()
        .upload(
          @zotctl.ItemKey::parse("ABCD2345"),
          b"abc",
          "SensitiveName.bin",
          10_000_000_000L,
          New,
        )
      on_base(base)
      run(client, session)
    },
  )
  writes
}

///|
async fn upload_fixture_reply(
  conn : @http.ServerConnection,
  code : Int32,
  headers : @http.Headers,
) -> Unit {
  conn.send_response(code, "Fixture", extra_headers=headers)
  conn.end_response()
}

///|
const UPLOAD_FIXTURE_KEY = "TmpFixtureKey0123456789abcdefXYZ"

///|
async fn upload_fixture_permit(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let host = req.headers.get("Host").unwrap()
  let doc : Json = {
    "url": "http://\{host}/api/local/uploads/\{UPLOAD_FIXTURE_KEY}",
    "uploadKey": UPLOAD_FIXTURE_KEY,
    "contentType": "text/plain",
    "prefix": "",
    "suffix": "",
  }
  upload_fixture_json(conn, doc.stringify())
}

///|
async fn upload_fixture_grant(
  conn : @http.ServerConnection,
  key : String,
  remember : Bool,
  instance~ : String = "upload-fixture",
) -> Unit {
  ignore(conn.read_all())
  let doc : Json = { "key": key, "remember": remember }
  upload_fixture_json(conn, doc.stringify(), instance~)
}

///|
async fn upload_fixture_json(
  conn : @http.ServerConnection,
  body : String,
  instance~ : String = "upload-fixture",
) -> Unit {
  conn.send_response(200, "Fixture", extra_headers={
    "Zotero-Server-ID": instance,
    "Content-Type": "application/json",
  })
  conn.text.write(body)
  conn.end_response()
}

///|
async fn with_upload_server(
  handler : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (String) -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => handler(req, conn))
    })
    run("http://\{server.local_addr()}/api/")
  })
}

///|
async fn upload_fixture_root(conn : @http.ServerConnection) -> Unit {
  conn.send_response(200, "Fixture", extra_headers={
    "X-Zotero-Version": "10.0.11",
    "Zotero-API-Version": "3",
    "Zotero-Schema-Version": "44",
    "Zotero-Server-ID": "upload-fixture",
  })
  conn.end_response()
}

///|
async fn upload_fixture_item(
  conn : @http.ServerConnection,
  mode~ : String,
  deleted~ : Bool,
  group~ : Bool = false,
  user_id~ : Int32 = 0,
  md5~ : String = "11111111111111111111111111111111",
  filename? : String,
  mtime? : Int64,
  omit_mode~ : Bool = false,
) -> Unit {
  let fields : Map[String, Json] = {
    "key": "ABCD2345",
    "version": 23,
    "itemType": "attachment",
    "linkMode": mode,
    "deleted": deleted,
    // A visible on-disk hash is not necessarily the synced hash used by If-None-Match.
    "md5": Json::string(md5),
  }
  if omit_mode {
    fields.remove("linkMode")
  }
  if filename is Some(name) {
    fields["filename"] = Json::string(name)
  }
  if mtime is Some(ms) {
    fields["mtime"] = Json::number(ms.to_double(), repr=ms.to_string())
  }
  let doc : Json = {
    "key": "ABCD2345",
    "version": 23,
    "library": if group {
      { "type": "group", "id": 7 }
    } else {
      { "type": "user", "id": user_id }
    },
    "data": Json::object(fields),
  }
  conn.send_response(200, "Fixture", extra_headers={
    "Zotero-Server-ID": "upload-fixture",
    "Last-Modified-Version": "23",
  })
  conn.text.write(doc.stringify())
  conn.end_response()
}
