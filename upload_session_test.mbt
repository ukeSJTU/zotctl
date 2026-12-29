///|
async test "upload rejects a non-bare filename before contacting the service" {
  for filename in ["../outside", "a/b", "CON.txt", ".ZoTeRo-ft-cache", "bad. "] {
    reject_upload_input(filename, 0L, New)
  }
}

///|
async test "upload rejects timestamps not representable by the protocol" {
  for mtime in [-1L, 1L, 9_999_999_999L, 9_007_199_254_740_992L] {
    reject_upload_input("safe.txt", mtime, New)
  }
}

///|
async test "upload rejects malformed replacement hashes locally" {
  for
    hash in [
      "short", "D41D8CD98F00B204E9800998ECF8427E", "x41d8cd98f00b204e9800998ecf8427e",
    ] {
    reject_upload_input("safe.txt", 0L, Replace(hash))
  }
}

///|
async fn reject_upload_input(
  filename : String,
  mtime : Int64,
  condition : @zotctl.UploadCondition,
) -> Unit {
  let mut seen = 0
  with_upload_server(
    (_, conn) => {
      seen += 1
      upload_fixture_root(conn)
    },
    base => {
      let attachments = @zotctl.Client::new(base_url=base)
        .personal_library()
        .attachments()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let result = Ok(attachments.upload(key, b"", filename, mtime, condition)) catch {
        e => Err(e)
      }
      guard result is Err(@zotctl.ClientError(f)) else {
        fail("expected local rejection")
      }
      assert_true(f.reason is InputError)
      assert_eq(f.http_status, None)
    },
  )
  assert_eq(seen, 0)
}

///|
async test "upload prepares only a live storage attachment" {
  for
    (mode, deleted) in [
      ("linked_file", false),
      ("linked_url", false),
      ("imported_file", true),
    ] {
    with_upload_server(
      (req, conn) => {
        assert_true(req.meth is Get)
        if req.path == "/api/" {
          upload_fixture_root(conn)
        } else {
          assert_eq(req.path, "/api/users/0/items/ABCD2345")
          upload_fixture_item(conn, mode~, deleted~)
        }
      },
      base => {
        let attachments = @zotctl.Client::new(base_url=base)
          .personal_library()
          .attachments()
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let result = Ok(attachments.upload(key, b"", "safe.txt", 0L, New)) catch {
          e => Err(e)
        }
        guard result is Err(@zotctl.ClientError(f)) else {
          fail("accepted a non-storage target")
        }
        assert_true(f.reason is InputError)
      },
    )
  }
}

///|
async test "upload exists confirms a single form POST and no file transfer" {
  let posts = []
  let mut calls = 0
  with_upload_server(
    (req, conn) => {
      if req.meth is Get {
        if req.path == "/api/" {
          upload_fixture_root(conn)
        } else {
          upload_fixture_item(conn, mode="imported_file", deleted=false)
        }
      } else {
        assert_true(req.meth is Post)
        posts.push(req.path)
        match req.path {
          "/api/local/authorize" =>
            upload_fixture_grant(conn, "GrantONE", false)
          "/api/users/0/items/ABCD2345/file" => {
            assert_eq(req.headers.get("Zotero-API-Key"), Some("GrantONE"))
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("upload-fixture"),
            )
            assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
            assert_eq(req.headers.get("If-None-Match"), Some("*"))
            assert_eq(req.headers.get("If-Match"), None)
            assert_eq(
              req.headers.get("Content-Type"),
              Some("application/x-www-form-urlencoded"),
            )
            assert_eq(
              conn.read_all(),
              b"md5=900150983cd24fb0d6963f7d28e17f72&filename=%E6%B5%8B%E8%AF%95%20%26%2B.txt&filesize=3&mtime=10000000000",
            )
            upload_fixture_json(conn, "{\"exists\":1}")
          }
          _ => fail("unexpected POST")
        }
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
          "测试 &+.txt",
          10_000_000_000L,
          New,
        )
      let result = session.run(() => {
        calls += 1
        client.authorize("Fixture")
      })
      assert_true(result.status is Exists)
      assert_true(result.phase is ApplicationConfirmed)
      assert_true(session.outcome() is Some({ status: Exists, .. }))
    },
  )
  assert_eq(posts, ["/api/local/authorize", "/api/users/0/items/ABCD2345/file"])
  assert_eq(calls, 1)
}

