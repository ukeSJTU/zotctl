///|
async test "TagDeleteOperation reports trusted rejections without repeating or recovering the DELETE" {
  for status in [401, 403, 412, 429] {
    let dispatched = Ref(false)
    with_tag_delete_fixture(
      (req, conn, id) => {
        match (req.meth, req.path) {
          (Get, "/api/groups/7/tags") => {
            assert_false(dispatched.val)
            send_delete_page(conn, id, [tag_delete_row("Research")])
          }
          (Post, "/api/local/authorize") => send_delete_grant(conn, id)
          (Delete, "/api/groups/7/tags?tag=Research") => {
            assert_false(dispatched.val)
            dispatched.val = true
            let headers : @http.Headers = Map([])
            if status != 401 {
              headers["Zotero-Server-ID"] = id
            }
            if status == 429 {
              headers["Retry-After"] = "90"
            }
            conn.send_response(
              status,
              "Fixture rejection",
              extra_headers=headers,
            )
            conn.text.write("must not echo")
          }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client
          .group_library(@zotctl.GroupId::parse("7"))
          .tags()
          .delete(["Research"])
          .operation()
        let receipt = op.submit(authorize=() => client.authorize("Synthetic"))
        guard receipt.outcome is TagDeleteRejected(failure) else {
          fail("expected a known rejection")
        }
        assert_eq(failure.http_status, Some(status))
        assert_true(
          match status {
            401 => failure.reason is AuthRequired
            403 => failure.reason is ReadOnly
            412 => failure.reason is VersionConflict
            _ =>
              failure.reason is HttpError &&
              failure.retry_after_seconds == Some(90N)
          },
        )
        assert_eq(receipt.unknown_entries.length(), 0)
        assert_true(requests.last().unwrap().meth is Delete)
        let again = expect_failure(() => {
          ignore(op.submit(authorize=() => client.authorize("Synthetic")))
        })
        assert_true(again.reason is InputError)
        assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
      },
    )
  }
}

///|
async test "TagDeleteOperation recovers a lost receipt with one original-library read and keeps Unknown attribution" {
  for after in ["11", "9"] {
    let dispatched = Ref(false)
    with_tag_delete_fixture(
      (req, conn, id) => {
        match (req.meth, req.path) {
          (Get, "/api/groups/7/tags") if dispatched.val =>
            send_delete_page(
              conn,
              id,
              [tag_delete_row("Keep", count=3)],
              version=after,
            )
          (Get, "/api/groups/7/tags") =>
            send_delete_page(conn, id, [
              tag_delete_row("Gone"),
              tag_delete_row("Keep"),
            ])
          (Post, "/api/local/authorize") => send_delete_grant(conn, id)
          (Delete, "/api/groups/7/tags?tag=Gone%7C%7CKeep") => {
            assert_false(dispatched.val)
            ignore(conn.read_all())
            dispatched.val = true
            conn.close()
          }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client
          .group_library(@zotctl.GroupId::parse("7"))
          .tags()
          .delete(["Gone", "Keep", "Gone"])
          .operation()
        let receipt = op.submit(authorize=() => client.authorize("Synthetic"))
        assert_true(receipt.outcome is Unknown({ reason: Connection, .. }))
        assert_eq(
          receipt.unknown_entries.iter().map(row => row.index).to_array(),
          [0, 1, 2],
        )
        assert_eq(
          receipt.unknown_entries.iter().map(row => row.before.name).to_array(),
          ["Gone", "Keep", "Gone"],
        )
        assert_eq(receipt.unknown_entries[2].before.duplicate_of, Some(0))
        assert_false(receipt.unknown_entries[2].independently_targeted)
        assert_eq(receipt.before_library_version.0, 10L)
        assert_true(receipt.library_version is None)
        if after == "11" {
          assert_true(receipt.unknown_entries[0].check is TagNotListed)
          assert_true(receipt.unknown_entries[1].check is TagPresent(_))
          assert_true(
            op.report().unwrap().unknown_entries[2].check is TagNotListed,
          )
          assert_eq(receipt.checked_library_version.map(v => v.0), Some(11L))
        } else {
          assert_true(
            receipt.unknown_entries
            .iter()
            .all(row => row.check is TagNotVerified),
          )
          assert_true(receipt.checked_library_version is None)
        }
        assert_true(requests.last().unwrap().meth is Get)
        assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
      },
    )
  }
}

///|
async test "TagDeleteOperation keeps a next-Link recovery catalogue unverified" {
  let sent = Ref(false)
  with_tag_delete_fixture(
    (req, conn, id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") if sent.val => {
          conn.send_response(200, "Catalogue", extra_headers={
            "Zotero-Server-ID": id,
            "Last-Modified-Version": "11",
            "Total-Results": "0",
            "Link": "</must-not-follow>; rel=next",
          })
          conn.text.write("[]")
        }
        (Get, "/api/groups/7/tags") =>
          send_delete_page(conn, id, [tag_delete_row("Shared")])
        (Post, "/api/local/authorize") => send_delete_grant(conn, id)
        (Delete, "/api/groups/7/tags?tag=Shared") => {
          assert_false(sent.val)
          ignore(conn.read_all())
          sent.val = true
          conn.close()
        }
        _ => fail("followed Link or changed library")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .delete(["Shared"])
        .operation()
      let receipt = op.submit(authorize=() => client.authorize("Synthetic"))
      assert_true(receipt.outcome is Unknown({ reason: Connection, .. }))
      assert_true(receipt.unknown_entries[0].check is TagNotVerified)
      assert_true(receipt.checked_library_version is None)
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
      assert_eq(requests.last().unwrap().path, "/api/groups/7/tags")
    },
  )
}

///|
async test "TagDeleteOperation trusts only unique positive nondecreasing version and empty 204 framing" {
  for
    (status, headers, completed, identity_changed) in [
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\nContent-Length: 00\r\n",
        true, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 9\r\n", false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 0\r\n", false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\nLast-Modified-Version: 10\r\n",
        false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\nContent-Length: 1\r\n",
        false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\nContent-Length: 0\r\nContent-Length: 0\r\n",
        false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\nTransfer-Encoding: chunked\r\n",
        false, false,
      ),
      (
        204, "Zotero-Server-ID: {id}\r\nZotero-Server-ID: {id}\r\nLast-Modified-Version: 10\r\n",
        false, false,
      ),
      (
        204, "Zotero-Server-ID: other-instance\r\nLast-Modified-Version: 10\r\n",
        false, true,
      ),
      (204, "Last-Modified-Version: 10\r\n", false, false),
      (307, "Zotero-Server-ID: {id}\r\nLocation: /wrong\r\n", false, false),
    ] {
    let sent = Ref(false)
    with_tag_delete_fixture(
      (req, conn, id) => {
        match (req.meth, req.path) {
          (Get, "/api/groups/7/tags") => {
            assert_false(sent.val && (completed || identity_changed))
            send_delete_page(conn, id, [tag_delete_row("Research")])
          }
          (Post, "/api/local/authorize") => send_delete_grant(conn, id)
          (Delete, "/api/groups/7/tags?tag=Research") => {
            assert_false(sent.val)
            sent.val = true
            ignore(conn.read_all())
            conn.enter_passthrough_mode()
            conn.text.write(
              "HTTP/1.1 \{status} Fixture\r\n\{headers.replace(old="{id}", new=id)}Connection: close\r\n\r\n",
            )
            conn.flush_partial_data()
            conn.close()
          }
          _ => fail("unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client
          .group_library(@zotctl.GroupId::parse("7"))
          .tags()
          .delete(["Research"])
          .operation()
        let result = op.submit(authorize=() => client.authorize("Synthetic"))
        assert_eq(result.outcome is TagDeleteCompleted, completed, msg=headers)
        if !completed {
          assert_true(result.outcome is Unknown(_), msg=headers)
          assert_eq(
            result.outcome is Unknown({ reason: InstanceChanged, .. }),
            identity_changed,
            msg=headers,
          )
          assert_eq(
            result.unknown_entries[0].check is TagPresent(_),
            !identity_changed,
            msg=headers,
          )
        }
        assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
      },
    )
  }
}

///|
async test "TagDeleteOperation revalidates version and statistics on both sides of authorization" {
  for
    (after_auth, changes_version) in [
      (false, true),
      (false, false),
      (true, true),
      (true, false),
    ] {
    let stale = Ref(false)
    let asked = Ref(0)
    with_tag_delete_fixture(
      (req, conn, id) => {
        match (req.meth, req.path) {
          (Get, "/api/groups/7/tags") => {
            let version = if stale.val && changes_version { "11" } else { "10" }
            let count = if stale.val && !changes_version { 3 } else { 1 }
            send_delete_page(
              conn,
              id,
              [tag_delete_row("Research", count~)],
              version~,
            )
          }
          (Post, "/api/local/authorize") => {
            stale.val = true
            send_delete_grant(conn, id)
          }
          _ => fail("wrote stale deletion evidence")
        }
      },
      (client, _, _) => {
        let plan = client
          .group_library(@zotctl.GroupId::parse("7"))
          .tags()
          .delete(["Research"])
        if !after_auth {
          stale.val = true
        }
        let op = plan.operation()
        let failure = expect_failure(() => {
          ignore(
            op.submit(authorize=() => {
              asked.val += 1
              client.authorize("Synthetic")
            }),
          )
        })
        assert_true(failure.reason is VersionConflict)
        assert_eq(asked.val, if after_auth { 1 } else { 0 })
        assert_true(op.report() is None)
      },
    )
  }
}

///|
async test "TagDeleteOperation does not dispatch or publish a tag colliding with the known credential" {
  let secret = "FixtureCollectionGrant123"
  with_tag_delete_fixture(
    (req, conn, id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") =>
          send_delete_page(conn, id, [tag_delete_row(secret)])
        (Post, "/api/local/authorize") => send_delete_grant(conn, id)
        _ => fail("credential in post-authorization request")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .delete([secret])
        .operation()
      let failure = expect_failure(() => {
        ignore(op.submit(authorize=() => client.authorize("Synthetic")))
      })
      assert_true(failure.reason is InputError)
      assert_false(Repr(failure).to_string().contains(secret))
      assert_true(op.report() is None)
      assert_eq(requests.last().unwrap().path, "/api/local/authorize")
    },
  )
}

///|
async test "TagDeleteOperation can retry after pre-dispatch cancellation but keeps Unknown after dispatch cancellation" {
  let entered = @async.Semaphore(1, initial_value=0)
  let hold_read = Ref(false)
  let sent = Ref(false)
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_false(sent.val)
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") => {
          if hold_read.val {
            hold_read.val = false
            entered.release()
            @async.sleep(10000)
          }
          send_delete_page(conn, id, [tag_delete_row("Research")])
        }
        (Post, "/api/local/authorize") => send_delete_grant(conn, id)
        (Delete, "/api/groups/7/tags?tag=Research") => {
          sent.val = true
          entered.release()
          @async.sleep(10000)
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .delete(["Research"])
        .operation()
      let grant = client.authorize("Synthetic")
      hold_read.val = true
      for after_dispatch in [false, true] {
        @async.with_timeout(3000, () => {
          @async.with_task_group(tasks => {
            let task = tasks.spawn(() => op.submit(authorize=() => grant))
            entered.acquire()
            let simultaneous = expect_failure(() => {
              ignore(
                op.submit(authorize=() => fail("concurrent authorization")),
              )
            })
            assert_true(simultaneous.reason is InputError)
            task.cancel()
            let cancelled = Ok(task.wait()) catch { e => Err(e) }
            assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
          })
        })
        assert_eq(sent.val, after_dispatch)
        if !after_dispatch {
          assert_true(op.report() is None)
        }
      }
      let result = op.report().unwrap()
      assert_true(result.outcome is Unknown(_))
      assert_true(result.unknown_entries[0].check is TagNotVerified)
      let again = expect_failure(() => {
        ignore(op.submit(authorize=() => fail("replayed authorization")))
      })
      assert_true(again.reason is InputError)
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
      assert_true(requests.last().unwrap().meth is Delete)
    },
  )
}

