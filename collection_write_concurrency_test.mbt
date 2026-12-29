///|
async test "CollectionWriteOperation::submit cancelled during preflight preserves the single-use grant" {
  let entered = @async.Semaphore(1, initial_value=0)
  let mut scans = 0
  let mut writes = 0
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") => {
          scans += 1
          if scans == 2 {
            entered.release()
            @async.sleep(10000)
          }
          send_collection_fixture(conn, [])
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          writes += 1
          ignore(conn.read_all())
          let created = collection_row("AAAA2345", "Papers", version=11)
          send_collection_write_receipt(conn, {
            "successful": { "0": created },
            "success": { "0": "AAAA2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected preflight cancellation request")
      }
    },
    (client, _) => {
      let op = client
        .personal_library()
        .collections()
        .preview_create("Papers")
        .operation()
      let grant = client.authorize("fixture")
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let running = tasks.spawn(() => op.submit(grant~))
          entered.acquire()
          running.cancel()
          let cancelled = Ok(running.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      assert_true(op.report() is None)
      assert_eq(writes, 0)
      assert_true(op.submit(grant~).entries[0].outcome is CollectionSaved(_, _))
      assert_eq(writes, 1)
    },
  )
}

///|
async test "CollectionWriteOperation::submit cancelled while reading the write receipt retains a queryable unknown" {
  let entered = @async.Semaphore(1, initial_value=0)
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") =>
          send_collection_fixture(conn, [])
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          ignore(conn.read_all())
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Last-Modified-Version": "11",
          })
          conn.text.write("{")
          conn.flush_partial_data()
          entered.release()
          @async.sleep(10000)
        }
        _ => fail("unexpected dispatched cancellation request")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .collections()
        .preview_create("Papers")
        .operation()
      let grant = client.authorize("fixture")
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let running = tasks.spawn(() => op.submit(grant~))
          entered.acquire()
          while !(op.report() is Some(report) &&
                report.entries[0].outcome is Unknown(f) &&
                f.http_status == Some(200)) {
            @async.sleep(1)
          }
          running.cancel()
          let cancelled = Ok(running.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      guard op.report() is Some(report) else {
        fail("missing cancellation snapshot")
      }
      assert_true(
        report.entries[0].outcome is Unknown(f) && f.http_status == Some(200),
      )
      assert_true(report.entries[0].check is NoCollectionCheck)
      let total = requests.length()
      let replay = expect_failure(() => ignore(op.submit(grant~)))
      assert_true(replay.reason is InputError)
      assert_eq(requests.length(), total)
    },
  )
}

///|
async test "CollectionWriteOperation releases the gate for preflight and repeats it after concurrent authorization" {
  check_collection_revision_preflight(regressed_receipt=false)
}

///|
async test "CollectionWriteOperation remembers the anchored version observed before a revision retry" {
  check_collection_revision_preflight(regressed_receipt=true)
}

///|
async fn check_collection_revision_preflight(regressed_receipt~ : Bool) -> Unit {
  let route = if regressed_receipt {
    "/api/groups/7/collections"
  } else {
    "/api/users/0/collections"
  }
  let reading = @async.Semaphore(1, initial_value=0)
  let allow_read = @async.Semaphore(1, initial_value=0)
  let authorizing = @async.Semaphore(1, initial_value=0)
  let allow_auth = @async.Semaphore(1, initial_value=0)
  let mut auth_requests = 0
  let mut scans = 0
  let mut auth_done = false
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, path) if path == route + "?start=0&limit=100" => {
          scans += 1
          let early_round = scans == 2
          if early_round {
            reading.release()
            allow_read.acquire()
          }
          send_collection_fixture(
            conn,
            [],
            version=if early_round && regressed_receipt { "12" } else { "10" },
          )
        }
        (Post, "/api/local/authorize") => {
          auth_requests += 1
          if auth_requests == 2 {
            authorizing.release()
            allow_auth.acquire()
            auth_done = true
          }
          send_collection_write_grant(conn)
        }
        (Post, path) if path == route => {
          assert_true(auth_done && scans >= 3)
          ignore(conn.read_all())
          let created = if regressed_receipt {
            collection_row("AAAA2345", "Papers", kind="group", id=7, version=11)
          } else {
            collection_row("AAAA2345", "Papers", version=11)
          }
          send_collection_write_receipt(conn, {
            "successful": { "0": created },
            "success": { "0": "AAAA2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected concurrent request")
      }
    },
    (client, _) => {
      let library = if regressed_receipt {
        client.group_library(@zotctl.GroupId::parse("7"))
      } else {
        client.personal_library()
      }
      let op = library.collections().preview_create("Papers").operation()
      let grant = client.authorize("initial fixture grant")
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let submission = tasks.spawn(() => op.submit(grant~))
          reading.acquire()
          let prompt = tasks.spawn(() => {
            client.authorize("concurrent fixture grant")
          })
          authorizing.acquire()
          allow_read.release()
          allow_auth.release()
          ignore(prompt.wait())
          let report = submission.wait()
          if regressed_receipt {
            assert_true(
              report.entries[0].outcome is Unknown(f) &&
              f.reason is InvalidResponse,
            )
          } else {
            assert_true(report.entries[0].outcome is CollectionSaved(_, _))
          }
        })
      })
    },
  )
}

///|
async test "CollectionWriteOperation honors a shared Retry-After without replay or recovery GET" {
  let mut attempted = false
  with_groups(
    (req, conn) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") => {
          assert_false(attempted)
          send_collection_fixture(conn, [])
        }
        (Post, "/api/local/authorize") => send_collection_write_grant(conn)
        (Post, "/api/users/0/collections") => {
          assert_false(attempted)
          attempted = true
          ignore(conn.read_all())
          conn.send_response(503, "busy", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Retry-After": "60",
          })
        }
        _ => fail("unexpected cooldown request")
      }
    },
    (client, requests) => {
      let collections = client.personal_library().collections()
      let op = collections.preview_create("Papers").operation()
      let next = collections.preview_create("Other").operation()
      let grant = client.authorize("fixture")
      let next_grant = client.authorize("fixture")
      let report = op.submit(grant~)
      assert_true(
        report.entries[0].outcome is Unknown(f) &&
        f.http_status == Some(503) &&
        f.retry_after_seconds == Some(60N),
      )
      assert_true(
        report.entries[0].check is CollectionCandidates(keys, false) &&
        keys.is_empty(),
      )
      let previous = requests.length()
      let f = expect_failure(() => ignore(next.submit(grant=next_grant)))
      assert_true(
        f.reason is HttpError &&
        f.retry_after_seconds is Some(delay) &&
        delay > 30N,
      )
      assert_true(next.report() is None)
      assert_eq(requests.length(), previous)
    },
  )
}