///|
async test "upload transfers raw bytes with only the temporary URL credential" {
  let writes = []
  let content = b"\xff\x00\x80\r\n"
  let transfer_headers = Ref(None)
  let application_host = Ref(None)
  with_upload_server(
    (req, conn) => {
      match req.path {
        "/api/" => upload_fixture_root(conn)
        "/api/users/0/items/ABCD2345" =>
          upload_fixture_item(conn, mode="imported_file", deleted=false)
        "/api/local/authorize" => upload_fixture_grant(conn, "GrantONE", false)
        "/api/users/0/items/ABCD2345/file" => {
          writes.push("apply")
          application_host.val = req.headers.get("Host")
          ignore(conn.read_all())
          upload_fixture_permit(req, conn)
        }
        path if path == "/api/local/uploads/" + UPLOAD_FIXTURE_KEY => {
          writes.push("transfer")
          assert_true(req.meth is Post)
          assert_eq(
            req.headers.get("Content-Type"),
            Some("application/octet-stream"),
          )
          assert_eq(req.headers.get("Content-Length"), Some("5"))
          transfer_headers.val = Some(req.headers)
          assert_eq(conn.read_all(), content)
          conn.send_response(400, "Fixture", extra_headers={
            "Zotero-Server-ID": "upload-fixture",
          })
          conn.end_response()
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
          content,
          "fixture.bin",
          0L,
          New,
        )
      let result = session.run(() => client.authorize("Fixture"))
      assert_true(result.phase is ApplicationConfirmed)
      assert_true(result.status is Rejected({ http_status: Some(400), .. }))
    },
  )
  assert_eq(writes, ["apply", "transfer"])
  let headers = transfer_headers.val.unwrap()
  assert_eq(headers.get("Accept-Encoding"), Some("gzip,identity"))
  assert_eq(headers.get("User-Agent"), Some("moonbit-http-client/1.1"))
  assert_true(application_host.val is Some(_))
  assert_eq(headers.get("Host"), application_host.val)
  // With both content fields checked at receipt, this covers the entire wire
  // allowlist: there are no stateful or application headers.
  assert_eq(headers.length(), 5)
}

///|
async test "upload registers a new personal or replacement group file using fresh grants" {
  for group in [false, true] {
    let library_path = if group { "groups/7" } else { "users/0" }
    let detail = "/api/\{library_path}/items/ABCD2345"
    let file = detail + "/file"
    let writes = []
    let authorizations = Ref(0)
    let old = "11111111111111111111111111111111"
    with_upload_server(
      (req, conn) => {
        match req.path {
          "/api/" => upload_fixture_root(conn)
          path if path == detail =>
            upload_fixture_item(
              conn,
              mode=if group { "imported_url" } else { "imported_file" },
              deleted=false,
              group~,
            )
          "/api/local/authorize" => {
            authorizations.val += 1
            upload_fixture_grant(conn, "Grant\{authorizations.val}", false)
          }
          path if path == file => {
            assert_true(req.meth is Post)
            assert_eq(
              req.headers.get("Zotero-API-Key"),
              Some("Grant\{authorizations.val}"),
            )
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("upload-fixture"),
            )
            assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
            assert_eq(
              req.headers.get("If-None-Match"),
              if group {
                None
              } else {
                Some("*")
              },
            )
            assert_eq(
              req.headers.get("If-Match"),
              if group {
                Some(old)
              } else {
                None
              },
            )
            assert_eq(
              req.headers.get("Content-Type"),
              Some("application/x-www-form-urlencoded"),
            )
            let body = conn.text.read_all()
            if writes.is_empty() {
              writes.push("apply")
              assert_eq(
                body, "md5=d41d8cd98f00b204e9800998ecf8427e&filename=zero.bin&filesize=0&mtime=0",
              )
              upload_fixture_permit(req, conn)
            } else {
              writes.push("register")
              assert_eq(body, "upload=" + UPLOAD_FIXTURE_KEY)
              upload_fixture_reply(conn, 204, {
                "Zotero-Server-ID": "upload-fixture",
                "Last-Modified-Version": "0",
              })
            }
          }
          path if path == "/api/local/uploads/" + UPLOAD_FIXTURE_KEY => {
            writes.push("transfer")
            assert_eq(req.headers.get("Content-Length"), Some("0"))
            assert_eq(conn.read_all(), b"")
            upload_fixture_reply(conn, 201, {
              "Zotero-Server-ID": "upload-fixture",
            })
          }
          _ => fail("unexpected route")
        }
      },
      base => {
        let client = @zotctl.Client::new(base_url=base)
        let library = if group {
          client.group_library(@zotctl.GroupId::parse("7"))
        } else {
          client.personal_library()
        }
        let session = library
          .attachments()
          .upload(
            @zotctl.ItemKey::parse("ABCD2345"),
            b"",
            "zero.bin",
            0L,
            if group {
              Replace(old)
            } else {
              New
            },
          )
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is RegistrationConfirmed)
        guard result.status is Registered(version) else {
          fail("registration not confirmed")
        }
        assert_eq(version.0, 0L)
      },
    )
    assert_eq(writes, ["apply", "transfer", "register"])
    assert_eq(authorizations.val, 2)
  }
}

