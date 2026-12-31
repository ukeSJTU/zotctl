///|
async test "TrashDeleteOperation::submit sends personal single DELETE with original object version and confirms same-version 204" {
  let erased = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") if !erased.val =>
          keyed_record(conn, headers, 7, 17, note)
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") if !erased.val =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/users/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) if !erased.val =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note),
          ])
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, "/api/users/7/items/ABCD2345") => {
          assert_false(erased.val)
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("17"))
          assert_eq(req.headers.get("Zotero-Server-ID"), Some("keyed-fixture"))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("SyntheticKeyedGrant"),
          )
          assert_eq(conn.read_all(), b"")
          erased.val = true
          headers["Last-Modified-Version"] = "19"
          conn.send_response(204, "No Content", extra_headers=headers)
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
      let op = plan.operation()
      let report = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Fixture")
      })
      assert_true(report.outcome is ItemDeleted)
      assert_eq(report.library_version.map(v => v.0), Some(19L))
      assert_true(op.report() is Some(_))
      assert_true(erased.val)
      assert_eq(
        requests
        .iter()
        .filter(pair => pair.1 == "/api/users/0/items/ABCD2345")
        .count(),
        1,
      )
    },
  )
}

///|
async test "TrashDeleteOperation::submit sends one group batch after duplicate compression" {
  with_group_trash_delete(
    (req, conn, headers) => {
      assert_eq(req.path, "/api/groups/7/items?itemKey=ABCD2345")
      assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("19"))
      assert_eq(conn.read_all(), b"")
      headers["Last-Modified-Version"] = "19"
      conn.send_response(204, "No Content", extra_headers=headers)
    },
    (client, items, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let report = items
        .delete_many([key, key])
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_eq(report.library_version.map(v => v.0), Some(19L))
      assert_true(report.outcome is ItemBatchCompleted)
      assert_eq(requests.iter().filter(pair => pair.0 is Delete).count(), 1)
    },
  )
}

///|
async test "TrashDeleteOperation::submit preserves explicit matched-instance 412 as a refusal" {
  with_group_trash_delete(
    (req, conn, headers) => {
      assert_eq(req.path, "/api/groups/7/items/ABCD2345")
      assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("17"))
      conn.send_response(412, "Fixture conflict", extra_headers=headers)
      conn.text.write("PRIVATE response body")
    },
    (client, items, requests) => {
      let report = items
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(
        report.outcome is ItemDeleteRejected(f) &&
        f.reason is VersionConflict &&
        f.http_status == Some(412),
      )
      assert_true(requests.last() is Some((Delete, _)))
    },
  )
}

///|
async test "Items::delete_many counts bounds before deduplicating original keys" {
  with_group_trash_delete((_, _, _) => fail("preview must not erase"), (
    _,
    items,
    requests,
  ) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    assert_true(
      expect_failure(() => ignore(items.delete_many([]))).reason is InputError,
    )
    assert_true(
      expect_failure(() => ignore(items.delete_many(Array::make(51, key)))).reason
      is InputError,
    )
    assert_true(requests.is_empty())
    let plan = items.delete_many(Array::make(50, key))
    assert_eq(plan.entries.length(), 50)
    assert_eq(plan.roots.length(), 1)
    assert_true(requests.iter().all(pair => pair.0 is Get))
  })
}

///|
async test "TrashDeleteOperation stops if a target was restored before requesting a grant" {
  let restored = Ref(false)
  with_group_trash_delete(
    (_, _, _) => fail("restored items must not be erased"),
    (_, items, requests) => {
      let op = items.delete(@zotctl.ItemKey::parse("ABCD2345")).operation()
      restored.val = true
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("restored item must not authorize")
          }),
        )
      })
      assert_true(failure.reason is VersionConflict)
      assert_true(
        op.report() is None && requests.iter().all(pair => pair.0 is Get),
      )
    },
    note=() => { "itemType": "note", "deleted": !restored.val },
  )
}

///|
async test "TrashDeleteOperation stops if a target was restored during authorization" {
  let restored = Ref(false)
  with_group_trash_delete(
    (_, _, _) => fail("restored items must not be erased"),
    (client, items, requests) => {
      let op = items.delete(@zotctl.ItemKey::parse("ABCD2345")).operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            let grant = client.authorize("Fixture")
            restored.val = true
            grant
          }),
        )
      })
      assert_true(failure.reason is VersionConflict)
      assert_true(op.report() is None)
      assert_eq(requests.iter().filter(pair => pair.0 != Get).to_array(), [
        (Post, "/api/local/authorize"),
      ])
    },
    note=() => { "itemType": "note", "deleted": !restored.val },
  )
}

