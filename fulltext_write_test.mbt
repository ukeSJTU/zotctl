///|
async test "Z105 Fulltext::preview_put reads exact content and ignores omitted statistics without authorization" {
  let instance = "fulltext-exact-preview"
  let identity = Some(instance)
  with_groups(
    (req, conn) => {
      check_fulltext_read(req, instance)
      match req.path {
        "/api/users/0/items/ABCD2345" =>
          fulltext_response(
            conn,
            fulltext_attachment_detail(id="31"),
            version=Some("41"),
            identity~,
          )
        "/api/users/0/items/ABCD2345/fulltext" =>
          fulltext_response(
            conn,
            "{\"content\":\" 𝄞\\n\",\"indexedPages\":2}",
            version=Some("43"),
            identity~,
          )
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let text = client.personal_library().fulltext()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let same = text.preview_put(@zotctl.FulltextUpdate::new(key, " 𝄞\n"))
      assert_true(same.entries[0].disposition is Identical)
      assert_eq(same.entries[0].key.0, key.0)
      let different = text.preview_put(
        @zotctl.FulltextUpdate::new(key, " 𝄞\n", indexed_pages=1L),
      )
      assert_true(different.entries[0].disposition is NeedsWrite)
      assert_true(requests.iter().all(req => req.meth is Get))
    },
    instance~,
  )
}

///|
async test "Z105 Fulltext::preview_put only accepts confirmed cache misses on live cacheable files" {
  for
    index, (metadata, has_identity, needs_write, reads_cache) in [
      (
        ",\"linkMode\":\"linked_file\",\"contentType\":\"application/pdf\"", true,
        true, true,
      ),
      (
        ",\"linkMode\":\"linked_file\",\"contentType\":\"application/pdf\"", false,
        false, true,
      ),
      (
        ",\"linkMode\":\"linked_file\",\"contentType\":\"application/pdf\",\"deleted\":true",
        true, false, false,
      ),
      (
        ",\"linkMode\":\"linked_url\",\"contentType\":\"application/pdf\"", true,
        false, false,
      ),
      (
        ",\"linkMode\":\"linked_file\",\"contentType\":\"private-marker\"", true,
        false, false,
      ),
    ] {
    let instance = "fulltext-cache-miss-\{index}"
    let identity = if has_identity { Some(instance) } else { None }
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/groups/7/items/ABCD2345" =>
            fulltext_response(
              conn,
              fulltext_attachment_detail(kind="group", id="7", metadata~),
              version=Some("41"),
              identity=Some(instance),
            )
          "/api/groups/7/items/ABCD2345/fulltext" =>
            fulltext_response(conn, "private-error", status=404, identity~)
          _ => fail("unexpected request")
        }
      },
      (client, requests) => {
        let text = client.group_library(@zotctl.GroupId::parse("7")).fulltext()
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let row = text.preview_put(@zotctl.FulltextUpdate::new(key, "")).entries[0]
        assert_eq(row.disposition is NeedsWrite, needs_write)
        assert_eq(row.disposition is Blocked(_), !needs_write)
        assert_eq(
          requests.iter().any(req => req.path.has_suffix("/fulltext")),
          reads_cache,
        )
      },
      instance~,
    )
  }
}

///|
async test "Z105 Fulltext::put sends one authorized unconditional JSON PUT and reads the exact saved text in each library" {
  fulltext_put_readback(group=false)
  fulltext_put_readback(group=true)
}

///|
async fn fulltext_put_readback(group~ : Bool) -> Unit {
  let instance = if group {
    "fulltext-put-group"
  } else {
    "fulltext-put-personal"
  }
  let identity = Some(instance)
  let (library, kind, id) = if group {
    ("groups/7", "group", "7")
  } else {
    ("users/0", "user", "31")
  }
  let detail = "/api/\{library}/items/ABCD2345"
  let route = detail + "/fulltext"
  let mut cache = "{\"content\":\"old\"}"
  let mut writes = 0
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        (path, Get) if path == detail =>
          fulltext_write_detail(conn, "ABCD2345", kind, id, instance~)
        (path, Get) if path == route => {
          check_fulltext_read(req, instance)
          fulltext_response(
            conn,
            cache,
            version=Some(if writes == 0 { "43" } else { "51" }),
            identity~,
          )
        }
        (path, Put) if path == route => {
          writes += 1
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(req.headers.get("Zotero-Server-ID"), identity)
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureFulltextSecret"),
          )
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          assert_true(req.headers.get("If-Unmodified-Since-Version") is None)
          assert_true(req.headers.get("Zotero-Write-Token") is None)
          let body = conn.text.read_all()
          assert_eq(@json.parse(body), {
            "content": " 𝄞\n",
            "indexedPages": 0,
          })
          cache = body
          fulltext_response(conn, "", status=204, version=Some("51"), identity~)
        }
        _ => fail("unexpected request")
      }
    },
    (client, _) => {
      let selected = if group {
        client.group_library(@zotctl.GroupId::parse("7"))
      } else {
        client.personal_library()
      }
      let text = selected.fulltext()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = text.preview_put(
        @zotctl.FulltextUpdate::new(key, " 𝄞\n", indexed_pages=0L),
      )
      let report = text.put(plan, client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Written)
      assert_true(report.library_version is Some(v) && v.0 == 51L)
      guard text.get(key) is Read(saved) else { fail("expected saved content") }
      assert_eq(saved.content, " 𝄞\n")
      assert_eq(saved.indexed_pages, Some(0L))
      assert_eq(saved.fulltext_version.0, 51L)
      assert_eq(writes, 1)
    },
    instance~,
  )
}