///|
async test "upload resumes only registration after the second authorization fails" {
  let mut calls = 0
  let writes = upload_fixture_transaction((client, session) => {
    let grant = () => {
      calls += 1
      if calls == 2 {
        fail("CallbackSecretSentinel")
      }
      client.authorize("Fixture")
    }
    let stopped = session.run(grant)
    assert_true(stopped.phase is Staged)
    assert_true(stopped.status is Stopped({ reason: AuthRequired, .. }))
    assert_true(stopped.can_resume)
    let done = session.continue_registration(grant)
    assert_true(done.status is Registered(_))
    assert_false(done.can_resume)
    let again = Ok(session.continue_registration(grant)) catch { e => Err(e) }
    assert_true(again is Err(@zotctl.ClientError({ reason: InputError, .. })))
  })
  assert_eq(calls, 3)
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload checks a lost registration read-only without claiming attribution" {
  let mut registered = false
  let mut checks = 0
  let writes = upload_fixture_transaction(
    (client, session) => {
      let result = session.run(() => client.authorize("Fixture"))
      guard result.status
        is Unknown(
          { http_status: None, .. },
          Observed(
            version,
            md5_matches=Some(true),
            filename_matches=Some(true),
            disk_mtime=Some(18_000_000_000L),
          ),
        ) else {
        fail("expected unconfirmed registration with safe disk observations")
      }
      assert_eq(version.0, 23L)
      assert_true(result.phase is Staged)
      assert_false(result.can_resume)
    },
    registration=conn => {
      registered = true
      conn.close()
    },
    detail=conn => {
      if registered {
        checks += 1
        upload_fixture_item(
          conn,
          mode="imported_file",
          deleted=false,
          md5="900150983cd24fb0d6963f7d28e17f72",
          filename="SensitiveName.bin",
          mtime=18_000_000_000L,
        )
      } else {
        upload_fixture_item(conn, mode="imported_file", deleted=false)
      }
    },
  )
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
  assert_eq(checks, 1)
}

