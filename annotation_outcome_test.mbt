///|
async test "AnnotationPreview::submit never confirms contradictory annotation success receipts" {
  let good = annotation_test_row()
  for
    reply in [
      annotation_receipt(good.replace_all(old="Two\\nlines", new="Different")),
      annotation_receipt(
        good.replace_all(old="9007199254740993", new="9007199254740992"),
      ),
      annotation_receipt(good.replace_all(old="FILE2345", new="WRNG2345")),
      annotation_receipt(good.replace_all(old="highlight", new="underline")),
      annotation_receipt(
        good.replace_all(
          old=" {\\\"pageIndex\\\":0} ",
          new="{\\\"pageIndex\\\":0}",
        ),
      ),
      annotation_receipt(
        good.replace_all(old="\"version\":4", new="\"version\":0"),
      ),
      annotation_receipt(good, key="DIFF2345"),
      annotation_receipt(good).replace_all(old="\"0\":", new="\"1\":"),
      annotation_receipt(good).replace_all(
        old="\"failed\":{}",
        new="\"failed\":{\"0\":{\"key\":\"\",\"code\":400,\"message\":\"overlap\"}}",
      ),
      annotation_receipt(good).replace_all(
        old="\"0\":\"MARK2345\"",
        new="\"0\":\"MARK2345\",\"0\":\"MARK2345\"",
      ),
      annotation_failed_receipt(404),
      annotation_failed_receipt(404, key="").replace_all(old="404", new="404.0"),
      annotation_failed_receipt(404, key="").replace_all(
        old="\"sensitive fixture message\"",
        new="null",
      ),
      "{\"successful\":{},\"success\":{},\"unchanged\":{\"0\":\"MARK2345\"},\"failed\":{}}",
    ] {
    with_annotation_submission(
      (_, conn) => {
        ignore(conn.read_all())
        access_reply(conn, reply, version="4")
      },
      (client, annotations, requests) => {
        let preview = annotations.preview_create(annotation_draft())
        let grant = client.authorize("Synthetic reader")
        guard preview.submit(grant) is Unknown(info) else {
          fail("contradictory receipt accepted")
        }
        assert_true(info.failure.reason is InvalidResponse)
        assert_eq(info.failure.http_status, Some(200))
        assert_true(info.item_code is None)
        guard info.check is Candidates(keys) else {
          fail("absent scan evidence")
        }
        assert_true(keys.is_empty())
        assert_eq(annotation_post_count(requests), 1)
      },
      scan=(_, conn) => access_reply(conn, "[]", version="4", total="0"),
    )
  }
}

///|
async test "AnnotationPreview::submit rejects explicitly read-only groups without guessing permission" {
  with_annotation_submission(
    (req, conn) => {
      assert_eq(req.path, "/api/groups/7/items")
      ignore(conn.read_all())
      conn.send_response(403, "Fixture", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
      })
      conn.text.write("Private permission message")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      let failure = expect_failure(() => ignore(preview.submit(grant)))
      assert_true(failure.reason is ReadOnly)
      assert_eq(failure.http_status, Some(403))
      assert_true(preview.outcome() is Some(Rejected(_)))
      assert_eq(annotation_post_count(requests), 1)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/groups/7/items/FILE2345", "/api/local/authorize", "/api/",
        "/api/groups/7/items/FILE2345", "/api/groups/7/items",
      ])
    },
    group_library=true,
  )
}

///|
async test "AnnotationPreview::submit keeps a duplicate create token Unknown without replay" {
  with_annotation_submission(
    (req, conn) => {
      assert_true(req.headers.get("Zotero-Write-Token") is Some(_))
      ignore(conn.read_all())
      conn.send_response(412, "Fixture", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
      })
      conn.text.write("Write token already used")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("duplicate token guessed a result")
      }
      assert_eq(info.failure.http_status, Some(412))
      assert_true(info.check is Candidates(_))
      let count = requests.length()
      let failure = expect_failure(() => ignore(preview.submit(grant)))
      assert_true(failure.reason is InputError)
      assert_eq(requests.length(), count)
      assert_eq(annotation_post_count(requests), 1)
    },
    scan=(_, conn) => access_reply(conn, "[]", version="4", total="0"),
  )
}

