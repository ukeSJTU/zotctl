///|
async test "CollectionDeleteOperation preserves every group batch input after a lost receipt, without attributing partial effects" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let child = collection_row(
    "BBBB2345",
    "Child",
    parent="AAAA2345",
    kind="group",
    id=7,
  )
  let other = collection_row("CCCC2345", "Other", kind="group", id=7)
  let dispatched = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          if dispatched.val {
            send_delete_page(conn, fixture_id, [other], version="11")
          } else {
            send_delete_page(conn, fixture_id, [root, child, other])
          }
        (
          Get,
          "/api/groups/7/collections/AAAA2345"
          | "/api/groups/7/collections/BBBB2345",
        ) if dispatched.val =>
          conn.send_response(404, "Gone", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (Get, "/api/groups/7/collections/BBBB2345") =>
          send_delete_detail(conn, fixture_id, child)
        (Get, "/api/groups/7/collections/CCCC2345") =>
          send_delete_detail(conn, fixture_id, other)
        (Get, path) if path.contains("/items?") && !dispatched.val =>
          send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections?collectionKey=AAAA2345,CCCC2345") => {
          assert_false(dispatched.val)
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("10"))
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(conn.read_all(), b"")
          dispatched.val = true
          conn.close()
        }
        _ => fail("unexpected batch operation request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete_many([
          Name("Child"),
          Name("Root"),
          Name("Other"),
          Path(["Root", "Child"]),
        ])
      let op = plan.operation()
      let receipt = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(receipt.outcome is Unknown(_))
      assert_eq(
        receipt.unknown_entries.iter().map(row => row.index).to_array(),
        [0, 1, 2, 3],
      )
      assert_eq(
        receipt.unknown_entries
        .iter()
        .map(row => row.before.version.0)
        .to_array(),
        [8L, 8L, 8L, 8L],
      )
      assert_true(receipt.unknown_entries[0].check is CollectionAbsent)
      assert_eq(receipt.unknown_entries[0].before.root.0, "AAAA2345")
      assert_true(receipt.unknown_entries[1].check is CollectionAbsent)
      assert_true(receipt.unknown_entries[2].check is CollectionPresent(_))
      assert_true(receipt.unknown_entries[3].check is CollectionAbsent)
      assert_eq(receipt.unknown_entries[3].before.duplicate_of, Some(0))
      assert_true(
        op.report().unwrap().unknown_entries[0].check is CollectionAbsent,
      )
      let retry = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("requested replay authorization")
          }),
        )
      })
      assert_true(retry.reason is InputError)
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    },
  )
}

///|
async test "CollectionDeleteOperation verifies a lost personal deletion's 404 with an empty list only on the original route and instance" {
  let root = collection_row("AAAA2345", "Root")
  for
    (list_status, instance, absent) in [
      (200, "matching-instance", true),
      (200, "other-instance", false),
      (200, "", false),
      (400, "matching-instance", false),
    ] {
    let sent = Ref(false)
    with_collection_delete_fixture(
      (req, conn, fixture_id) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/collections?start=0&limit=100") if !sent.val =>
            send_delete_page(conn, fixture_id, [root])
          (Get, "/api/users/47/collections?start=0&limit=100") if !sent.val =>
            send_delete_page(conn, fixture_id, [root])
          (Get, "/api/users/47/collections?start=0&limit=100") => {
            let headers : @http.Headers = {
              "Last-Modified-Version": "11",
              "Total-Results": "0",
            }
            if !instance.is_empty() {
              headers["Zotero-Server-ID"] = if instance == "matching-instance" {
                fixture_id
              } else {
                instance
              }
            }
            conn.send_response(list_status, "Fixture", extra_headers=headers)
            conn.text.write("[]")
          }
          (Get, "/api/users/47/collections/AAAA2345") if sent.val =>
            conn.send_response(404, "Missing", extra_headers={
              "Zotero-Server-ID": fixture_id,
            })
          (Get, "/api/users/47/collections/AAAA2345") =>
            send_delete_detail(conn, fixture_id, root)
          (
            Get,
            "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
          ) if !sent.val => send_delete_page(conn, fixture_id, [])
          (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
          (Delete, "/api/users/47/collections/AAAA2345") => {
            assert_false(sent.val)
            sent.val = true
            conn.close()
          }
          _ => fail("unexpected request or account fallback: \{req.path}")
        }
      },
      (client, _, _) => {
        let op = client
          .personal_library()
          .collections()
          .delete(Name("Root"))
          .operation()
        let result = op.submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
        assert_true(result.outcome is Unknown(_))
        let check = result.unknown_entries[0].check
        if absent {
          assert_true(check is CollectionAbsent)
        } else {
          assert_true(check is NotVerified)
        }
      },
    )
  }
}

///|
async test "CollectionDeleteOperation cancellation during recovery retains earlier read-only evidence" {
  let first = collection_row("AAAA2345", "First", kind="group", id=7)
  let second = collection_row("BBBB2345", "Second", kind="group", id=7)
  let entered = @async.Semaphore(1, initial_value=0)
  let sent = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") if !sent.val =>
          send_delete_page(conn, fixture_id, [first, second])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, first)
        (Get, "/api/groups/7/collections/BBBB2345") => {
          if sent.val {
            entered.release()
            @async.sleep(10000)
          }
          send_delete_detail(conn, fixture_id, second)
        }
        (Get, path) if path.contains("/items?") && !sent.val =>
          send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections?collectionKey=AAAA2345,BBBB2345") => {
          sent.val = true
          conn.close()
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete_many([Name("First"), Name("Second")])
        .operation()
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let task = tasks.spawn(() => {
            op.submit(accept=AcceptPermanentCascade, authorize=() => {
              client.authorize("Fixture")
            })
          })
          entered.acquire()
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      let snapshot = op.report().unwrap()
      assert_true(snapshot.outcome is Unknown(_))
      assert_true(snapshot.unknown_entries[0].check is CollectionPresent(_))
      assert_true(snapshot.unknown_entries[1].check is NotVerified)
    },
  )
}

///|
async test "CollectionDeleteOperation cannot use a list predating a later recovered 404 as evidence of absence" {
  let first = collection_row("AAAA2345", "First", kind="group", id=7)
  let second = collection_row("BBBB2345", "Second", kind="group", id=7)
  let dispatched = Ref(false)
  let second_checked = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") if second_checked.val =>
          conn.send_response(404, "Library no longer available", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        (Get, "/api/groups/7/collections?start=0&limit=100") if dispatched.val =>
          send_delete_page(conn, fixture_id, [], version="11")
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [first, second])
        (
          Get,
          "/api/groups/7/collections/AAAA2345"
          | "/api/groups/7/collections/BBBB2345",
        ) if dispatched.val => {
          if req.path.has_suffix("BBBB2345") {
            second_checked.val = true
          }
          conn.send_response(404, "Not found", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        }
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, first)
        (Get, "/api/groups/7/collections/BBBB2345") =>
          send_delete_detail(conn, fixture_id, second)
        (Get, path) if path.contains("/items?") && !dispatched.val =>
          send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections?collectionKey=AAAA2345,BBBB2345") => {
          dispatched.val = true
          conn.close()
        }
        _ => fail("unexpected recovery request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete_many([Name("First"), Name("Second")])
        .operation()
      let receipt = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(receipt.outcome is Unknown(_))
      assert_true(receipt.unknown_entries[0].check is CollectionAbsent)
      assert_true(receipt.unknown_entries[1].check is NotVerified)
      assert_eq(
        requests.last().unwrap().path,
        "/api/groups/7/collections?start=0&limit=100",
      )
    },
  )
}