///|
fn check_fulltext_read(
  req : @http.RequestHeader,
  instance : String,
) -> Unit raise {
  assert_true(req.meth is Get)
  assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
  assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
  for name, _ in req.headers {
    let field = name.to_string().to_lower()
    assert_true(
      !field.has_prefix("if-") &&
      !(field
      is ("authorization" | "zotero-api-key" | "zotero-write-token" | "cookie")),
    )
  }
}

///|
async fn fulltext_write_list(
  conn : @http.ServerConnection,
  version : String,
  instance~ : String,
) -> Unit {
  conn.send_response(200, "Fixture", extra_headers={
    "Zotero-Server-ID": instance,
    "Last-Modified-Version": version,
    "Total-Results": "0",
  })
  conn.text.write("[]")
}

///|
async test "Z106 Fulltext::preview_write_many rejects invalid physical batches locally" {
  let instance = "fulltext-preview-boundaries"
  let mut version = "0"
  with_groups(
    (req, conn) => {
      guard req.path.has_prefix("/api/groups/7/items?") else {
        fail("unexpected request")
      }
      fulltext_write_list(conn, version, instance~)
    },
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      let text = library.fulltext()
      let zero = library.items().list().version
      version = "9007199254740992"
      let invalid_version = library.items().list().version
      let updates = Array::makei(11, index => {
        @zotctl.FulltextUpdate::new(
          @zotctl.ItemKey::parse(batch_fixture_key(index)),
          "",
        )
      })
      let count = requests.length()
      for
        (input, condition) in [
          ([], zero),
          (updates, zero),
          ([updates[0], updates[0]], zero),
          ([updates[0]], invalid_version),
        ] {
        let failure = expect_failure(() => {
          ignore(text.preview_write_many(input, condition))
        })
        assert_true(failure.reason is InputError && failure.http_status is None)
      }
      assert_eq(requests.length(), count)
    },
    instance~,
  )
}

///|
async fn fulltext_write_detail(
  conn : @http.ServerConnection,
  key : String,
  kind : String,
  id : String,
  instance~ : String,
) -> Unit {
  let row =
    $|{"key":"\{key}","version":41,"library":{"type":"\{kind}","id":\{id}},"data":{"itemType":"attachment","linkMode":"imported_file","contentType":"application/pdf"}}
  fulltext_response(conn, row, version=Some("41"), identity=Some(instance))
}

///|
async test "Z106 Fulltext::write_many submits one conditional POST at 1 and 10 inputs and remaps skipped positions" {
  for (count, skip) in [(1, false), (10, false), (10, true)] {
    let instance = "fulltext-batch-boundaries-\{count}-\{skip}"
    let identity = Some(instance)
    let keys = Array::makei(count, batch_fixture_key)
    let sent = if skip { keys[1:].to_owned() } else { keys }
    let mut writes = 0
    with_groups(
      (req, conn) => {
        match (req.path, req.meth) {
          ("/api/local/authorize", Post) =>
            fulltext_response(
              conn,
              "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
              identity~,
            )
          ("/api/groups/7/fulltext", Post) => {
            writes += 1
            assert_eq(req.headers.get("Zotero-Server-ID"), identity)
            assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
            assert_eq(
              req.headers.get("Zotero-API-Key"),
              Some("FixtureFulltextSecret"),
            )
            assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("0"))
            assert_eq(req.headers.get("Content-Type"), Some("application/json"))
            assert_true(req.headers.get("Zotero-Write-Token") is None)
            let body : Json = Json::array(
              sent.map(key => { "key": key, "content": "" }),
            )
            assert_eq(@json.parse(conn.text.read_all()), body)
            let successful : Map[String, Json] = Map([])
            for index, key in sent {
              successful[index.to_string()] = { "key": key }
            }
            let report : Json = {
              "successful": Json::object(successful),
              "unchanged": {},
              "failed": {},
            }
            fulltext_response(
              conn,
              report.stringify(),
              version=Some("55"),
              identity~,
            )
          }
          (path, Get) if path.has_prefix("/api/groups/7/items?") =>
            fulltext_write_list(conn, "0", instance~)
          (path, Get) if path.has_suffix("/fulltext") => {
            check_fulltext_read(req, instance)
            if skip && path.contains(keys[0]) {
              fulltext_response(
                conn,
                "{\"content\":\"\",\"indexedChars\":100}",
                version=Some("42"),
                identity~,
              )
            } else {
              fulltext_response(conn, "", status=404, identity~)
            }
          }
          (path, Get) if path.has_prefix("/api/groups/7/items/") =>
            fulltext_write_detail(
              conn,
              path.split("/").last().unwrap().to_owned(),
              "group",
              "7",
              instance~,
            )
          _ => fail("unexpected request")
        }
      },
      (client, _) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        let text = library.fulltext()
        let condition = library.items().list().version
        let updates = []
        for key in keys {
          updates.push(
            @zotctl.FulltextUpdate::new(@zotctl.ItemKey::parse(key), ""),
          )
        }
        let plan = text.preview_write_many(updates, condition)
        let report = text.write_many(plan, client.authorize("Fixture"))
        assert_eq(report.entries.length(), count)
        assert_true(report.library_version is Some(v) && v.0 == 55L)
        for i in 0..<count {
          let row = report.entries[i]
          assert_eq(row.key.0, keys[i])
          assert_eq(row.outcome is Skipped, skip && i == 0)
          assert_eq(row.outcome is Written, !(skip && i == 0))
        }
        assert_eq(writes, 1)
      },
      instance~,
    )
  }
}