///|
async test "AnnotationPreview::submit stops on a foreign receipt instance without recovery" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(
        conn,
        annotation_receipt(annotation_test_row()),
        version="4",
        instance="foreign-instance",
      )
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("wrong receipt instance accepted")
      }
      assert_true(
        info.failure.reason is InstanceChanged && info.check is NotChecked,
      )
      assert_eq(info.failure.http_status, Some(200))
      assert_eq(requests.length(), 6)
      assert_eq(annotation_post_count(requests), 1)
    },
  )
}

///|
async fn annotation_wait_cancelled(
  task : @async.Task[@zotctl.AnnotationWriteOutcome],
) -> Unit {
  try task.wait() catch {
    @async.WaitedTaskAlreadyCancelled => ()
    e => raise e
  } noraise {
    _ => fail("cancelled annotation submit returned normally")
  }
}

///|
async test "AnnotationPreview::submit cancelled before dispatch neither writes nor consumes the grant" {
  let checking = @async.Semaphore(1, initial_value=0)
  let blocked = @async.Semaphore(1, initial_value=0)
  let reads = Ref(0)
  with_annotation_server(
    (req, conn) => {
      match req.path {
        "/api/local/authorize" => annotation_fixture_grant(req, conn)
        "/api/users/0/items/FILE2345" => {
          reads.val += 1
          if reads.val == 2 {
            checking.release()
            blocked.acquire()
          }
          access_reply(conn, annotation_parent_row(), version="3")
        }
        "/api/users/0/items" if req.meth is Post => {
          ignore(conn.read_all())
          access_reply(
            conn,
            annotation_receipt(annotation_test_row()),
            version="4",
          )
        }
        _ => fail("unexpected pre-dispatch fixture request")
      }
    },
    (client, requests) => {
      let preview = client
        .personal_library()
        .annotations()
        .preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      @async.with_task_group() <| tasks => {
        let task = tasks.spawn(allow_failure=true, () => preview.submit(grant))
        @async.with_timeout(1000, () => checking.acquire())
        task.cancel()
        annotation_wait_cancelled(task)
      }
      assert_true(preview.outcome() is None)
      assert_eq(requests.length(), 5)
      assert_eq(annotation_post_count(requests), 0)
      assert_true(preview.submit(grant) is Created(_, _))
      assert_eq(annotation_post_count(requests), 1)
    },
  )
}

///|
async test "AnnotationPreview::submit cancelled after dispatch preserves known HTTP status and does not recheck" {
  let partial = @async.Semaphore(1, initial_value=0)
  let blocked = @async.Semaphore(1, initial_value=0)
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      conn.send_response(200, "Fixture", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Last-Modified-Version": "4",
      })
      conn.text.write("{")
      conn.flush_partial_data()
      partial.release()
      blocked.acquire()
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      @async.with_task_group() <| tasks => {
        let task = tasks.spawn(allow_failure=true, () => preview.submit(grant))
        @async.with_timeout(1000, () => {
          partial.acquire()
          for ;; {
            if preview.outcome() is Some(Unknown(info)) &&
              info.failure.http_status == Some(200) {
              break
            }
            @async.pause()
          }
        })
        task.cancel()
        annotation_wait_cancelled(task)
      }
      guard preview.outcome() is Some(Unknown(info)) else {
        fail("missing cancel evidence")
      }
      assert_true(info.failure.reason is Connection && info.check is NotChecked)
      assert_eq(info.failure.http_status, Some(200))
      assert_eq(info.parent.0, "FILE2345")
      assert_true(info.key is None && info.version is None)
      assert_eq(requests.length(), 6)
      assert_eq(annotation_post_count(requests), 1)
      let next = annotations.preview_create(annotation_draft())
      let count = requests.length()
      let failure = expect_failure(() => ignore(next.submit(grant)))
      assert_true(failure.reason is AuthRequired)
      assert_eq(requests.length(), count)
    },
  )
}

///|
async test "AnnotationPreview::submit rechecks a lost update response by key without replay" {
  let saved = Ref(false)
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      saved.val = true
      // The loopback server aborts this connection without an HTTP response.
      fail("fixture drops response")
    },
    (client, annotations, requests) => {
      let key = annotation_key(value="MARK2345")
      let preview = annotations.preview_update(
        key,
        @zotctl.AnnotationEdit::new(comment="New text"),
      )
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) &&
        info.check is Current(version, false, true) else {
        fail("missing post-loss update observation")
      }
      assert_eq(version.0, 5L)
      assert_eq(info.key.map(k => k.0), Some(key.0))
      assert_eq(info.version.map(v => v.0), Some(4L))
      assert_true(
        info.failure.reason is Connection && info.failure.http_status is None,
      )
      assert_eq(annotation_post_count(requests), 1)
    },
    read_annotation=conn => {
      if saved.val {
        let row = annotation_test_row(version="5").replace_all(
          old="Two\\nlines",
          new="New text",
        )
        access_reply(conn, row, version="5")
      } else {
        access_reply(conn, annotation_test_row(), version="4")
      }
    },
  )
}