///|
async test "upload blocks malformed permits and never follows a redirect" {
  for
    variant in [
      "host", "alias", "port", "userinfo", "scheme", "query", "fragment", "escaped",
      "key", "api-key", "prefix", "suffix", "multipart", "mime", "duplicate", "exists-plus-key",
      "fractional-exists", "redirect",
    ] {
    let writes = upload_fixture_transaction(
      (client, session) => {
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is Prepared, msg=variant)
        assert_false(result.can_resume)
        assert_true(
          result.status
          is Unknown({ http_status: Some(200 | 302), .. }, NotChecked),
          msg=variant,
        )
      },
      application=(req, conn) => {
        let host = req.headers.get("Host").unwrap()
        let key = match variant {
          "key" => "bad%key"
          "api-key" => "RepeatedGrant0123456789abcdefXYZ"
          _ => UPLOAD_FIXTURE_KEY
        }
        let path = "/api/local/uploads/" + key
        let good = "http://" + host + path
        let url = match variant {
          "host" =>
            "http://127.0.0.2:" +
            host.split(":").last().unwrap_or("1").to_owned() +
            path
          "alias" =>
            "http://localhost:" +
            host.split(":").last().unwrap_or("1").to_owned() +
            path
          "port" => "http://127.0.0.1:1" + path
          "userinfo" => "http://x@" + host + path
          "scheme" => "https://" + host + path
          "query" => good + "?a=b"
          "fragment" => good + "#fragment"
          "escaped" => good.replace(old="/uploads/", new="/u%70loads/")
          _ => good
        }
        let fields : Map[String, Json] = {
          "url": Json::string(url),
          "uploadKey": Json::string(key),
          "contentType": Json::string(
            if variant == "mime" {
              "text/plain; charset=utf-8"
            } else {
              "text/plain"
            },
          ),
          "prefix": Json::string(if variant == "prefix" { "x" } else { "" }),
          "suffix": Json::string(if variant == "suffix" { "x" } else { "" }),
        }
        match variant {
          "redirect" =>
            upload_fixture_reply(conn, 302, {
              "Zotero-Server-ID": "upload-fixture",
              "Location": good,
            })
          "fractional-exists" => upload_fixture_json(conn, "{\"exists\":1.0}")
          "duplicate" =>
            upload_fixture_json(conn, "{\"exists\":1,\"exists\":1}")
          _ => {
            if variant == "multipart" {
              fields["params"] = Json::object({})
            }
            if variant == "exists-plus-key" {
              fields["exists"] = Json::number(1.0)
            }
            upload_fixture_json(conn, Json::object(fields).stringify())
          }
        }
      },
      grant_key=n => {
        if variant == "api-key" {
          "RepeatedGrant0123456789abcdefXYZ"
        } else {
          "FixtureApiKey\{n}"
        }
      },
    )
    assert_eq(writes, ["authorize", "apply"], msg=variant)
  }
}

///|
async test "upload stops at application after a lost or unverifiable transfer receipt" {
  for
    identity in [
      None,
      Some("upload-fixture,upload-fixture"),
      Some("other-fixture"),
      Some("disconnect"),
    ] {
    let writes = upload_fixture_transaction(
      (client, session) => {
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is ApplicationConfirmed)
        guard result.status is Unknown(f, NotChecked) else {
          fail("unverifiable transfer not reported")
        }
        assert_eq(
          f.http_status,
          if identity == Some("disconnect") {
            None
          } else {
            Some(201)
          },
        )
        assert_false(result.can_resume)
        let again = Ok(session.run(() => client.authorize("Fixture"))) catch {
          e => Err(e)
        }
        assert_true(
          again is Err(@zotctl.ClientError({ reason: InputError, .. })),
        )
      },
      transfer=conn => {
        match identity {
          Some("disconnect") => conn.close()
          Some("upload-fixture,upload-fixture") => {
            conn.enter_passthrough_mode()
            conn.write(
              b"HTTP/1.1 201 Fixture\r\nZotero-Server-ID: upload-fixture\r\nzotero-server-id: upload-fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            conn.close()
          }
          Some(actual) =>
            upload_fixture_reply(conn, 201, { "Zotero-Server-ID": actual })
          None => upload_fixture_reply(conn, 201, {})
        }
      },
    )
    assert_eq(writes, ["authorize", "apply", "transfer"])
  }
}

///|
async test "upload distinguishes file-condition rejection from explicit instance conflict" {
  for
    (code, id) in [
      (400, "upload-fixture"),
      (401, "upload-fixture"),
      (403, "upload-fixture"),
      (404, "upload-fixture"),
      (412, "upload-fixture"),
      (412, "wrong-instance"),
      (428, "upload-fixture"),
    ] {
    let writes = upload_fixture_transaction(
      (client, session) => {
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is Staged)
        guard result.status is Rejected(f) else {
          fail("expected explicit registration rejection")
        }
        assert_eq(f.http_status, Some(code))
        assert_eq(f.reason is InstanceChanged, id != "upload-fixture")
        assert_false(result.can_resume)
      },
      registration=conn => {
        upload_fixture_reply(conn, code, { "Zotero-Server-ID": id })
      },
    )
    assert_eq(writes, [
      "authorize", "apply", "transfer", "authorize", "register",
    ])
  }
}