///|
async fn with_fulltext_write_batch(
  count : Int32,
  response : async (@http.ServerConnection, String?) -> Unit,
  run : async (
    @zotctl.Client,
    @zotctl.Fulltext,
    @zotctl.FulltextWritePreview,
    Array[@http.RequestHeader],
  ) -> Unit,
  recovery~ : async (String, @http.ServerConnection, String?) -> Unit = (
    _,
    conn,
    identity,
  ) => fulltext_response(conn, "", status=404, identity~),
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let instance = "fulltext-batch-\{server.local_addr().port}"
  let identity = Some(instance)
  let mut dispatched = false
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        ("/api/groups/7/fulltext", Post) => {
          assert_true(!dispatched)
          dispatched = true
          ignore(conn.read_all())
          response(conn, identity)
        }
        (path, Get) if path.has_prefix("/api/groups/7/items?") =>
          fulltext_write_list(conn, "73", instance~)
        (path, Get) if path.has_suffix("/fulltext") => {
          check_fulltext_read(req, instance)
          if dispatched {
            recovery(path, conn, identity)
          } else {
            fulltext_response(conn, "", status=404, identity~)
          }
        }
        (path, Get) if path.has_prefix("/api/groups/7/items/") =>
          fulltext_write_detail(
            conn,
            path.split("/").last().unwrap().to_owned(),
            "group",
            "7",
            instance~,
          )
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      let text = library.fulltext()
      let condition = library.items().list().version
      let updates = []
      for n in 0..<count {
        updates.push(
          @zotctl.FulltextUpdate::new(
            @zotctl.ItemKey::parse(batch_fixture_key(n)),
            "PrivateContent𝄞",
            indexed_chars=3L,
          ),
        )
      }
      run(client, text, text.preview_write_many(updates, condition), requests)
    },
    server~,
    instance~,
  )
}

///|
async test "Z106 Fulltext::write_many distinguishes confirmed, unchanged, rejected, conflict and ambiguous failures" {
  let report =
    #|{"successful":{"0":{"key":"ABCDEF22"}},"success":{"0":"ABCDEF22"},"unchanged":{"1":"ABCDEF23"},"failed":{"2":{"key":"ABCDEF24","code":404,"message":"private-source"},"3":{"key":"ABCDEF25","code":412},"4":{"key":"ABCDEF26","code":400,"message":"private-late-failure"}}}
  with_fulltext_write_batch(
    5,
    (conn, identity) => {
      fulltext_response(conn, report, version=Some("74"), identity~)
    },
    (client, text, plan, _) => {
      let receipt = text.write_many(plan, client.authorize("Fixture"))
      assert_true(receipt.entries[0].outcome is Written)
      assert_true(receipt.entries[1].outcome is Unchanged)
      assert_true(
        receipt.entries[2].outcome is Rejected(f) &&
        f.http_status == Some(404) &&
        f.reason is NotFound,
      )
      assert_true(
        receipt.entries[3].outcome is VersionConflict(f) &&
        f.http_status == Some(412),
      )
      assert_true(
        receipt.entries[4].outcome is Unknown(f) && f.http_status == Some(400),
      )
    },
  )
}

///|
async test "Z106 Fulltext::write_many reports all sent positions Unknown for globally invalid batch receipts" {
  let valid =
    #|{"successful":{"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"unchanged":{},"failed":{}}
  for
    (body, version) in [
      ("{", "74"),
      ("[]", "74"),
      (valid, "74,74"),
      (valid, "9007199254740992"),
      (
        (
          #|{"successful":{"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"unchanged":{},"failed":{"2":{}}}
        ),
        "74",
      ),
      (
        (
          #|{"successful":{"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"unchanged":{},"failed":{"00":{}}}
        ),
        "74",
      ),
      (
        (
          #|{"successful":{"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"unchanged":{},"failed":[]}
        ),
        "74",
      ),
      (
        (
          #|{"successful":{"0":{"key":"ABCDEF22"},"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"unchanged":{},"failed":{}}
        ),
        "74",
      ),
    ] {
    with_fulltext_write_batch(
      2,
      (conn, identity) => {
        fulltext_response(conn, body, version=Some(version), identity~)
      },
      (client, text, plan, _) => {
        let receipt = text.write_many(plan, client.authorize("Fixture"))
        assert_true(receipt.library_version is None)
        for row in receipt.entries {
          assert_true(row.outcome is Unknown(f) && f.http_status == Some(200))
        }
      },
    )
  }
}

///|
async test "Z106 Fulltext::write_many isolates local report defects without trusting success alone" {
  let body =
    #|{"successful":{"0":{"key":"ABCDEF22"},"2":{"key":"ABCDEF24"},"3":{"key":"WRONG234"},"5":{"key":"ABCDEF27"},"7":{"key":7}},"success":{"0":"ABCDEF22","1":"ABCDEF23","5":"WRONG234"},"unchanged":{"2":"ABCDEF24"},"failed":{"4":{"key":"ABCDEF26","code":400.0}}}
  with_fulltext_write_batch(
    8,
    (conn, identity) => {
      fulltext_response(conn, body, version=Some("74"), identity~)
    },
    (client, text, plan, _) => {
      let receipt = text.write_many(plan, client.authorize("Fixture"))
      assert_true(receipt.library_version is Some(v) && v.0 == 74L)
      assert_true(receipt.entries[0].outcome is Written)
      for i in 1..<8 {
        assert_true(
          receipt.entries[i].outcome is Unknown(f) &&
          f.http_status == Some(200) &&
          f.reason is InvalidResponse,
          msg=i.to_string(),
        )
      }
    },
  )
}

///|
async test "Z106 Fulltext::write_many requires a supplied compatibility map to agree for each success" {
  let body =
    #|{"successful":{"0":{"key":"ABCDEF22"},"1":{"key":"ABCDEF23"}},"success":{"0":"ABCDEF22"},"unchanged":{},"failed":{}}
  with_fulltext_write_batch(
    2,
    (conn, identity) => {
      fulltext_response(conn, body, version=Some("74"), identity~)
    },
    (client, text, plan, _) => {
      let report = text.write_many(plan, client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Written)
      assert_true(
        report.entries[1].outcome is Unknown(f) && f.reason is InvalidResponse,
      )
    },
  )
}