///|
async test "AnnotationPreview uses exact trimmed text instead of NFC equivalence for receipt and recovery" {
  let after_nfc = annotation_test_row().replace_all(
    old=" Two\\nlines ",
    new="é",
  )
  with_annotation_submission(
    (_, conn) => {
      let body = @json.parse(@utf8.decode(conn.read_all()))
      guard body is [{ "annotationComment": String(value), .. }] else {
        fail("no proposed text")
      }
      assert_eq(value, "e\u0301")
      access_reply(conn, annotation_receipt(after_nfc), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(
        @zotctl.AnnotationDraft::new(
          annotation_key(),
          Highlight,
          position=" {\"pageIndex\":0} ",
          sort_index="00001|000002|00003",
          color="#ffd400",
          selected_text="Selected",
          author_name="Display",
          comment=" e\u0301 ",
        ),
      )
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) &&
        info.check is Candidates(keys) else {
        fail("NFC difference was falsely confirmed")
      }
      assert_true(info.failure.reason is InvalidResponse && keys.is_empty())
      assert_eq(annotation_post_count(requests), 1)
    },
    scan=(_, conn) => {
      access_reply(conn, "[\{after_nfc}]", version="4", total="1")
    },
  )
}

///|
async test "AnnotationPreview::submit serializes distinct create tokens for the same instance" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let tokens = []
  with_annotation_submission(
    (req, conn) => {
      guard req.headers.get("Zotero-Write-Token") is Some(token) else {
        fail("create missing token")
      }
      ignore(conn.read_all())
      tokens.push(token)
      if tokens.length() == 1 {
        entered.release()
        release.acquire()
      }
      access_reply(conn, annotation_receipt(annotation_test_row()), version="4")
    },
    (client, annotations, requests) => {
      let first = annotations.preview_create(annotation_draft())
      let second = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      let other_grant = client.authorize("Synthetic reader")
      @async.with_task_group() <| tasks => {
        let one = tasks.spawn(() => first.submit(grant))
        @async.with_timeout(1000, () => entered.acquire())
        let requests_pending = requests.length()
        let two = tasks.spawn(() => second.submit(other_grant))
        @async.pause()
        assert_eq(requests.length(), requests_pending)
        assert_eq(annotation_post_count(requests), 1)
        release.release()
        assert_true(one.wait() is Created(_, _))
        assert_true(two.wait() is Created(_, _))
      }
      assert_eq(annotation_post_count(requests), 2)
      assert_true(tokens is [first, second] && first != second)
    },
  )
}

///|
async test "AnnotationPreview::submit honors the service cooldown without replay or a second dispatch" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      conn.send_response(429, "Fixture", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Retry-After": "120",
      })
    },
    (client, annotations, requests) => {
      let first = annotations.preview_create(annotation_draft())
      let second = annotations.preview_create(annotation_draft())
      let first_grant = client.authorize("Synthetic reader")
      let second_grant = client.authorize("Synthetic reader")
      let refusal = expect_failure(() => ignore(first.submit(first_grant)))
      assert_eq(refusal.http_status, Some(429))
      assert_true(first.outcome() is Some(Rejected(_)))
      let count = requests.length()
      let cooldown = expect_failure(() => ignore(second.submit(second_grant)))
      assert_true(
        cooldown.reason is HttpError && cooldown.retry_after_seconds is Some(_),
      )
      assert_true(second.outcome() is None)
      assert_eq(requests.length(), count)
      assert_eq(annotation_post_count(requests), 1)
    },
  )
}

///|
async test "AnnotationPreview::submit rejects authorization from another service even if instance IDs match" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(conn, annotation_receipt(annotation_test_row()), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      with_groups(
        (req, conn) => {
          assert_eq(req.path, "/api/local/authorize")
          annotation_fixture_grant(req, conn)
        },
        (other, other_requests) => {
          let wrong = other.authorize("Synthetic reader")
          let count = requests.length()
          let failure = expect_failure(() => ignore(preview.submit(wrong)))
          assert_true(failure.reason is InstanceChanged)
          assert_true(preview.outcome() is None)
          assert_eq(requests.length(), count)
          assert_eq(other_requests.length(), 2)
        },
      )
      assert_true(
        preview.submit(client.authorize("Synthetic reader")) is Created(_, _),
      )
      assert_eq(annotation_post_count(requests), 1)
    },
  )
}

