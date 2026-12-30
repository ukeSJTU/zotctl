///|
async test "Tag update classifies a headerless first-batch 401 as a known refusal" {
  let refused = Ref(false)
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") => {
          assert_false(refused.val)
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":[]}}",
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          ignore(conn.read_all())
          refused.val = true
          conn.send_response(401, "Private sentinel")
          conn.end_response()
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let op = tags.add_items("reading", [tag_test_key()]).operation()
      let result = Ok(
        op.submit(authorize=() => client.authorize("Synthetic grant")),
      ) catch {
        e => Err(e)
      }
      assert_true(
        result
        is Err(
          @zotctl.ClientError(
            { reason: AuthRequired, http_status: Some(401), .. },
          ),
        ),
      )
      let report = op.report()
      assert_true(refused.val)
      assert_false(report.has_batch_results)
      assert_true(
        report.entries[0].outcome is Rejected({ reason: AuthRequired, .. }),
      )
      assert_true(report.entries[0].check is NotChecked)
    },
  )
}

///|
async test "Tag receipt account contradictions stop the operation without erasing confirmed siblings" {
  check_tag_receipt_identity(false)
}

///|
async test "A disputed ordinal cannot mask a tag receipt library contradiction" {
  check_tag_receipt_identity(true)
}

///|
async fn check_tag_receipt_identity(disputed : Bool) -> Unit {
  let posts = Ref(0)
  let checks = Ref(0)
  fn row(key : String, version : Int32, id : Int32, tags : String) -> String {
    "{\"key\":\"\{key}\",\"version\":\{version},\"library\":{\"type\":\"group\",\"id\":\{id}},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":\{tags}}}"
  }
  with_tag_write_service(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345" | "/api/groups/7/items/NATE2346") => {
          if posts.val > 0 {
            checks.val += 1
          }
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn,
            headers,
            row(req.path[20:].to_owned(), 7, 7, "[]"),
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          posts.val += 1
          ignore(conn.read_all())
          let tags = "[{\"tag\":\"reading\"}]"
          let a = row("NATE2345", 8, 7, tags)
          let b = row("NATE2346", 8, 8, tags)
          let extra = if disputed { ",\"01\":\"NATE2346\"" } else { "" }
          headers["Last-Modified-Version"] = "8"
          tag_test_reply(
            conn,
            headers,
            "{\"successful\":{\"0\":\{a},\"1\":\{b}},\"success\":{\"0\":\"NATE2345\",\"1\":\"NATE2346\"\{extra}},\"failed\":{},\"unchanged\":{}}",
          )
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .add_items("reading", [
          tag_test_key(),
          @zotctl.ItemKey::parse("NATE2346"),
        ])
        .operation()
      let result = Ok(
        op.submit(authorize=() => client.authorize("Synthetic grant")),
      ) catch {
        e => Err(e)
      }
      assert_true(
        result
        is Err(
          @zotctl.ClientError(
            { reason: LibraryMismatch, http_status: Some(200), .. },
          ),
        ),
      )
      let report = op.report()
      assert_true(report.entries[0].outcome is Updated(_))
      assert_true(
        report.entries[1].outcome is Unknown({ reason: LibraryMismatch, .. }),
      )
      assert_eq(checks.val, 0)
      assert_eq(posts.val, 1)
    },
  )
}

///|
async test "Disputed or type-drifting tag receipts stay unknown after same-library readback matches" {
  for disputed in [true, false] {
    let posts = Ref(0)
    let checks = Ref(0)
    let manual = "[{\"tag\":\"reading\"}]"
    fn row(v : Int32, tags : String) -> String {
      "{\"key\":\"NATE2345\",\"version\":\{v},\"library\":{\"type\":\"user\",\"id\":47},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":\{tags}}}"
    }
    with_tag_write_service(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/47/items/NATE2345") => {
            assert_eq(req.headers.get("Zotero-API-Key"), None)
            let version = if posts.val == 0 {
              7
            } else {
              checks.val += 1
              8
            }
            headers["Last-Modified-Version"] = version.to_string()
            tag_test_reply(
              conn,
              headers,
              row(version, if version == 7 { "[]" } else { manual }),
            )
          }
          (Post, "/api/local/authorize") => {
            ignore(conn.read_all())
            tag_test_reply(
              conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
            )
          }
          (Post, "/api/users/47/items") => {
            ignore(conn.read_all())
            posts.val += 1
            let saved = row(
              8,
              if disputed {
                manual
              } else {
                "[{\"tag\":\"reading\",\"type\":1}]"
              },
            )
            let extra = if disputed { ",\"01\":\"NATE2345\"" } else { "" }
            headers["Last-Modified-Version"] = "8"
            tag_test_reply(
              conn,
              headers,
              "{\"success\":{\"0\":\"NATE2345\"\{extra}},\"successful\":{\"0\":\{saved}},\"failed\":{},\"unchanged\":{}}",
            )
          }
          _ => fail("unexpected route")
        }
      },
      client => {
        let plan = client
          .personal_library()
          .tags()
          .add_items("reading", [tag_test_key()], personal_user_id=47L)
        let report = plan
          .operation()
          .submit(authorize=() => client.authorize("Synthetic grant"))
        assert_true(
          report.entries[0].outcome
          is Unknown({ reason: InvalidResponse, http_status: Some(200), .. }),
        )
        assert_true(
          report.entries[0].check is Current(v, true, true) && v.0 == 8L,
        )
        assert_eq(posts.val, 1)
        assert_eq(checks.val, 1)
      },
    )
  }
}

///|
async test "Cancelled tag POST preserves unknown evidence and does not issue another request" {
  let entered = @async.Semaphore(1, initial_value=0)
  let dispatched = Ref(false)
  with_tag_write_service(
    (req, conn, headers) => {
      assert_false(dispatched.val)
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\",\"tags\":[]}}",
          )
        }
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          tag_test_reply(
            conn, headers, "{\"key\":\"SyntheticGrant\",\"remember\":false}",
          )
        }
        (Post, "/api/groups/7/items") => {
          ignore(conn.read_all())
          dispatched.val = true
          conn.send_response(200, "Open receipt", extra_headers=headers)
          conn.flush_partial_data()
          entered.release()
          @async.sleep(10000)
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .add_items("reading", [tag_test_key()])
        .operation()
      @async.with_task_group(tasks => {
        let pending = tasks.spawn(() => {
          op.submit(authorize=() => client.authorize("Synthetic grant"))
        })
        entered.acquire()
        pending.cancel()
        let result = Ok(pending.wait()) catch { e => Err(e) }
        assert_true(result is Err(@async.WaitedTaskAlreadyCancelled))
      })
      let report = op.report()
      assert_true(report.dispatched)
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(report.entries[0].check is NotChecked)
      let again = Ok(op.submit()) catch { e => Err(e) }
      assert_true(again is Err(@zotctl.ClientError({ reason: InputError, .. })))
    },
  )
}
