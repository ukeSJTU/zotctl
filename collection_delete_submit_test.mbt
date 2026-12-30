///|
async test "CollectionDeleteOperation::submit deletes one personal collection on its fixed route without deleting its item" {
  let root = collection_row("AAAA2345", "Erase")
  let other = collection_row("BBBB2345", "Keep")
  let before = collection_member("ITEM2345", {
    "itemType": "book",
    "collections": ["AAAA2345", "BBBB2345"],
  })
  let after = collection_member("ITEM2345", {
    "itemType": "book",
    "collections": ["BBBB2345"],
  })
  let erased = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") if !erased.val =>
          send_delete_page(conn, fixture_id, [root, other])
        (Get, "/api/users/47/collections?start=0&limit=100") if !erased.val =>
          send_delete_page(conn, fixture_id, [root, other])
        (Get, "/api/users/47/collections/AAAA2345") if !erased.val =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) if !erased.val => send_delete_page(conn, fixture_id, [before])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/users/47/collections/AAAA2345") => {
          assert_false(erased.val)
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(fixture_id))
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("FixtureCollectionGrant123"),
          )
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("8"))
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(conn.read_all(), b"")
          erased.val = true
          conn.send_response(204, "No Content", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "11",
          })
        }
        (Get, "/api/users/0/collections/AAAA2345") if erased.val =>
          conn.send_response(404, "Absent", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        (Get, "/api/users/0/collections/BBBB2345") if erased.val =>
          send_delete_detail(conn, fixture_id, other)
        (Get, "/api/users/0/items/ITEM2345") if erased.val =>
          send_delete_detail(conn, fixture_id, after, version="9")
        _ => fail("unexpected operation request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let lib = client.personal_library()
      let plan = lib.collections().delete(Name("Erase"))
      let op = plan.operation()
      let result = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        assert_true(
          requests
          .iter()
          .any(req => req.path == "/api/users/47/collections?start=0&limit=100"),
        )
        client.authorize("Fixture")
      })
      assert_true(result.outcome is CollectionDeleted)
      assert_eq(result.library_version.map(v => v.0), Some(11L))
      assert_true(result.incomplete && op.report() is Some(_))
      assert_true(
        expect_failure(() => {
          ignore(
            lib.collections().get(@zotctl.CollectionKey::parse("AAAA2345")),
          )
        }).reason
        is NotFound,
      )
      assert_eq(
        lib.collections().get(@zotctl.CollectionKey::parse("BBBB2345")).name,
        "Keep",
      )
      let item = lib.items().get(@zotctl.ItemKey::parse("ITEM2345"))
      assert_true(
        item.raw is { "data": { "collections": ["BBBB2345"], .. }, .. },
      )
    },
  )
}

///|
async test "CollectionDeleteOperation does not put a credential from a replacement selector into a revalidation URL" {
  let original = collection_row("AAAA2345", "Root", kind="group", id=7)
  let replacement = collection_row("SAFE2345", "Root", kind="group", id=7)
  let authorized = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(
            conn,
            fixture_id,
            if authorized.val {
              [replacement]
            } else {
              [original]
            },
          )
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, original)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Get, path) if path.contains("SAFE2345") =>
          conn.send_response(403, "Unexpected credential collision")
        (Post, "/api/local/authorize") => {
          authorized.val = true
          ignore(conn.read_all())
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
          conn.text.write("{\"key\":\"SAFE2345\",\"remember\":false}")
        }
        _ => fail("unexpected operation request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
      let failure = expect_failure(() => {
        ignore(
          plan
          .operation()
          .submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          }),
        )
      })
      assert_false(requests.iter().any(req => req.path.contains("SAFE2345")))
      assert_true(failure.reason is VersionConflict)
    },
  )
}