///|
async test "upload does not confirm suspicious registration responses or accept ambiguous versions" {
  for
    (code, id, version) in [
      (204, "upload-fixture", ""),
      (204, "upload-fixture", "1,1"),
      (204, "upload-fixture", "-1"),
      (204, "upload-fixture", "9223372036854775808"),
      (204, "wrong-instance", "1"),
      (503, "upload-fixture", "1"),
    ] {
    let mut sent = false
    let mut checks = 0
    let writes = upload_fixture_transaction(
      (client, session) => {
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is Staged)
        guard result.status is Unknown(f, _) else {
          fail("expected unconfirmed registration")
        }
        assert_eq(f.http_status, Some(code))
        assert_false(result.can_resume)
      },
      registration=conn => {
        sent = true
        if version == "1,1" {
          conn.enter_passthrough_mode()
          conn.write(
            b"HTTP/1.1 204 Fixture\r\nZotero-Server-ID: upload-fixture\r\nLast-Modified-Version: 1\r\nlast-modified-version: 1\r\nConnection: close\r\n\r\n",
          )
          conn.close()
        } else {
          let headers : @http.Headers = { "Zotero-Server-ID": id }
          if version != "" {
            headers["Last-Modified-Version"] = version
          }
          upload_fixture_reply(conn, code, headers)
        }
      },
      detail=conn => {
        if sent {
          checks += 1
        }
        upload_fixture_item(conn, mode="imported_file", deleted=false)
      },
    )
    assert_eq(checks, if id == "upload-fixture" { 1 } else { 0 })
    assert_eq(writes, [
      "authorize", "apply", "transfer", "authorize", "register",
    ])
  }
}

///|
async test "upload cancellation during registration propagates and does not run a read-only check" {
  let entered = @async.Semaphore(1, initial_value=0)
  let mut dispatched = false
  let mut check_reads = 0
  let writes = upload_fixture_transaction(
    (client, session) => {
      @async.with_timeout(3000, () => {
        @async.with_task_group(group => {
          let task = group.spawn(() => {
            session.run(() => client.authorize("Fixture"))
          })
          entered.acquire()
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
          assert_true(
            session.outcome()
            is Some(
              {
                phase: Staged,
                status: Unknown({ http_status: None, .. }, NotChecked),
                can_resume: false,
              },
            ),
          )
        })
      })
    },
    registration=_ => {
      dispatched = true
      entered.release()
      @async.sleep(10000)
    },
    detail=conn => {
      if dispatched {
        check_reads += 1
      }
      upload_fixture_item(conn, mode="imported_file", deleted=false)
    },
  )
  assert_eq(check_reads, 0)
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload cancellation before dispatch leaves only staged registration available" {
  let entered = @async.Semaphore(1, initial_value=0)
  let mut calls = 0
  let writes = upload_fixture_transaction((client, session) => {
    @async.with_timeout(3000, () => {
      @async.with_task_group(group => {
        let task = group.spawn(() => {
          session.run(() => {
            calls += 1
            if calls == 2 {
              entered.release()
              @async.sleep(10000)
            }
            client.authorize("Fixture")
          })
        })
        entered.acquire()
        task.cancel()
        let cancelled = Ok(task.wait()) catch { e => Err(e) }
        assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        assert_true(
          session.outcome()
          is Some({ phase: Staged, status: Stopped(_), can_resume: true, }),
        )
        assert_true(
          session.continue_registration(() => client.authorize("Fixture")).status
          is Registered(_),
        )
      })
    })
  })
  assert_eq(calls, 2)
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload cannot continue after authorization explicitly detects a replacement instance" {
  let writes = upload_fixture_transaction(
    (client, session) => {
      let result = session.run(() => client.authorize("Fixture"))
      assert_true(result.phase is Staged)
      assert_true(result.status is Stopped({ reason: InstanceChanged, .. }))
      assert_false(result.can_resume)
    },
    grant_instance=n => {
      if n == 2 {
        "replacement-fixture"
      } else {
        "upload-fixture"
      }
    },
  )
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize"])
}