///|
async test "Z106 Fulltext::write_many classifies HTTP 412 only with unique matching instance" {
  for mode in ["matching", "replacement", "duplicate", "missing"] {
    with_fulltext_write_batch(
      2,
      (conn, bound) => {
        let identity = match mode {
          "matching" => bound
          "replacement" => Some("other-instance")
          "duplicate" => bound.map(id => "\{id},\{id}")
          _ => None
        }
        fulltext_response(conn, "private-error", status=412, identity~)
      },
      (client, text, plan, requests) => {
        let receipt = text.write_many(plan, client.authorize("Fixture"))
        assert_true(receipt.library_version is None)
        for row in receipt.entries {
          match mode {
            "matching" =>
              assert_true(
                row.outcome is VersionConflict(f) && f.http_status == Some(412),
              )
            "replacement" =>
              assert_true(
                row.outcome is Unknown(f) &&
                f.reason is InstanceChanged &&
                f.http_status == Some(412),
              )
            _ =>
              assert_true(
                row.outcome is Unknown(f) &&
                f.reason is InvalidResponse &&
                f.http_status == Some(412),
              )
          }
        }
        if mode != "matching" {
          assert_eq(requests.last().unwrap().path, "/api/groups/7/fulltext")
          assert_true(
            receipt.entries.iter().all(row => row.check is NotChecked),
          )
        } else {
          assert_true(receipt.entries.iter().all(row => row.check is Differs))
        }
      },
    )
  }
}

///|
async test "Z105 Z106 fulltext writes distinguish explicit protocol refusals from unverified responses" {
  for status in [400, 401, 403, 404, 412] {
    let instance = "fulltext-put-protocol-\{status}"
    let identity = Some(instance)
    with_groups(
      (req, conn) => {
        match (req.path, req.meth) {
          ("/api/local/authorize", Post) =>
            fulltext_response(
              conn,
              "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
              identity~,
            )
          ("/api/users/0/items/ABCD2345", Get) =>
            fulltext_write_detail(conn, "ABCD2345", "user", "31", instance~)
          ("/api/users/0/items/ABCD2345/fulltext", Get) =>
            fulltext_response(conn, "", status=404, identity~)
          ("/api/users/0/items/ABCD2345/fulltext", Put) => {
            ignore(conn.read_all())
            fulltext_response(conn, "private-error", status~, identity~)
          }
          _ => fail("unexpected request")
        }
      },
      (client, requests) => {
        let text = client.personal_library().fulltext()
        let plan = text.preview_put(
          @zotctl.FulltextUpdate::new(@zotctl.ItemKey::parse("ABCD2345"), ""),
        )
        let report = text.put(plan, client.authorize("Fixture"))
        let outcome = report.entries[0].outcome
        if status == 412 {
          assert_true(
            outcome is Unknown(f) &&
            f.reason is InvalidResponse &&
            f.http_status == Some(status),
          )
        } else {
          guard outcome is Rejected(f) else {
            fail("expected explicit rejection")
          }
          assert_eq(f.http_status, Some(status))
          match status {
            400 => assert_true(f.reason is HttpError)
            401 => assert_true(f.reason is AuthRequired)
            403 => assert_true(f.reason is ReadOnly)
            _ => assert_true(f.reason is NotFound)
          }
          assert_true(requests.last().unwrap().meth is Put)
        }
      },
      instance~,
    )
  }
  for status in [413, 428] {
    with_fulltext_write_batch(
      1,
      (conn, identity) => {
        fulltext_response(conn, "private-error", status~, identity~)
      },
      (client, text, plan, requests) => {
        let receipt = text.write_many(plan, client.authorize("Fixture"))
        assert_true(
          receipt.entries[0].outcome is Rejected(f) &&
          f.reason is HttpError &&
          f.http_status == Some(status),
        )
        assert_true(requests.last().unwrap().meth is Post)
      },
    )
  }
}

///|
async test "Z109 Fulltext::write_many uses read-only evidence for uncertain outcomes and version conflicts" {
  let body =
    #|{"successful":{"0":{"key":"ABCDEF22"}},"unchanged":{},"failed":{"1":{"key":"ABCDEF23","code":400},"2":{"key":"ABCDEF24","code":412}}}
  let checked = []
  with_fulltext_write_batch(
    4,
    (conn, identity) => {
      fulltext_response(conn, body, version=Some("74"), identity~)
    },
    (client, text, plan, requests) => {
      let report = text.write_many(plan, client.authorize("Fixture"))
      assert_eq(checked, ["ABCDEF23", "ABCDEF24", "ABCDEF25"])
      assert_true(report.entries[0].outcome is Written)
      assert_true(report.entries[1].outcome is Unknown(_))
      assert_true(report.entries[2].outcome is VersionConflict(_))
      assert_true(report.entries[3].outcome is Unknown(_))
      assert_true(report.entries[0].check is NotChecked)
      assert_true(report.entries[1].check is Matches)
      assert_true(report.entries[2].check is Differs)
      assert_true(report.entries[3].check is Unconfirmed)
      assert_eq(
        requests
        .iter()
        .filter(req => req.path == "/api/groups/7/fulltext")
        .count(),
        1,
      )
    },
    recovery=(path, conn, identity) => {
      let key = path.split("/").to_array()[5].to_owned()
      checked.push(key)
      match key {
        "ABCDEF23" =>
          fulltext_response(
            conn,
            "{\"content\":\"PrivateContent𝄞\",\"indexedChars\":3}",
            version=Some("74"),
            identity~,
          )
        "ABCDEF24" =>
          fulltext_response(
            conn,
            "{\"content\":\"PrivateContent𝄞\",\"indexedChars\":4}",
            version=Some("74"),
            identity~,
          )
        _ =>
          fulltext_response(
            conn,
            "{\"PRIVATE_BODY\":false}",
            version=Some("74"),
            identity~,
          )
      }
    },
  )
}