///|
async test "CollectionDeleteOperation treats anonymous personal identity as preview-only before obtaining authorization" {
  let root = collection_row("AAAA2345", "Anonymous", id=0)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_delete_page(conn, fixture_id, [root])
        "/api/users/0/collections/AAAA2345" =>
          send_delete_detail(conn, fixture_id, root)
        "/api/users/0/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1" =>
          send_delete_page(conn, fixture_id, [])
        _ => fail("unexpected anonymous selection request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client
        .personal_library()
        .collections()
        .delete(Name("Anonymous"))
      assert_eq(plan.personal_user_id, Some(0L))
      let before = requests.length()
      let op = plan.operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("anonymous selection requested a grant")
          }),
        )
      })
      assert_true(failure.reason is LibraryMismatch)
      assert_eq(requests.length(), before)
      assert_true(op.report() is None)
    },
  )
}

///|
async test "CollectionDeleteOperation reports personal account drift during authorization without falling back" {
  let root = collection_row("AAAA2345", "Root")
  let switched = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") if !switched.val =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/users/47/collections?start=0&limit=100") =>
          if switched.val {
            conn.send_response(400, "PrivateAccountDetail", extra_headers={
              "Zotero-Server-ID": fixture_id,
            })
          } else {
            send_delete_page(conn, fixture_id, [root])
          }
        (Get, "/api/users/47/collections/AAAA2345") if !switched.val =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) if !switched.val => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => {
          switched.val = true
          send_delete_grant(conn, fixture_id)
        }
        _ => fail("revalidation fell back or dispatched: \{req.path}")
      }
    },
    (client, requests, _) => {
      let plan = client.personal_library().collections().delete(Name("Root"))
      let op = plan.operation()
      let f = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          }),
        )
      })
      assert_true(f.reason is VersionConflict)
      assert_eq(f.http_status, Some(400))
      assert_true(op.report() is None)
      assert_eq(
        requests
        .iter()
        .filter(req => req.path.contains("/api/users/0/"))
        .count(),
        1,
      )
    },
  )
}

///|
async test "CollectionDeleteOperation confirms only an identity-matching 204 with one nondecreasing version and empty framing" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  for
    (status, label, headers, confirmed, can_check) in [
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nContent-Length: 00\r\n",
        true, false,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 9\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nLast-Modified-Version: 10\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nContent-Length: 1\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nContent-Length: nope\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nContent-Length: 0\r\nContent-Length: 0\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nTransfer-Encoding: chunked\r\n",
        false, true,
      ),
      (
        204, "No Content", "Zotero-Server-ID: matching-instance\r\nZotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\n",
        false, false,
      ),
      (
        204, "No Content", "Zotero-Server-ID: other-instance\r\nLast-Modified-Version: 10\r\n",
        false, false,
      ),
      (
        200, "Unexpected OK", "Zotero-Server-ID: matching-instance\r\nLast-Modified-Version: 10\r\nContent-Length: 0\r\n",
        false, true,
      ),
    ] {
    let sent = Ref(false)
    with_collection_delete_fixture(
      (req, conn, fixture_id) => {
        if req.meth is Delete {
          assert_false(sent.val)
          sent.val = true
          ignore(conn.read_all())
          conn.enter_passthrough_mode()
          conn.text.write(
            "HTTP/1.1 \{status} \{label}\r\n\{headers.replace(old="matching-instance", new=fixture_id)}Connection: close\r\n\r\n",
          )
          conn.flush_partial_data()
          conn.close()
        } else {
          if sent.val {
            assert_true(can_check)
          }
          match (req.meth, req.path) {
            (Get, "/api/groups/7/collections?start=0&limit=100") =>
              send_delete_page(conn, fixture_id, [root])
            (Get, "/api/groups/7/collections/AAAA2345") =>
              send_delete_detail(conn, fixture_id, root)
            (
              Get,
              "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
            ) => send_delete_page(conn, fixture_id, [])
            (Post, "/api/local/authorize") =>
              send_delete_grant(conn, fixture_id)
            _ => fail("unexpected request: \{req.path}")
          }
        }
      },
      (client, _, _) => {
        let plan = client
          .group_library(@zotctl.GroupId::parse("7"))
          .collections()
          .delete(Name("Root"))
        let receipt = plan
          .operation()
          .submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          })
        assert_true(sent.val)
        if confirmed {
          assert_true(receipt.outcome is CollectionDeleted)
        } else {
          assert_true(receipt.outcome is Unknown(_))
          if can_check {
            assert_true(
              receipt.unknown_entries[0].check is CollectionPresent(_),
            )
          } else {
            assert_true(receipt.unknown_entries[0].check is NotVerified)
          }
        }
      },
    )
  }
}