///|
async test "upload rejects concurrent and callback-reentrant use of the same session" {
  let entered = @async.Semaphore(1, initial_value=0)
  let released = @async.Semaphore(1, initial_value=0)
  let mut calls = 0
  let writes = upload_fixture_transaction((client, session) => {
    let acquire = () => client.authorize("Fixture")
    let same_session = session
    @async.with_timeout(3000, () => {
      @async.with_task_group(group => {
        let task = group.spawn(() => {
          session.run(() => {
            calls += 1
            if calls == 1 {
              let reentry = Ok(same_session.run(acquire)) catch { e => Err(e) }
              assert_true(
                reentry is Err(@zotctl.ClientError({ reason: InputError, .. })),
              )
              entered.release()
              released.acquire()
            }
            acquire()
          })
        })
        entered.acquire()
        let concurrent = Ok(same_session.run(acquire)) catch { e => Err(e) }
        assert_true(
          concurrent is Err(@zotctl.ClientError({ reason: InputError, .. })),
        )
        released.release()
        assert_true(task.wait().status is Registered(_))
      })
    })
  })
  assert_eq(calls, 2)
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload requests a second grant even when a remembered grant can be reused" {
  for reusable in [false, true] {
    let mut calls = 0
    let writes = upload_fixture_transaction(
      (client, session) => {
        let grant = client.authorize("Fixture")
        let result = session.run(() => {
          calls += 1
          grant
        })
        if reusable {
          assert_true(result.status is Registered(_))
        } else {
          assert_true(result.phase is Staged)
          assert_true(result.can_resume)
          assert_true(result.status is Stopped({ reason: AuthRequired, .. }))
        }
      },
      reusable~,
    )
    assert_eq(calls, 2)
    assert_eq(
      writes,
      if reusable {
        ["authorize", "apply", "transfer", "register"]
      } else {
        ["authorize", "apply", "transfer"]
      },
    )
  }
}

///|
async test "upload blocks writes when a fresh preflight sees another instance, library, or mode" {
  for after_transfer in [false, true] {
    for changed in ["instance", "library", "mode"] {
      let mut mismatched = false
      let mut callbacks = 0
      let writes = upload_fixture_transaction(
        (client, session) => {
          let outcome = session.run(() => {
            callbacks += 1
            let grant = client.authorize("Fixture")
            if after_transfer && callbacks == 2 {
              mismatched = true
            }
            grant
          })
          guard outcome.status is Stopped(f) else {
            fail("weak target preflight")
          }
          assert_true(
            match changed {
              "instance" => f.reason is InstanceChanged
              "library" => f.reason is LibraryMismatch
              _ => f.reason is InputError
            },
          )
          assert_true(
            if after_transfer {
              outcome.phase is Staged
            } else {
              outcome.phase is ApplicationConfirmed
            },
          )
          assert_false(outcome.can_resume)
        },
        application=(req, conn) => {
          if !after_transfer {
            mismatched = true
          }
          upload_fixture_permit(req, conn)
        },
        root=conn => {
          if mismatched && changed == "instance" {
            conn.send_response(200, "Fixture", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "Zotero-Server-ID": "different-fixture",
            })
            conn.end_response()
          } else {
            upload_fixture_root(conn)
          }
        },
        detail=conn => {
          upload_fixture_item(
            conn,
            mode=if mismatched && changed == "mode" {
              "linked_url"
            } else {
              "imported_file"
            },
            deleted=false,
            user_id=if mismatched && changed == "library" { 1 } else { 0 },
          )
        },
      )
      assert_eq(
        writes,
        if after_transfer {
          ["authorize", "apply", "transfer", "authorize"]
        } else {
          ["authorize", "apply"]
        },
      )
    }
  }
}