///|
async test "TrashDeleteOperation refuses a grant embedded in the original read URL before revalidation" {
  let original_url = Ref("")
  let authorized = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    leading_zero_port=true,
    observe_url=url => original_url.val = url,
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Post, "/api/local/authorize") => {
          let grant = original_url.val
            .split(":")
            .last()
            .unwrap_or("")
            .split("/")
            .next()
            .unwrap_or("")
            .to_owned()
          assert_true(grant.has_prefix("0"))
          authorized.val = true
          keyed_grant(conn, headers, key=grant)
        }
        (Get, "/api/groups/7/items/ABCD2345") if !authorized.val =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") if !authorized.val =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) if !authorized.val =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
          ])
        _ =>
          conn.send_response(
            403,
            "Unexpected request after grant",
            extra_headers=headers,
          )
      }
    },
    (client, requests) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          }),
        )
      })
      assert_true(failure.reason is InputError)
      assert_true(requests.last() is Some((Post, "/api/local/authorize")))
    },
  )
}

///|
async test "TrashDeleteOperation stops on same-version changes to visible descendants" {
  let linked = Ref(false)
  let book : Json = { "itemType": "book", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, book, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "NATE2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) => {
          let note : Json = if linked.val {
            { "itemType": "note", "parentItem": "ABCD2345" }
          } else {
            { "itemType": "note" }
          }
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, book, group=true),
            delete_fixture_row("NATE2345", 16, note, group=true),
          ])
        }
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(plan.impact.length(), 1)
      let op = plan.operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            let grant = client.authorize("Fixture")
            linked.val = true
            grant
          }),
        )
      })
      assert_true(failure.reason is VersionConflict && op.report() is None)
      assert_false(requests.iter().any(pair => pair.0 is Delete))
    },
  )
}

///|
async test "TrashDeleteOperation serializes same-instance writes and rechecks the second before DELETE" {
  let first_dispatched = @async.Semaphore(1, initial_value=0)
  let allow_first_result = @async.Semaphore(1, initial_value=0)
  let second_revalidated = @async.Semaphore(1, initial_value=0)
  let second_has_grant = Ref(false)
  let second_witnesses = Ref(0)
  let erased = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") if !erased.val =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          if erased.val {
            keyed_versions(conn, headers, 20, {})
          } else {
            keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
            if second_has_grant.val {
              second_witnesses.val += 1
              if second_witnesses.val == 2 {
                second_revalidated.release()
              }
            }
          }
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) if !erased.val =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
          ])
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, "/api/groups/7/items/ABCD2345") => {
          assert_false(erased.val)
          first_dispatched.release()
          allow_first_result.acquire()
          erased.val = true
          headers["Last-Modified-Version"] = "20"
          conn.send_response(204, "Erased", extra_headers=headers)
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let first = items.delete(key).operation()
      let second = items.delete(key).operation()
      let first_grant = client.authorize("Fixture")
      let second_grant = client.authorize("Fixture")
      @async.with_timeout(3000, () => {
        @async.with_task_group(group => {
          let task = group.spawn(() => {
            first.submit(accept=AcceptPermanentCascade, authorize=() =>
              first_grant)
          })
          first_dispatched.acquire()
          let waiting = group.spawn(() => {
            expect_failure(() => {
              ignore(
                second.submit(accept=AcceptPermanentCascade, authorize=() => {
                  second_has_grant.val = true
                  second_grant
                }),
              )
            })
          })
          second_revalidated.acquire()
          allow_first_result.release()
          assert_true(task.wait().outcome is ItemDeleted)
          assert_true(waiting.wait().reason is VersionConflict)
        })
      })
      assert_true(second.report() is None)
      assert_eq(requests.iter().filter(pair => pair.0 is Delete).count(), 1)
    },
  )
}