///|
async test "CollectionDeleteOperation cancellation before dispatch does not spend a single-use grant" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let entered = @async.Semaphore(1, initial_value=0)
  let hold = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") => {
          if hold.val {
            hold.val = false
            entered.release()
            @async.sleep(10000)
          }
          send_delete_page(conn, fixture_id, [root])
        }
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "11",
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
        .operation()
      let grant = client.authorize("Fixture")
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let task = tasks.spawn(() => {
            op.submit(accept=AcceptPermanentCascade, authorize=() => {
              hold.val = true
              grant
            })
          })
          entered.acquire()
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      assert_true(op.report() is None)
      assert_false(requests.iter().any(req => req.meth is Delete))
      assert_true(
        op.submit(accept=AcceptPermanentCascade, authorize=() => grant).outcome
        is CollectionDeleted,
      )
    },
  )
}

///|
async test "CollectionDeleteOperation cancellation after dispatch keeps Unknown without any recovery or replay" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let entered = @async.Semaphore(1, initial_value=0)
  let sent = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      assert_false(sent.val)
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections/AAAA2345") => {
          sent.val = true
          entered.release()
          @async.sleep(10000)
          conn.send_response(204, "Done")
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, fixture_id) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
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
      assert_true(snapshot.unknown_entries[0].check is NotVerified)
      assert_eq(snapshot.server_id.0, fixture_id)
      assert_true(snapshot.library is Group(group) && group.0 == 7L)
      assert_eq(snapshot.before_library_version.0, 10L)
      assert_false(snapshot.batch)
      let no_replay = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("requested a new grant")
          }),
        )
      })
      assert_true(no_replay.reason is InputError)
      assert_true(requests.last().unwrap().meth is Delete)
    },
  )
}

///|
async test "CollectionDeleteOperation treats definite refusals as rejected without reauthorization or recovery" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  for
    (status, include_instance) in [
      (401, false),
      (403, true),
      (404, true),
      (412, true),
      (428, true),
    ] {
    let sent = Ref(false)
    with_collection_delete_fixture(
      (req, conn, fixture_id) => {
        assert_false(sent.val)
        match (req.meth, req.path) {
          (Get, "/api/groups/7/collections?start=0&limit=100") =>
            send_delete_page(conn, fixture_id, [root])
          (Get, "/api/groups/7/collections/AAAA2345") =>
            send_delete_detail(conn, fixture_id, root)
          (
            Get,
            "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
          ) => send_delete_page(conn, fixture_id, [])
          (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
          (Delete, "/api/groups/7/collections/AAAA2345") => {
            sent.val = true
            let headers : @http.Headers = Map([])
            if include_instance {
              headers["Zotero-Server-ID"] = fixture_id
            }
            conn.send_response(
              status,
              "PrivateFixtureReason",
              extra_headers=headers,
            )
            conn.text.write("PrivateFixtureBody")
          }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client
          .group_library(@zotctl.GroupId::parse("7"))
          .collections()
          .delete(Name("Root"))
          .operation()
        let result = op.submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
        guard result.outcome is CollectionDeleteRejected(f) else {
          fail("definite refusal treated as uncertain")
        }
        assert_true(
          match (status, f.reason) {
            (401, AuthRequired)
            | (403, ReadOnly)
            | (404, NotFound)
            | (412 | 428, VersionConflict) => true
            _ => false
          },
        )
        assert_eq(f.http_status, Some(status))
        assert_eq(result.unknown_entries.length(), 0)
        assert_eq(requests.iter().filter(req => req.meth is Post).count(), 1)
      },
    )
  }
}

///|
async test "CollectionDeleteOperation keeps the numeric personal route if account changes after the final GET" {
  let root = collection_row("AAAA2345", "Root")
  let lists = Ref(0)
  let gate_members = Ref(false)
  let switched = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/collections?start=0&limit=100") if lists.val == 0 =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/users/47/collections?start=0&limit=100") if !switched.val => {
          lists.val += 1
          send_delete_page(conn, fixture_id, [root])
        }
        (Get, "/api/users/47/collections/AAAA2345") if !switched.val => {
          if gate_members.val {
            switched.val = true
          }
          send_delete_detail(conn, fixture_id, root)
        }
        (
          Get,
          "/api/users/47/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) if !switched.val => {
          if lists.val == 3 {
            gate_members.val = true
          }
          send_delete_page(conn, fixture_id, [])
        }
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/users/47/collections/AAAA2345") => {
          assert_true(switched.val)
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("8"))
          conn.send_response(400, "Different account", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
        }
        _ => fail("route was refreshed or replayed: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .personal_library()
        .collections()
        .delete(Name("Root"))
        .operation()
      let report = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      }) catch {
        @zotctl.ClientError(f) =>
          fail(
            @debug.to_string(f) +
            "; routes=" +
            @debug.to_string(requests.map(req => req.path)),
          )
        e => raise e
      }
      assert_true(
        report.outcome is CollectionDeleteRejected(f) &&
        f.reason is VersionConflict,
      )
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    },
  )
}