///|
async test "TagDeleteOperation leaves the instance gate free during authorization and discards stale evidence" {
  let waiting = @async.Semaphore(1, initial_value=0)
  let authorize_now = @async.Semaphore(1, initial_value=0)
  let newer = Ref(false)
  with_tag_delete_fixture(
    (req, conn, id) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") =>
          send_delete_page(
            conn,
            id,
            if newer.val {
              [tag_delete_row("First")]
            } else {
              [tag_delete_row("First"), tag_delete_row("Second")]
            },
            version=if newer.val { "11" } else { "10" },
          )
        (Post, "/api/local/authorize") => send_delete_grant(conn, id)
        (Delete, "/api/groups/7/tags?tag=Second") => {
          assert_false(newer.val)
          newer.val = true
          ignore(conn.read_all())
          conn.send_response(204, "Done", extra_headers={
            "Zotero-Server-ID": id,
            "Last-Modified-Version": "11",
          })
        }
        _ => fail("unexpected or stale write: \{req.path}")
      }
    },
    (client, requests, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let first = tags.delete(["First"]).operation()
      let second = tags.delete(["Second"]).operation()
      @async.with_timeout(3000, () => {
        @async.with_task_group(tasks => {
          let task = tasks.spawn(() => {
            expect_failure(() => {
              ignore(
                first.submit(authorize=() => {
                  waiting.release()
                  authorize_now.acquire()
                  client.authorize("Synthetic first")
                }),
              )
            })
          })
          waiting.acquire()
          let result = second.submit(authorize=() => {
            client.authorize("Synthetic second")
          })
          assert_true(result.outcome is TagDeleteCompleted)
          authorize_now.release()
          assert_true(task.wait().reason is VersionConflict)
        })
      })
      assert_true(first.report() is None)
      assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
    },
  )
}