///|
async test "TrashDeleteOperation stops without fallback when the pinned personal page loses its account" {
  let switched = Ref(false)
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") if !switched.val =>
          keyed_record(conn, headers, 7, 17, note)
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/users/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          if switched.val {
            conn.send_response(
              400,
              "Account unavailable",
              extra_headers=headers,
            )
          } else {
            delete_fixture_page(conn, headers, 19, [
              delete_fixture_row("ABCD2345", 17, note),
            ])
          }
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            let grant = client.authorize("Fixture")
            switched.val = true
            grant
          }),
        )
      })
      assert_true(
        failure.reason is VersionConflict && failure.http_status == Some(400),
      )
      assert_eq(
        requests
        .iter()
        .filter(pair => pair.1.has_prefix("/api/users/0/"))
        .count(),
        1,
      )
      assert_false(requests.iter().any(pair => pair.0 is Delete))
    },
  )
}

///|
async test "Items::delete_many sends a one-input personal batch on the pinned numeric route" {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note)
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/users/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note),
          ])
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, "/api/users/7/items?itemKey=ABCD2345") => {
          assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("19"))
          headers["Last-Modified-Version"] = "20"
          conn.send_response(204, "Erased", extra_headers=headers)
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let report = client
        .personal_library()
        .items()
        .delete_many([key])
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(report.outcome is ItemBatchCompleted)
      assert_eq(report.entries[0].key.0, key.0)
      assert_true(
        requests.last() is Some((Delete, "/api/users/7/items?itemKey=ABCD2345")),
      )
    },
  )
}

///|
async test "TrashDeleteOperation treats 204 without trustworthy empty success evidence as unknown" {
  for (version, length) in [("18", None), ("0", None), ("19", Some("1"))] {
    with_group_trash_delete(
      (_, conn, headers) => {
        headers["Last-Modified-Version"] = version
        if length is Some(value) {
          headers["Content-Length"] = value
        }
        conn.send_response(204, "No Content", extra_headers=headers)
      },
      (client, items, requests) => {
        let report = items
          .delete(@zotctl.ItemKey::parse("ABCD2345"))
          .operation()
          .submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          })
        assert_true(
          report.outcome is Unknown(f) &&
          f.reason is InvalidResponse &&
          f.http_status == Some(204),
        )
        assert_true(report.unknown_entries[0].check is ItemPresent(_))
        assert_eq(requests.iter().filter(pair => pair.0 is Delete).count(), 1)
      },
    )
  }
}

///|
async test "TrashDeleteOperation does not read back a DELETE answered by another instance" {
  with_group_trash_delete(
    (_, conn, headers) => {
      headers["Last-Modified-Version"] = "20"
      headers["Zotero-Server-ID"] = "different-instance"
      conn.send_response(204, "No Content", extra_headers=headers)
    },
    (client, items, requests) => {
      let report = items
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Fixture")
        })
      assert_true(report.outcome is Unknown(f) && f.reason is InstanceChanged)
      assert_true(report.unknown_entries[0].check is ItemNotVerified)
      assert_true(requests.last() is Some((Delete, _)))
    },
  )
}

///|
async test "TrashDeleteOperation preserves documented authorization and missing-object refusals" {
  for status in [401, 403, 404] {
    with_group_trash_delete(
      (_, conn, headers) => {
        if status == 401 {
          headers.remove("Zotero-Server-ID")
        }
        conn.send_response(status, "Refused", extra_headers=headers)
        conn.text.write("PRIVATE_ERROR")
      },
      (client, items, requests) => {
        let report = items
          .delete(@zotctl.ItemKey::parse("ABCD2345"))
          .operation()
          .submit(accept=AcceptPermanentCascade, authorize=() => {
            client.authorize("Fixture")
          })
        guard report.outcome is ItemDeleteRejected(f) else {
          fail("expected an explicit refusal")
        }
        assert_eq(f.http_status, Some(status))
        assert_true(
          (status, f.reason)
          is ((401, AuthRequired) | (403, ReadOnly) | (404, NotFound)),
        )
        assert_true(report.unknown_entries.is_empty())
        assert_true(requests.last() is Some((Delete, _)))
      },
    )
  }
}

///|
async fn with_group_trash_delete(
  erase : async (@http.RequestHeader, @http.ServerConnection, @http.Headers) -> Unit,
  run : async (
    @zotctl.Client,
    @zotctl.Items,
    Array[(@http.RequestMethod, String)],
  ) -> Unit,
  note~ : () -> Json = () => { "itemType": "note", "deleted": true },
) -> Unit {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note(), group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note(), group=true),
          ])
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Delete, _) => erase(req, conn, headers)
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      run(
        client,
        client.group_library(@zotctl.GroupId::parse("7")).items(),
        requests,
      )
    },
  )
}