///|
async test "Z109 Fulltext::write_many blocks all personal writes when an actual library ID disagrees" {
  let instance = "fulltext-personal-library-anchor"
  let identity = Some(instance)
  let mut second_id = "32"
  let mut writes = 0
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        ("/api/users/0/items/ABCDEF22", Get) =>
          fulltext_write_detail(conn, "ABCDEF22", "user", "31", instance~)
        ("/api/users/0/items/ABCDEF23", Get) =>
          fulltext_write_detail(conn, "ABCDEF23", "user", second_id, instance~)
        (path, Get) if path.has_prefix("/api/users/0/items?") =>
          fulltext_write_list(conn, "73", instance~)
        (path, Get) if path.has_suffix("/fulltext") =>
          fulltext_response(conn, "", status=404, identity~)
        ("/api/users/0/fulltext", Post) => {
          writes += 1
          ignore(conn.read_all())
          fulltext_response(
            conn,
            "{\"successful\":{\"0\":{\"key\":\"ABCDEF22\"}},\"unchanged\":{},\"failed\":{}}",
            version=Some("74"),
            identity~,
          )
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let library = client.personal_library()
      let text = library.fulltext()
      let version = library.items().list().version
      let a = @zotctl.FulltextUpdate::new(
        @zotctl.ItemKey::parse("ABCDEF22"),
        "",
      )
      let b = @zotctl.FulltextUpdate::new(
        @zotctl.ItemKey::parse("ABCDEF23"),
        "",
      )
      let prior = requests.length()
      let failure = expect_failure(() => {
        ignore(text.preview_write_many([a, b], version))
      })
      assert_true(failure.reason is LibraryMismatch)
      assert_true(
        requests[prior:]
        .iter()
        .all(req => req.path != "/api/users/0/items/ABCDEF23/fulltext"),
      )
      second_id = "31"
      let plan = text.preview_write_many([a, b], version)
      let grant = client.authorize("Fixture")
      second_id = "32"
      let blocked = text.write_many(plan, grant)
      assert_true(
        blocked.entries
        .iter()
        .all(row => {
          row.outcome is NotDispatched(f) && f.reason is LibraryMismatch
        }),
      )
      assert_eq(writes, 0)
      let current = text.preview_write_many([a], version)
      assert_true(text.write_many(current, grant).entries[0].outcome is Written)
      assert_eq(writes, 1)
    },
    instance~,
  )
}

///|
async test "Z110 FulltextWriteOperation retains a queryable snapshot across cancellation before and after dispatch" {
  let instance = "fulltext-cancellation-fixture"
  let identity = Some(instance)
  for cancel_after_dispatch in [false, true] {
    let entered = @async.Semaphore(1, initial_value=0)
    let mut writes = 0
    let mut cache_reads = 0
    with_groups(
      (req, conn) => {
        match (req.path, req.meth) {
          ("/api/local/authorize", Post) =>
            fulltext_response(
              conn,
              "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
              identity~,
            )
          (path, Get) if path.has_prefix("/api/groups/7/items?") =>
            fulltext_write_list(conn, "73", instance~)
          ("/api/groups/7/items/ABCD2345", Get) =>
            fulltext_write_detail(conn, "ABCD2345", "group", "7", instance~)
          ("/api/groups/7/items/ABCD2345/fulltext", Get) => {
            cache_reads += 1
            if cache_reads == 2 && !cancel_after_dispatch {
              entered.release()
              @async.sleep(10000)
            }
            fulltext_response(conn, "", status=404, identity~)
          }
          ("/api/groups/7/fulltext", Post) => {
            writes += 1
            ignore(conn.read_all())
            if cancel_after_dispatch {
              fulltext_response(conn, "{", version=Some("74"), identity~)
              conn.flush_partial_data()
              entered.release()
              @async.sleep(10000)
            } else {
              fulltext_response(
                conn,
                "{\"successful\":{\"0\":{\"key\":\"ABCD2345\"}},\"unchanged\":{},\"failed\":{}}",
                version=Some("74"),
                identity~,
              )
            }
          }
          _ => fail("unexpected request")
        }
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        let condition = library.items().list().version
        let text = library.fulltext()
        let update = @zotctl.FulltextUpdate::new(
          @zotctl.ItemKey::parse("ABCD2345"),
          "",
        )
        let op = text.preview_write_many([update], condition).operation()
        let grant = client.authorize("Fixture")
        assert_true(op.report() is None)
        @async.with_timeout(3000, () => {
          @async.with_task_group(group => {
            let task = group.spawn(() => op.submit(grant))
            entered.acquire()
            if cancel_after_dispatch {
              while !(op.report() is Some(report) &&
                    report.entries[0].outcome is Unknown(f) &&
                    f.http_status == Some(200)) {
                @async.sleep(1)
              }
            }
            task.cancel()
            let cancelled = Ok(task.wait()) catch { e => Err(e) }
            assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
          })
        })
        if cancel_after_dispatch {
          guard op.report() is Some(report) else {
            fail("missing dispatched snapshot")
          }
          assert_true(
            report.entries[0].outcome is Unknown(f) &&
            f.http_status == Some(200),
          )
          assert_true(report.entries[0].check is NotChecked)
          let count = requests.length()
          let replay = expect_failure(() => ignore(op.submit(grant)))
          assert_true(replay.reason is InputError)
          assert_eq(requests.length(), count)
        } else {
          assert_true(op.report() is None)
          assert_eq(writes, 0)
          assert_true(op.submit(grant).entries[0].outcome is Written)
        }
        assert_eq(writes, 1)
        assert_eq(cache_reads, if cancel_after_dispatch { 2 } else { 3 })
      },
      instance~,
    )
  }
}