///|
async test "TagDeleteOperation checks a lost personal response only on the anchored account" {
  for account_changed in [false, true] {
    let sent = Ref(false)
    with_tag_delete_fixture(
      (req, conn, id) => {
        let headers : @http.Headers = { "Zotero-Server-ID": id }
        match (req.meth, req.path) {
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") if !sent.val =>
            keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
          (Get, "/api/users/0/items/ABCD2345") if !sent.val =>
            keyed_record(conn, headers, 47, 8, { "itemType": "book" })
          (Get, "/api/users/47/items?includeTrashed=1&format=versions") =>
            if sent.val && account_changed {
              conn.send_response(400, "Other account", extra_headers=headers)
            } else {
              keyed_versions(conn, headers, if sent.val { 11 } else { 10 }, {
                "ABCD2345": 8,
              })
            }
          (Get, "/api/users/47/items/ABCD2345") =>
            keyed_record(conn, headers, 47, 8, { "itemType": "book" })
          (Get, "/api/users/47/tags") =>
            if sent.val {
              send_delete_page(conn, id, [], version="11")
            } else {
              send_delete_page(conn, id, [tag_delete_row("Shared")])
            }
          (Get, "/api/groups/7/tags") =>
            send_delete_page(conn, id, [tag_delete_row("Shared")])
          (Post, "/api/local/authorize") => send_delete_grant(conn, id)
          (Delete, "/api/users/47/tags?tag=Shared") => {
            assert_false(sent.val)
            ignore(conn.read_all())
            sent.val = true
            conn.close()
          }
          _ => fail("unanchored or unexpected request: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client.personal_library().tags().delete(["Shared"]).operation()
        let result = op.submit(authorize=() => client.authorize("Synthetic"))
        assert_true(result.outcome is Unknown({ reason: Connection, .. }))
        assert_eq(result.personal_user_id, Some(47L))
        assert_true(
          if account_changed {
            result.unknown_entries[0].check is TagNotVerified
          } else {
            result.unknown_entries[0].check is TagNotListed
          },
        )
        assert_eq(requests.iter().filter(req => req.meth is Delete).count(), 1)
        let other = client
          .group_library(@zotctl.GroupId::parse("7"))
          .tags()
          .list(all=true)
        assert_eq(other.entries.map(row => row.tag), ["Shared"])
      },
    )
  }
}

///|
async test "TagDeleteOperation applies a credential-colliding cooldown without disclosing its value" {
  let secret = "876543210987654321"
  let sent = Ref(false)
  with_tag_delete_fixture(
    (req, conn, id) => {
      assert_false(sent.val)
      match (req.meth, req.path) {
        (Get, "/api/groups/7/tags") =>
          send_delete_page(conn, id, [tag_delete_row("Research")])
        (Post, "/api/local/authorize") =>
          keyed_grant(conn, { "Zotero-Server-ID": id }, key=secret)
        (Delete, "/api/groups/7/tags?tag=Research") => {
          sent.val = true
          ignore(conn.read_all())
          conn.send_response(429, "Throttled", extra_headers={
            "Zotero-Server-ID": id,
            "Retry-After": secret,
          })
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests, _) => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let result = tags
        .delete(["Research"])
        .operation()
        .submit(authorize=() => client.authorize("Synthetic"))
      guard result.outcome is TagDeleteRejected(rejection) else {
        fail("expected a rejection")
      }
      assert_eq(rejection.http_status, Some(429))
      assert_eq(rejection.retry_after_seconds, None)
      let before = requests.length()
      let failure = expect_failure(() => ignore(tags.list(all=true)))
      assert_eq(failure.retry_after_seconds, None)
      assert_eq(requests.length(), before)
    },
  )
}

///|
async test "TagDeleteOperation refuses a different personal account with identical instance, version, and tag" {
  for after_auth in [false, true] {
    let changed = Ref(false)
    let requested = Ref(false)
    with_tag_delete_fixture(
      (req, conn, id) => {
        let headers : @http.Headers = { "Zotero-Server-ID": id }
        match (req.meth, req.path) {
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") if !changed.val =>
            keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
          (Get, "/api/users/0/items/ABCD2345") if !changed.val =>
            keyed_record(conn, headers, 47, 8, { "itemType": "book" })
          (Get, "/api/users/47/items?includeTrashed=1&format=versions") =>
            keyed_versions(conn, headers, 10, { "ABCD2345": 8 })
          (Get, "/api/users/47/items/ABCD2345") =>
            keyed_record(conn, headers, if changed.val { 48 } else { 47 }, 8, {
              "itemType": "book",
            })
          (Get, "/api/users/47/tags") =>
            send_delete_page(conn, id, [tag_delete_row("Research")])
          (Post, "/api/local/authorize") => {
            changed.val = true
            send_delete_grant(conn, id)
          }
          _ => fail("unexpected route after account drift: \{req.path}")
        }
      },
      (client, requests, _) => {
        let op = client
          .personal_library()
          .tags()
          .delete(["Research"])
          .operation()
        if !after_auth {
          changed.val = true
        }
        let failure = expect_failure(() => {
          ignore(
            op.submit(authorize=() => {
              requested.val = true
              client.authorize("Synthetic")
            }),
          )
        })
        assert_true(failure.reason is LibraryMismatch)
        assert_eq(requested.val, after_auth)
        assert_true(op.report() is None)
        assert_false(requests.iter().any(req => req.meth is Delete))
      },
    )
  }
}

///|
fn tag_delete_row(name : String, count~ : Int32 = 1) -> Json {
  { "tag": name, "meta": { "type": 0, "numItems": count } }
}