///|
async test "AnnotationPreview::submit does not report completed recovery from malformed records for its parent" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(conn, annotation_failed_receipt(400, key=""), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("an ambiguous write was confirmed")
      }
      assert_true(info.check is NotChecked)
      assert_eq(info.failure.http_status, Some(200))
      assert_eq(annotation_post_count(requests), 1)
    },
    scan=(_, conn) => {
      let row = annotation_test_row().replace_all(
        old=" {\\\"pageIndex\\\":0} ",
        new="{}",
      )
      access_reply(conn, "[\{row}]", version="4", total="1")
    },
  )
}

///|
async test "AnnotationPreview::submit stops a stale update at its pre-read version without POST" {
  let reads = Ref(0)
  with_annotation_submission(
    (_, _) => fail("unexpected POST on version conflict"),
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        @zotctl.AnnotationEdit::new(comment="New text"),
      )
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant)
        is VersionConflict(Current(version, true, false)) else {
        fail("missing stale version outcome")
      }
      assert_eq(version.0, 5L)
      assert_eq(preview.version.map(v => v.0), Some(4L))
      assert_eq(annotation_post_count(requests), 0)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/MARK2345", "/api/users/0/items/FILE2345", "/api/local/authorize",
        "/api/", "/api/users/0/items/MARK2345",
      ])
    },
    read_annotation=conn => {
      reads.val += 1
      let version = if reads.val == 1 { "4" } else { "5" }
      access_reply(conn, annotation_test_row(version~), version~)
    },
  )
}

///|
async test "AnnotationPreview::submit never confirms an update receipt that changes the key or reuses the original version" {
  for (key, version) in [("MARK2345", "4"), ("DIFF2345", "5")] {
    with_annotation_submission(
      (_, conn) => {
        ignore(conn.read_all())
        let row = annotation_test_row(key~, version~).replace_all(
          old="Two\\nlines",
          new="New text",
        )
        access_reply(conn, annotation_receipt(row, key~), version~)
      },
      (client, annotations, requests) => {
        let preview = annotations.preview_update(
          annotation_key(value="MARK2345"),
          @zotctl.AnnotationEdit::new(comment="New text"),
        )
        let grant = client.authorize("Synthetic reader")
        guard preview.submit(grant) is Unknown(info) &&
          info.check is Current(version, true, false) else {
          fail("wrong update receipt was accepted")
        }
        assert_eq(version.0, 4L)
        assert_true(info.failure.reason is InvalidResponse)
        assert_eq(annotation_post_count(requests), 1)
      },
    )
  }
}

///|
async test "AnnotationPreview::submit checks a lost group creation only in the selected group without declaring success" {
  let base = "/api/groups/7/items"
  let saved = Ref(false)
  with_annotation_submission(
    (req, conn) => {
      assert_eq(req.path, base)
      assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_EXPECTED_CREATE)
      saved.val = true
      fail("fixture drops response")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) &&
        info.check is Candidates(keys) else {
        fail("lost creation was not recovered as evidence")
      }
      assert_true(
        info.failure.reason is Connection && info.failure.http_status is None,
      )
      assert_true(info.library is Group(id) && id.0 == 7L)
      assert_eq(keys.iter().map(key => key.0).to_array(), ["MARK2345"])
      assert_true(
        requests.iter().all(req => !req.path.has_prefix("/api/users/0/")),
      )
      assert_eq(annotation_post_count(requests), 1)
    },
    scan=(req, conn) => {
      assert_true(saved.val)
      assert_eq(
        req.path,
        base +
        "?start=0&limit=100&sort=dateModified&direction=desc&itemType=annotation",
      )
      let row = annotation_test_row(library="{\"type\":\"group\",\"id\":7}")
      access_reply(conn, "[\{row}]", version="4", total="1")
    },
    group_library=true,
  )
}