///|
async test "upload can continue after a transient pre-registration read failure" {
  let mut unavailable = false
  let mut callbacks = 0
  let writes = upload_fixture_transaction(
    (client, session) => {
      let authorize = () => {
        callbacks += 1
        client.authorize("Fixture")
      }
      let result = session.run(authorize)
      assert_true(result.phase is Staged)
      assert_true(
        result.status
        is Stopped({ reason: HttpError, http_status: Some(500), .. }),
      )
      assert_true(result.can_resume)
      assert_eq(callbacks, 1)
      unavailable = false
      assert_true(
        session.continue_registration(authorize).status is Registered(_),
      )
    },
    transfer=conn => {
      unavailable = true
      upload_fixture_reply(conn, 201, { "Zotero-Server-ID": "upload-fixture" })
    },
    root=conn => {
      if unavailable {
        upload_fixture_reply(conn, 500, { "Zotero-Server-ID": "upload-fixture" })
      } else {
        upload_fixture_root(conn)
      }
    },
  )
  assert_eq(callbacks, 2)
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload diagnostics omit API keys, temporary credentials, and raw failure data" {
  let sentinels = [
    "FixtureApiKey1",
    "FixtureApiKey2",
    UPLOAD_FIXTURE_KEY,
    "SensitiveName.bin",
    "ByteSentinel",
    "BodySentinel",
    "CallbackSentinel",
    "http://127.0.0.1",
  ]
  let detail = sentinels.join(" ")
  let mut calls = 0
  let writes = upload_fixture_transaction(
    (client, session) => {
      let interrupted = session.run(() => {
        calls += 1
        if calls == 2 {
          fail(detail)
        }
        client.authorize("Fixture")
      })
      let unresolved = session.continue_registration(() => {
        client.authorize("Fixture")
      })
      guard interrupted.status is Stopped(first) &&
        unresolved.status is Unknown(second, _) else {
        fail("unexpected diagnostic statuses")
      }
      for failure in [first, second] {
        let message = Repr(failure).to_string()
        for text in sentinels {
          assert_false(message.contains(text))
        }
      }
    },
    registration=conn => {
      conn.send_response(500, "Synthetic refusal", extra_headers={
        "Zotero-Server-ID": "upload-fixture",
      })
      conn.text.write(detail)
      conn.end_response()
    },
  )
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize", "register"])
}

///|
async test "upload never registers with an API grant that equals the temporary key" {
  let writes = upload_fixture_transaction(
    (client, session) => {
      let result = session.run(() => client.authorize("Fixture"))
      assert_true(result.phase is Staged)
      assert_true(result.status is Stopped({ reason: InputError, .. }))
      assert_true(result.can_resume)
      assert_true(
        session.continue_registration(() => client.authorize("Fixture")).status
        is Registered(_),
      )
    },
    grant_key=n => if n == 2 { UPLOAD_FIXTURE_KEY } else { "FixtureApiKey\{n}" },
  )
  assert_eq(writes, [
    "authorize", "apply", "transfer", "authorize", "authorize", "register",
  ])
}

///|
async test "upload refuses a grant from a different loopback service with the same instance ID" {
  let mut foreign_calls = 0
  with_upload_server(
    (req, conn) => {
      if req.meth is Get {
        upload_fixture_root(conn)
      } else {
        assert_eq(req.path, "/api/local/authorize")
        foreign_calls += 1
        upload_fixture_grant(conn, "ForeignFixtureGrant", false)
      }
    },
    base => {
      let foreign = @zotctl.Client::new(base_url=base)
      let grant = foreign.authorize("Fixture")
      let writes = upload_fixture_transaction((_, session) => {
        assert_eq(session.server_id.0, grant.server_id.0)
        let result = session.run(() => grant)
        assert_true(result.phase is Prepared)
        assert_true(result.status is Stopped({ reason: InstanceChanged, .. }))
        assert_false(result.can_resume)
      })
      assert_eq(writes, [])
    },
  )
  assert_eq(foreign_calls, 1)
}