///|
async test "CollectionDeleteOperation accepts a client URL whose loopback port has a leading zero" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/groups/7/collections/AAAA2345") =>
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "11",
          })
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
        .operation()
      let outcome = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(outcome.outcome is CollectionDeleted)
    },
    padded_port=true,
  )
}

///|
async test "CollectionDeleteOperation refuses a grant that would appear as the reported original library version" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let entered = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root], version="90735281")
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [], version="90735281")
        (Post, "/api/local/authorize") => {
          ignore(conn.read_all())
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
          conn.text.write("{\"key\":\"90735281\",\"remember\":false}")
        }
        (Delete, "/api/groups/7/collections/AAAA2345") => {
          entered.val = true
          conn.close()
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
        .operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          }),
        )
      })
      assert_true(failure.reason is InputError)
      assert_false(entered.val)
      assert_true(op.report() is None)
    },
  )
}

///|
async test "CollectionDeleteOperation stops when direct memberships change during authorization without a library version bump" {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let direct = collection_member(
    "ITEM2345",
    { "itemType": "book", "collections": ["AAAA2345"] },
    kind="group",
    id=7,
  )
  let changed = Ref(false)
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) =>
          send_delete_page(
            conn,
            fixture_id,
            if changed.val {
              []
            } else {
              [direct]
            },
          )
        (Post, "/api/local/authorize") => {
          changed.val = true
          send_delete_grant(conn, fixture_id)
        }
        _ => fail("dispatched despite changed memberships: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
        .operation()
      let f = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          }),
        )
      })
      assert_true(f.reason is VersionConflict)
      assert_true(op.report() is None)
      assert_false(requests.iter().any(req => req.meth is Delete))
    },
  )
}

///|
async test "Collections::delete_many sends exactly the ordered top-level keys for a personal batch" {
  let parent = collection_row("AAAA2345", "Parent")
  let child = collection_row("BBBB2345", "Child", parent="AAAA2345")
  let other = collection_row("CCCC2345", "Other")
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (
          Get,
          "/api/users/0/collections?start=0&limit=100"
          | "/api/users/47/collections?start=0&limit=100",
        ) => send_delete_page(conn, fixture_id, [parent, child, other])
        (Get, "/api/users/47/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, parent)
        (Get, "/api/users/47/collections/BBBB2345") =>
          send_delete_detail(conn, fixture_id, child)
        (Get, "/api/users/47/collections/CCCC2345") =>
          send_delete_detail(conn, fixture_id, other)
        (Get, route) if route.contains("/items?") =>
          send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => send_delete_grant(conn, fixture_id)
        (Delete, "/api/users/47/collections?collectionKey=CCCC2345,AAAA2345") => {
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("10"))
          assert_eq(conn.read_all(), b"")
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Last-Modified-Version": "12",
          })
        }
        _ => fail("unexpected request or child dispatch: \{req.path}")
      }
    },
    (client, requests, _) => {
      let report = client
        .personal_library()
        .collections()
        .delete_many([Name("Child"), Name("Other"), Name("Parent")])
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(report.outcome is CollectionBatchCompleted)
      assert_eq(report.personal_user_id, Some(47L))
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    },
  )
}