///|
async test "Z109 overlapping fulltext clients discard preflight evidence after an intervening PUT or POST" {
  fulltext_write_interleaving(batch=false)
  fulltext_write_interleaving(batch=true)
}

///|
async fn fulltext_write_interleaving(batch~ : Bool) -> Unit {
  let instance = "fulltext-interleaving-fixture"
  let identity = Some(instance)
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let mut hold = false
  let mut writes = 0
  let mut content = "old"
  let mut reads = 0
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":true}",
            identity~,
          )
        ("/api/users/0/items/ABCD2345", Get) =>
          fulltext_write_detail(conn, "ABCD2345", "user", "31", instance~)
        ("/api/users/0/items/ABCD2345/fulltext", Get) => {
          reads += 1
          let body : Json = { "content": content }
          let version = if writes == 0 { "42" } else { "73" }
          if hold {
            hold = false
            entered.release()
            release.acquire()
          }
          fulltext_response(
            conn,
            body.stringify(),
            version=Some(version),
            identity~,
          )
        }
        ("/api/users/0/items/ABCD2345/fulltext", Put) => {
          let body = @json.parse(conn.text.read_all())
          guard body is { "content": String(value), .. } else {
            fail("missing body")
          }
          content = value
          writes += 1
          fulltext_response(conn, "", status=204, version=Some("73"), identity~)
        }
        (path, Get) if path.has_prefix("/api/users/0/items?") =>
          fulltext_write_list(conn, "72", instance~)
        ("/api/users/0/fulltext", Post) => {
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("72"))
          let body = @json.parse(conn.text.read_all())
          guard body is [{ "content": String(value), "key": "ABCD2345", .. }] else {
            fail("unexpected batch")
          }
          content = value
          writes += 1
          fulltext_response(
            conn,
            "{\"successful\":{\"0\":{\"key\":\"ABCD2345\"}},\"unchanged\":{},\"failed\":{}}",
            version=Some("73"),
            identity~,
          )
        }
        _ => fail("unexpected request")
      }
    },
    (first, _) => {
      let second = @zotctl.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let first_library = first.personal_library()
      let a = first_library.fulltext()
      let b = second.personal_library().fulltext()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let update = @zotctl.FulltextUpdate::new(key, "new")
      let pa = if batch {
        a.preview_write_many([update], first_library.items().list().version)
      } else {
        a.preview_put(update)
      }
      let pb = b.preview_put(@zotctl.FulltextUpdate::new(key, "stale"))
      let ga = first.authorize("Fixture")
      let gb = second.authorize("Fixture")
      hold = true
      @async.with_timeout(3000, () => {
        @async.with_task_group(group => {
          let pending = group.spawn(() => b.put(pb, gb))
          entered.acquire()
          let receipt = if batch { a.write_many(pa, ga) } else { a.put(pa, ga) }
          assert_true(receipt.entries[0].outcome is Written)
          release.release()
          let second = pending.wait()
          assert_true(second.entries[0].outcome is TargetChanged)
        })
      })
      assert_eq(writes, 1)
      assert_eq(content, "new")
      assert_eq(reads, 5)
    },
    server~,
    instance~,
  )
}

///|
async test "Z110 interrupted, server-failed and suspicious receipts never confirm or replay a write" {
  for
    mode in [
      "lost", "truncated", "server-failed", "missing-version", "wrong-instance",
      "duplicate-instance",
    ] {
    with_fulltext_write_batch(
      1,
      (conn, identity) => {
        match mode {
          "lost" => fail("intentional disconnect before headers")
          "truncated" => {
            fulltext_response(conn, "{", version=Some("74"), identity~)
            conn.flush_partial_data()
            fail("intentional disconnect during body")
          }
          "server-failed" =>
            fulltext_response(conn, "PrivateResponse", status=500, identity~)
          "missing-version" =>
            fulltext_response(conn, "PrivateResponse", identity~)
          "wrong-instance" =>
            fulltext_response(
              conn,
              "PrivateResponse",
              identity=Some("other-instance"),
              version=Some("74"),
            )
          _ =>
            fulltext_response(
              conn,
              "PrivateResponse",
              identity=identity.map(id => "\{id},\{id}"),
              version=Some("74"),
            )
        }
      },
      (client, text, plan, requests) => {
        let grant = client.authorize("Fixture")
        let report = text.write_many(plan, grant)
        guard report.entries[0].outcome is Unknown(failure) else {
          fail("unverified write was not Unknown")
        }
        assert_true(report.library_version is None)
        assert_eq(
          failure.http_status,
          match mode {
            "lost" => None
            "server-failed" => Some(500)
            _ => Some(200)
          },
        )
        assert_eq(failure.reason is InstanceChanged, mode == "wrong-instance")
        let suppressed = mode == "wrong-instance" ||
          mode == "duplicate-instance"
        assert_eq(report.entries[0].check is NotChecked, suppressed)
        assert_eq(report.entries[0].check is Differs, !suppressed)
        let receipt_text = "\{Repr(failure)}"
        for
          secret in [
            "PrivateResponse", "PrivateContent", "FixtureFulltextSecret", "other-instance",
          ] {
          assert_true(!receipt_text.contains(secret))
        }
        let used = expect_failure(() => ignore(text.write_many(plan, grant)))
        assert_true(used.reason is AuthRequired)
        assert_eq(
          requests
          .iter()
          .filter(req => req.path == "/api/groups/7/fulltext")
          .count(),
          1,
        )
      },
    )
  }
}