///|
async test "upload rejects a transfer 4xx only when it identifies the bound instance" {
  for
    id in [
      None,
      Some("upload-fixture,upload-fixture"),
      Some("replacement-fixture"),
      Some("upload-fixture"),
    ] {
    let writes = upload_fixture_transaction(
      (client, session) => {
        let result = session.run(() => client.authorize("Fixture"))
        assert_true(result.phase is ApplicationConfirmed)
        assert_false(result.can_resume)
        if id == Some("upload-fixture") {
          assert_true(result.status is Rejected({ http_status: Some(404), .. }))
        } else {
          assert_true(
            result.status is Unknown({ http_status: Some(404), .. }, NotChecked),
          )
        }
      },
      transfer=conn => {
        let headers : @http.Headers = Map([])
        if id is Some(id) {
          headers["Zotero-Server-ID"] = id
        }
        upload_fixture_reply(conn, 404, headers)
      },
    )
    assert_eq(writes, ["authorize", "apply", "transfer"])
  }
}

///|
async test "an unverifiable staged preflight can be rechecked before registration" {
  for
    malformed in [
      "version", "identity", "uncorroborated-missing", "link-mode", "ambiguous-root-retry",
      "uncorroborated-conflict",
    ] {
    let mut corrupt = false
    let writes = upload_fixture_transaction(
      (client, session) => {
        let authorize = () => client.authorize("Fixture")
        let result = session.run(authorize)
        assert_true(result.phase is Staged)
        assert_true(
          result.status is Stopped({ reason: InvalidResponse, .. }),
          msg=malformed,
        )
        assert_true(result.can_resume, msg=malformed)
        corrupt = false
        assert_true(
          session.continue_registration(authorize).status is Registered(_),
        )
      },
      transfer=conn => {
        corrupt = true
        upload_fixture_reply(conn, 201, { "Zotero-Server-ID": "upload-fixture" })
      },
      root=conn => {
        if corrupt && malformed == "ambiguous-root-retry" {
          upload_fixture_reply(conn, 503, {
            "Zotero-Server-ID": "upload-fixture,upload-fixture",
          })
        } else {
          upload_fixture_root(conn)
        }
      },
      detail=conn => {
        if !corrupt {
          upload_fixture_item(conn, mode="imported_file", deleted=false)
        } else {
          match malformed {
            "version" =>
              upload_fixture_reply(conn, 200, {
                "Zotero-Server-ID": "upload-fixture",
              })
            "identity" =>
              upload_fixture_reply(conn, 200, {
                "Zotero-Server-ID": "upload-fixture,upload-fixture",
              })
            "uncorroborated-missing" => upload_fixture_reply(conn, 404, Map([]))
            "uncorroborated-conflict" =>
              upload_fixture_reply(conn, 412, {
                "Zotero-Server-ID": "upload-fixture",
              })
            _ =>
              upload_fixture_item(
                conn,
                mode="imported_file",
                deleted=false,
                omit_mode=true,
              )
          }
        }
      },
    )
    assert_eq(writes, [
      "authorize", "apply", "transfer", "authorize", "register",
    ])
  }
}

///|
async test "a returned grant from a replacement instance on the same service closes staged registration" {
  let mut replaced = false
  let mut calls = 0
  let base = Ref("")
  let writes = upload_fixture_transaction(
    (client, session) => {
      let result = session.run(() => {
        calls += 1
        if calls == 1 {
          client.authorize("Fixture")
        } else {
          // Discover and authorize on a new client, not the bound client.
          replaced = true
          @zotctl.Client::new(base_url=base.val).authorize(
            "Replacement fixture",
          )
        }
      })
      assert_true(result.phase is Staged)
      assert_true(result.status is Stopped({ reason: InstanceChanged, .. }))
      assert_false(result.can_resume)
    },
    root=conn => {
      if replaced {
        conn.send_response(200, "Fixture", extra_headers={
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": "44",
          "Zotero-Server-ID": "replacement-fixture",
        })
        conn.end_response()
      } else {
        upload_fixture_root(conn)
      }
    },
    grant_instance=n => {
      if n == 2 {
        "replacement-fixture"
      } else {
        "upload-fixture"
      }
    },
    on_base=url => base.val = url,
  )
  assert_eq(writes, ["authorize", "apply", "transfer", "authorize"])
}