///|
async test "CollectionDeleteOperation hides a matching Retry-After on post-authorization revalidation failures without disabling cooldown" {
  with_delete_retry_after_fixture(false, (client, op, authorize, requests) => {
    let failure = expect_failure(() => {
      ignore(op.submit(accept=AcceptPermanentCascade, authorize~))
    })
    assert_true(failure.reason is HttpError)
    assert_eq(failure.http_status, Some(429))
    assert_true(failure.retry_after_seconds is None)
    assert_false(requests.iter().any(req => req.meth is Delete))
    assert_delete_cooldown_still_applies(client, requests)
  })
}

///|
async fn with_delete_retry_after_fixture(
  on_delete : Bool,
  run : async (
    @zotctl.Client,
    @zotctl.CollectionDeleteOperation,
    async () -> @zotctl.Authorization,
    Array[@http.RequestHeader],
  ) -> Unit,
) -> Unit {
  let root = collection_row("AAAA2345", "Root", kind="group", id=7)
  let authorized = Ref(false)
  let numeric_grant = "90735281"
  with_collection_delete_fixture(
    (req, conn, fixture_id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/collections?start=0&limit=100") if !on_delete &&
          authorized.val =>
          conn.send_response(429, "Slow down", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Retry-After": numeric_grant,
          })
        (Get, "/api/groups/7/collections?start=0&limit=100") =>
          send_delete_page(conn, fixture_id, [root])
        (Get, "/api/groups/7/collections/AAAA2345") =>
          send_delete_detail(conn, fixture_id, root)
        (
          Get,
          "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
        ) => send_delete_page(conn, fixture_id, [])
        (Post, "/api/local/authorize") => {
          authorized.val = true
          ignore(conn.read_all())
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": fixture_id,
          })
          conn.text.write("{\"key\":\"\{numeric_grant}\",\"remember\":false}")
        }
        (Delete, "/api/groups/7/collections/AAAA2345") if on_delete =>
          conn.send_response(429, "Slow down", extra_headers={
            "Zotero-Server-ID": fixture_id,
            "Retry-After": numeric_grant,
          })
        _ => fail("unexpected cooldown request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
        .delete(Name("Root"))
        .operation()
      run(client, op, () => client.authorize("Fixture"), requests)
    },
  )
}

///|
async fn assert_delete_cooldown_still_applies(
  client : @zotctl.Client,
  requests : Array[@http.RequestHeader],
) -> Unit {
  let sent = requests.length()
  let failure = expect_failure(() => ignore(client.server_info()))
  assert_true(
    failure.reason is HttpError && failure.retry_after_seconds is None,
  )
  assert_eq(requests.length(), sent)
}

///|
async test "CollectionDeleteOperation hides a matching Retry-After from a DELETE refusal without disabling cooldown" {
  with_delete_retry_after_fixture(true, (client, op, authorize, requests) => {
    let receipt = op.submit(accept=AcceptPermanentCascade, authorize~)
    guard receipt.outcome is CollectionDeleteRejected(failure) else {
      fail("expected definite rejection")
    }
    assert_eq(failure.http_status, Some(429))
    assert_true(failure.retry_after_seconds is None)
    assert_true(
      op.report().unwrap().outcome is CollectionDeleteRejected(f) &&
      f.retry_after_seconds is None,
    )
    assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    assert_delete_cooldown_still_applies(client, requests)
  })
}