///|
async test "Z110 Fulltext respects an instance service cooldown without replaying or issuing recovery reads" {
  with_fulltext_write_batch(
    1,
    (conn, identity) => {
      conn.send_response(503, "PrivateResponse", extra_headers={
        "Zotero-Server-ID": identity.unwrap(),
        "Retry-After": "60",
      })
    },
    (client, text, plan, requests) => {
      let first_grant = client.authorize("Fixture")
      let second_grant = client.authorize("Fixture")
      let report = text.write_many(plan, first_grant)
      assert_true(
        report.entries[0].outcome is Unknown(f) &&
        f.http_status == Some(503) &&
        f.retry_after_seconds == Some(60N),
      )
      assert_true(report.entries[0].check is Unconfirmed)
      assert_eq(requests.last().unwrap().path, "/api/groups/7/fulltext")
      let count = requests.length()
      let op = plan.operation()
      let failure = expect_failure(() => ignore(op.submit(second_grant)))
      assert_true(
        failure.reason is HttpError &&
        failure.retry_after_seconds is Some(delay) &&
        delay > 30N,
      )
      assert_true(op.report() is None)
      assert_eq(requests.length(), count)
    },
  )
}

///|
async test "Z109 a fulltext all-skip batch ignores changed omitted statistics and leaves its one-use grant available" {
  let instance = "fulltext-all-skip"
  let identity = Some(instance)
  let mut puts = 0
  let mut indexed = 3
  let mut cache_version = "42"
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        (path, Get) if path.has_prefix("/api/users/0/items?") =>
          fulltext_write_list(conn, "73", instance~)
        ("/api/users/0/items/ABCD2345", Get) =>
          fulltext_write_detail(conn, "ABCD2345", "user", "31", instance~)
        ("/api/users/0/items/ABCD2345/fulltext", Get) =>
          fulltext_response(
            conn,
            "{\"content\":\"old\",\"indexedChars\":\{indexed}}",
            version=Some(cache_version),
            identity~,
          )
        ("/api/users/0/items/ABCD2345/fulltext", Put) => {
          puts += 1
          assert_eq(@json.parse(conn.text.read_all()), {
            "content": "old",
            "indexedChars": 2,
          })
          fulltext_response(conn, "", status=204, version=Some("74"), identity~)
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let library = client.personal_library()
      let text = library.fulltext()
      let version = library.items().list().version
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let grant = client.authorize("Fixture")
      let same = @zotctl.FulltextUpdate::new(key, "old")
      let preview = text.preview_write_many([same], version)
      indexed = 4
      cache_version = "43"
      let skip = text.write_many(preview, grant)
      assert_true(
        skip.library_version is None && skip.entries[0].outcome is Skipped,
      )
      assert_eq(puts, 0)
      let stats_only = text.preview_put(
        @zotctl.FulltextUpdate::new(key, "old", indexed_chars=2L),
      )
      assert_true(text.put(stats_only, grant).entries[0].outcome is Written)
      assert_true(
        expect_failure(() => ignore(text.put(stats_only, grant))).reason
        is AuthRequired,
      )
      assert_eq(puts, 1)
      assert_eq(requests.iter().filter(req => req.meth is Post).count(), 1)
    },
    instance~,
  )
}

///|
async test "Z109 Fulltext::write_many retains independent items when preview evidence no longer matches" {
  let instance = "fulltext-independent-items"
  let identity = Some(instance)
  let mut rechecking = false
  let mut writes = 0
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        (path, Get) if path.has_prefix("/api/groups/7/items?") =>
          fulltext_write_list(conn, "73", instance~)
        (path, Get) if path.has_suffix("/fulltext") =>
          if rechecking && path.contains("ABCDEF23") {
            fulltext_response(
              conn,
              "{\"content\":\"externally indexed\"}",
              version=Some("43"),
              identity~,
            )
          } else {
            fulltext_response(conn, "", status=404, identity~)
          }
        (path, Get) if path.has_prefix("/api/groups/7/items/") => {
          let key = path.split("/").last().unwrap().to_owned()
          let id = if rechecking && key == "ABCDEF22" { "8" } else { "7" }
          fulltext_write_detail(conn, key, "group", id, instance~)
        }
        ("/api/groups/7/fulltext", Post) => {
          writes += 1
          assert_eq(@json.parse(conn.text.read_all()), [
            { "key": "ABCDEF24", "content": "new" },
          ])
          fulltext_response(
            conn,
            "{\"successful\":{\"0\":{\"key\":\"ABCDEF24\"}},\"unchanged\":{},\"failed\":{}}",
            version=Some("74"),
            identity~,
          )
        }
        _ => fail("unexpected request")
      }
    },
    (client, _) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      let text = library.fulltext()
      let version = library.items().list().version
      let updates = []
      for i in 0..<3 {
        updates.push(
          @zotctl.FulltextUpdate::new(
            @zotctl.ItemKey::parse(batch_fixture_key(i)),
            "new",
          ),
        )
      }
      let plan = text.preview_write_many(updates, version)
      let grant = client.authorize("Fixture")
      rechecking = true
      let results = text.write_many(plan, grant).entries
      assert_true(
        results[0].outcome is NotDispatched(f) && f.reason is InvalidResponse,
      )
      assert_true(results[1].outcome is TargetChanged)
      assert_true(results[2].outcome is Written)
      assert_eq(writes, 1)
    },
    instance~,
  )
}

