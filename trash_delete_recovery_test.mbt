///|
async test "TrashDeleteOperation keeps partial batch unknown with per-input independent readback" {
  let sent = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") if sent.val =>
          conn.send_response(404, "Not found", extra_headers=headers)
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items/EFGH2345") =>
          keyed_record(conn, headers, 7, 16, note, group=true, key="EFGH2345")
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          if sent.val {
            keyed_versions(conn, headers, 20, { "EFGH2345": 16, "KEEP2345": 20 })
          } else {
            keyed_versions(conn, headers, 19, {
              "ABCD2345": 17,
              "EFGH2345": 16,
              "KEEP2345": 18,
            })
          }
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) if !sent.val =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
            delete_fixture_row("EFGH2345", 16, note, group=true),
            delete_fixture_row(
              "KEEP2345",
              18,
              { "itemType": "book", "title": "Kept" },
              group=true,
            ),
          ])
        (Get, "/api/groups/7/items/KEEP2345") if sent.val =>
          keyed_record(
            conn,
            headers,
            7,
            20,
            { "itemType": "book", "title": "Kept" },
            group=true,
            key="KEEP2345",
          )
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, "/api/groups/7/items?itemKey=ABCD2345,EFGH2345") => {
          assert_false(sent.val)
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("19"))
          sent.val = true
          conn.send_response(500, "Interrupted", extra_headers=headers)
          conn.text.write("PRIVATE response body")
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("EFGH2345")
      let op = items.delete_many([a, b, a]).operation()
      let report = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(report.outcome is Unknown(f) && f.http_status == Some(500))
      let rows = report.unknown_entries
      assert_eq(rows.length(), 3)
      assert_eq(rows[0].before.index, 0)
      assert_true(rows[0].check is ItemAbsent)
      assert_true(rows[1].check is ItemPresent(version) && version.0 == 16L)
      assert_true(rows[2].check is ItemAbsent)
      assert_eq(rows[2].before.duplicate_of, Some(0))
      assert_eq(items.get(@zotctl.ItemKey::parse("KEEP2345")).version.0, 20L)
      assert_eq(requests.iter().filter(pair => pair.0 is Delete).count(), 1)
    },
  )
}

///|
async test "TrashDeleteOperation keeps a lost receipt unknown when detail 404 contradicts the later version table" {
  let sent = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") if sent.val =>
          conn.send_response(404, "No detail", extra_headers=headers)
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) if !sent.val =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
          ])
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, "/api/groups/7/items/ABCD2345") => {
          assert_false(sent.val)
          sent.val = true
          conn.close()
          raise KeyedFixtureDisconnected
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .delete(key)
        .operation()
      let result = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(result.outcome is Unknown(_))
      assert_true(result.unknown_entries[0].check is ItemNotVerified)
      assert_eq(requests[requests.length() - 3:].to_owned(), [
        (Delete, "/api/groups/7/items/ABCD2345"),
        (Get, "/api/groups/7/items/ABCD2345"),
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions"),
      ])
    },
  )
}

///|
async test "TrashDeleteOperation cancellation after dispatch preserves unknown without further requests" {
  let entered = @async.Semaphore(1, initial_value=0)
  let settle = @async.Semaphore(1, initial_value=0)
  with_group_trash_delete(
    (conn_req, conn, _) => {
      assert_eq(conn_req.path, "/api/groups/7/items/ABCD2345")
      entered.release()
      settle.acquire()
      conn.close()
      raise KeyedFixtureDisconnected
    },
    (client, items, requests) => {
      let op = items.delete(@zotctl.ItemKey::parse("ABCD2345")).operation()
      @async.with_timeout(3000, () => {
        @async.with_task_group(task_group => {
          let task = task_group.spawn(() => {
            op.submit(accept=AcceptPermanentCascade, authorize=() => {
              client.authorize("Fixture")
            })
          })
          entered.acquire()
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
          settle.release()
        })
      })
      let snapshot = op.report().unwrap()
      assert_true(snapshot.outcome is Unknown(_))
      assert_true(snapshot.unknown_entries[0].check is ItemNotVerified)
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("must not reacquire a grant")
          }),
        )
      })
      assert_true(failure.reason is InputError)
      assert_true(requests.last() is Some((Delete, _)))
      assert_eq(requests.iter().filter(pair => pair.0 is Delete).count(), 1)
    },
  )
}