///|
async test "AnnotationPreview::submit redacts credential, token, response message and annotation text from failure evidence" {
  let write_token = Ref("")
  with_annotation_submission(
    (req, conn) => {
      write_token.val = req.headers.get("Zotero-Write-Token").unwrap_or("")
      ignore(conn.read_all())
      access_reply(conn, annotation_failed_receipt(400, key=""), version="4")
    },
    (client, annotations, _) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("wrong failure result")
      }
      assert_false(write_token.val.is_empty())
      let diagnostic = @debug.to_string(info.failure)
      for
        marker in [
          "FixtureGrant",
          write_token.val,
          "sensitive fixture message",
          "Two",
          "Selected",
          "Display",
        ] {
        assert_false(diagnostic.contains(marker))
      }
      assert_true(info.check is Candidates(_))
    },
    scan=(_, conn) => access_reply(conn, "[]", version="4", total="0"),
  )
}

///|
const ANNOTATION_MOVE_ONLY = "[{\"key\":\"MARK2345\",\"version\":4,\"annotationPosition\":\"{\\\"pageIndex\\\":1}\"}]"

///|
fn annotation_move() -> @zotctl.AnnotationEdit raise @zotctl.ClientError {
  @zotctl.AnnotationEdit::new(
    position="{\"pageIndex\":1}",
    sort_index="00001|000002|00003",
  )
}

///|
fn annotation_moved_to_wrong_index() -> String {
  annotation_test_row(version="5")
  .replace_all(old=" {\\\"pageIndex\\\":0} ", new="{\\\"pageIndex\\\":1}")
  .replace_all(old="00001|000002|00003", new="00001|000002|00004")
}

///|
async test "AnnotationPreview::submit checks an explicitly unchanged sort index in the update receipt without posting it" {
  with_annotation_submission(
    (_, conn) => {
      assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_MOVE_ONLY)
      access_reply(
        conn,
        annotation_receipt(annotation_moved_to_wrong_index()),
        version="5",
      )
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        annotation_move(),
      )
      assert_eq(preview.fields.iter().to_array(), ["annotationPosition"])
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("receipt with a different intended sort index was confirmed")
      }
      assert_true(info.failure.reason is InvalidResponse)
      assert_eq(info.failure.http_status, Some(200))
      assert_eq(annotation_post_count(requests), 1)
    },
  )
}

///|
async test "AnnotationPreview::submit checks an explicitly unchanged sort index when recovering a lost update receipt" {
  let saved = Ref(false)
  with_annotation_submission(
    (_, conn) => {
      assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_MOVE_ONLY)
      saved.val = true
      fail("fixture drops response")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        annotation_move(),
      )
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("response loss must remain Unknown")
      }
      assert_true(saved.val && info.failure.reason is Connection)
      guard info.check is Current(version, false, false) else {
        fail("current record with a different intended sort index matched")
      }
      assert_eq(version.0, 5L)
      assert_eq(annotation_post_count(requests), 1)
    },
    read_annotation=conn => {
      if saved.val {
        access_reply(conn, annotation_moved_to_wrong_index(), version="5")
      } else {
        access_reply(conn, annotation_test_row(), version="4")
      }
    },
  )
}

///|
async test "AnnotationPreview::submit read-checks a create item 412 in the selected group without replay" {
  let base = "/api/groups/7/items"
  with_annotation_submission(
    (req, conn) => {
      assert_eq(req.path, base)
      assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_EXPECTED_CREATE)
      access_reply(conn, annotation_failed_receipt(412, key=""), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is VersionConflict(Candidates(keys)) else {
        fail("create conflict did not check the selected library")
      }
      assert_eq(keys.iter().map(key => key.0).to_array(), ["MARK2345"])
      assert_eq(requests.map(req => req.path), [
        "/api/",
        base + "/FILE2345",
        "/api/local/authorize",
        "/api/",
        base + "/FILE2345",
        base,
        "/api/",
        base +
        "?start=0&limit=100&sort=dateModified&direction=desc&itemType=annotation",
      ])
      assert_eq(annotation_post_count(requests), 1)
      assert_true(preview.outcome() is Some(VersionConflict(Candidates(_))))
    },
    scan=(req, conn) => {
      assert_true(req.meth is Get)
      assert_true(req.headers.get("Zotero-API-Key") is None)
      assert_true(req.headers.get("Zotero-Write-Token") is None)
      let row = annotation_test_row(library="{\"type\":\"group\",\"id\":7}")
      access_reply(conn, "[\{row}]", version="4", total="1")
    },
    group_library=true,
  )
}