///|
async test "Z109 fulltext previews cannot cross clients, libraries or a replaced live instance" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let instance = "fulltext-bound-client"
  let identity = Some(instance)
  let mut replaced = false
  let mut writes = 0
  with_groups(
    (req, conn) => {
      match (req.path, req.meth) {
        ("/api/local/authorize", Post) =>
          fulltext_response(
            conn,
            "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
            identity~,
          )
        ("/api/users/0/items/ABCD2345", Get) =>
          fulltext_write_detail(conn, "ABCD2345", "user", "31", instance~)
        ("/api/users/0/items/ABCD2345/fulltext", Get) => {
          let identity = if replaced { Some("new-instance") } else { identity }
          fulltext_response(conn, "", status=404, identity~)
        }
        ("/api/users/0/items/ABCD2345/fulltext", Put) => {
          writes += 1
          ignore(conn.read_all())
          fulltext_response(conn, "", status=204, version=Some("74"), identity~)
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let text = client.personal_library().fulltext()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = text.preview_put(@zotctl.FulltextUpdate::new(key, "new"))
      let grant = client.authorize("Fixture")
      let count = requests.length()
      let other = @zotctl.Client::new(
          base_url="http://\{server.local_addr()}/api/",
        )
        .personal_library()
        .fulltext()
      assert_true(
        expect_failure(() => ignore(other.put(plan, grant))).reason
        is InstanceChanged,
      )
      let group = client.group_library(@zotctl.GroupId::parse("7")).fulltext()
      assert_true(
        expect_failure(() => ignore(group.put(plan, grant))).reason
        is LibraryMismatch,
      )
      assert_eq(requests.length(), count)
      replaced = true
      let op = plan.operation()
      assert_true(
        expect_failure(() => ignore(op.submit(grant))).reason is InstanceChanged,
      )
      assert_true(op.report() is None)
      assert_eq(writes, 0)
      replaced = false
      assert_true(op.submit(grant).entries[0].outcome is Written)
      assert_eq(writes, 1)
    },
    server~,
    instance~,
  )
}

///|
async test "Z110 fulltext cancellation preserves completed read-only checks in operation snapshots" {
  let second_check = @async.Semaphore(1, initial_value=0)
  let body =
    #|{"successful":{},"unchanged":{},"failed":{}}
  with_fulltext_write_batch(
    3,
    (conn, identity) => {
      fulltext_response(conn, body, version=Some("74"), identity~)
    },
    (client, _, plan, requests) => {
      let op = plan.operation()
      let grant = client.authorize("Fixture")
      @async.with_timeout(3000, () => {
        @async.with_task_group(group => {
          let task = group.spawn(() => op.submit(grant))
          second_check.acquire()
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      guard op.report() is Some(report) else { fail("missing write report") }
      assert_true(report.entries.iter().all(row => row.outcome is Unknown(_)))
      assert_true(report.entries[0].check is Matches)
      assert_true(
        report.entries[1].check is NotChecked &&
        report.entries[2].check is NotChecked,
      )
      assert_eq(
        requests.last().unwrap().path,
        "/api/groups/7/items/ABCDEF23/fulltext",
      )
    },
    recovery=(path, conn, identity) => {
      if path.contains("ABCDEF23") {
        second_check.release()
        @async.sleep(10000)
      }
      fulltext_response(
        conn,
        "{\"content\":\"PrivateContent𝄞\",\"indexedChars\":3}",
        version=Some("74"),
        identity~,
      )
    },
  )
}

///|
async test "Z110 fulltext recovery stops at an observed instance replacement and preserves confirmed positions" {
  let body =
    #|{"successful":{"0":{"key":"ABCDEF22"}},"unchanged":{},"failed":{}}
  let mut checks = 0
  with_fulltext_write_batch(
    3,
    (conn, identity) => {
      fulltext_response(conn, body, version=Some("74"), identity~)
    },
    (client, text, plan, requests) => {
      let receipt = text.write_many(plan, client.authorize("Fixture"))
      assert_true(receipt.entries[0].outcome is Written)
      assert_true(
        receipt.entries[1].outcome is Unknown(_) &&
        receipt.entries[1].check is Unconfirmed,
      )
      assert_true(
        receipt.entries[2].outcome is Unknown(_) &&
        receipt.entries[2].check is NotChecked,
      )
      assert_eq(checks, 1)
      assert_eq(
        requests.last().unwrap().path,
        "/api/groups/7/items/ABCDEF23/fulltext",
      )
    },
    recovery=(_, conn, _) => {
      checks += 1
      fulltext_response(
        conn,
        "",
        status=404,
        identity=Some("replacement-instance"),
      )
    },
  )
}

///|
test "Z105 FulltextUpdate::new accepts only nonnegative JS-safe ordered statistics" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  ignore(
    @zotctl.FulltextUpdate::new(
      key,
      "",
      indexed_chars=0L,
      total_chars=9007199254740991L,
    ),
  )
  for (indexed, total) in [(-1L, 2L), (0L, 9007199254740992L), (3L, 2L)] {
    let result = Ok(
      @zotctl.FulltextUpdate::new(
        key,
        "",
        indexed_chars=indexed,
        total_chars=total,
      ),
    ) catch {
      e => Err(e)
    }
    assert_true(
      result is Err(@zotctl.ClientError(f)) &&
      f.reason is InputError &&
      f.http_status is None,
    )
  }
  for (indexed, total) in [(-1L, 2L), (0L, 9007199254740992L), (3L, 2L)] {
    let result = Ok(
      @zotctl.FulltextUpdate::new(
        key,
        "",
        indexed_pages=indexed,
        total_pages=total,
      ),
    ) catch {
      e => Err(e)
    }
    assert_true(
      result is Err(@zotctl.ClientError(f)) &&
      f.reason is InputError &&
      f.http_status is None,
    )
  }
}
