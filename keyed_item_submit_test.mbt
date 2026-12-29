///|
async test "keyed collection collision refuses the grant before every preflight request" {
  let collection_path = "/api/groups/42/collections/FGHJ2345"
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") =>
          keyed_record(
            conn,
            headers,
            42,
            17,
            { "itemType": "journalArticle", "title": "Old" },
            group=true,
          )
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Get, path) if path == collection_path => {
          headers["Last-Modified-Version"] = "12"
          conn.send_response(200, "Collection", extra_headers=headers)
          let collection : Json = {
            "key": "FGHJ2345",
            "version": 12,
            "library": { "type": "group", "id": 42 },
            "data": { "name": "Fixture", "parentCollection": false },
          }
          conn.text.write(collection.stringify())
        }
        (Post, "/api/local/authorize") =>
          keyed_grant(conn, headers, key="FGHJ2345")
        (Put, "/api/groups/42/items/ABCD2345") => {
          ignore(conn.read_all())
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("42")).items()
      let plan = items.put_or_create(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.AllowItemReplacementAndCreation,
        @zotctl.NewItem::journal_article({
          "title": "New",
          "collections": ["FGHJ2345"],
        }),
      )
      let grant = client.authorize("Fixture")
      let n = requests.length()
      let op = plan.operation()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, item_key: None, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("colliding grant entered a collection preflight path")
      }
      assert_false(op.report().dispatched)
      assert_eq(requests.length(), n)
    },
  )
}

///|
async test "keyed PATCH dispatches from a leading-zero loopback port" {
  with_anonymous_keyed_patch(
    leading_zero_port=true,
    (conn, headers, _) => {
      headers["Last-Modified-Version"] = "18"
      conn.send_response(204, "No content", extra_headers=headers)
    },
    (op, grant, requests) => {
      let report = op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) =>
          fail("non-canonical write URL rejected before dispatch")
        e => raise e
      }
      assert_true(report.outcome is @zotctl.Completed(_))
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "used grant collision with the keyed target is rejected without target metadata" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "journalArticle",
            "title": "Old",
          })
        (Get, "/api/users/0/items/WXYZ2345") =>
          keyed_record(
            conn,
            headers,
            0,
            17,
            { "itemType": "journalArticle", "title": "Old" },
            key="WXYZ2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17, "WXYZ2345": 17 })
        (Post, "/api/local/authorize") =>
          keyed_grant(conn, headers, key="ABCD2345")
        (Patch, "/api/users/0/items/WXYZ2345") => {
          ignore(conn.read_all())
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ => fail("unexpected keyed request")
      }
    },
    (client, requests) => {
      let items = client.personal_library().items()
      let patch = @zotctl.ItemPatch::parse("{\"title\":\"New\"}")
      let first = items.patch_or_create(
        @zotctl.ItemKey::parse("WXYZ2345"),
        @zotctl.AllowItemCreation,
        patch,
      )
      let second = items.patch_or_create(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.AllowItemCreation,
        patch,
      )
      let grant = client.authorize("Fixture")
      assert_true(
        first.operation().submit(grant~).outcome is @zotctl.Completed(_),
      )
      let n = requests.length()
      try second.operation().submit(grant~) catch {
        @zotctl.ClientError(failure) => {
          assert_true(failure.item_key is None)
          assert_true(failure.reason is InputError)
        }
        e => raise e
      } noraise {
        _ => fail("colliding grant must be refused")
      }
      assert_eq(requests.length(), n)
    },
  )
}

///|
async test "numeric grant collision with keyed library ID stops before dispatch" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") =>
          keyed_record(
            conn,
            headers,
            42,
            17,
            { "itemType": "journalArticle", "title": "Old" },
            group=true,
          )
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers, key="42")
        (Patch, "/api/groups/42/items/ABCD2345") => {
          ignore(conn.read_all())
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ => fail("unexpected keyed request")
      }
    },
    (client, requests) => {
      let preview = client
        .group_library(@zotctl.GroupId::parse("42"))
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      let grant = client.authorize("Fixture")
      let n = requests.length()
      try preview.operation().submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, item_key: None, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("grant with the library ID must be refused")
      }
      assert_eq(requests.length(), n)
    },
  )
}

///|
async test "keyed PATCH sends one diff and retains unmentioned fields on the anchored user key" {
  let updated = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") =>
          keyed_record(conn, headers, 13, if updated.val { 18 } else { 17 }, {
            "itemType": "journalArticle",
            "title": if updated.val {
              "New"
            } else {
              "Old"
            },
            "DOI": "10.1000/retained",
          })
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Patch, "/api/users/13/items/ABCD2345") => {
          assert_false(updated.val)
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("SyntheticKeyedGrant"),
          )
          let wire : Json = { "title": "New", "version": 17 }
          assert_eq(@json.parse(conn.text.read_all()), wire)
          updated.val = true
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.personal_library().items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = items.patch_or_create(
        key,
        @zotctl.AllowItemCreation,
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
      assert_true(requests.iter().all(row => row.0 is Get))
      let grant = client.authorize("Fixture")
      let report = plan.operation().submit(grant~)
      assert_true(report.dispatched)
      assert_true(
        report.outcome is @zotctl.Completed(version) && version.0 == 18L,
      )
      let saved = items.get(key)
      assert_true(
        saved.raw
        is { "data": { "title": "New", "DOI": "10.1000/retained", .. }, .. },
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "group PUT previews omitted bibliography data and clears arrays explicitly" {
  let updated = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") => {
          let fields : Json = if updated.val {
            {
              "itemType": "journalArticle",
              "title": "Replacement",
              "creators": [],
              "tags": [],
              "collections": [],
            }
          } else {
            {
              "itemType": "journalArticle",
              "title": "Original",
              "DOI": "10.1000/old",
              "creators": [
                { "creatorType": "author", "name": "Fixture author" },
              ],
              "tags": [{ "tag": "Fixture tag" }],
              "collections": [],
            }
          }
          keyed_record(
            conn,
            headers,
            42,
            if updated.val {
              18
            } else {
              17
            },
            fields,
            group=true,
          )
        }
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Put, "/api/groups/42/items/ABCD2345") => {
          assert_false(updated.val)
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          let wire : Json = {
            "itemType": "journalArticle",
            "title": "Replacement",
            "version": 17,
            "creators": [],
            "tags": [],
            "collections": [],
          }
          assert_eq(@json.parse(conn.text.read_all()), wire)
          updated.val = true
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("42")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = items.put_or_create(
        key,
        @zotctl.AllowItemReplacementAndCreation,
        @zotctl.NewItem::journal_article({ "title": "Replacement" }),
      )
      let changes : Json = plan.changes
      assert_true(
        changes
        is {
          "DOI": { "before": "10.1000/old", "after": "", .. },
          "creators": { "before": [_], "after": [], .. },
          "tags": { "before": [_], "after": [], .. },
          ..
        },
      )
      assert_true(requests.iter().all(row => row.0 is Get))
      let grant = client.authorize("Fixture")
      let report = plan.operation().submit(grant~)
      assert_true(report.outcome is @zotctl.Completed(_))
      assert_true(
        items.get(key).raw
        is {
          "data": { "title": "Replacement", "tags": [], "creators": [], .. },
          ..
        },
      )
      assert_eq(requests.iter().filter(row => row.0 is Put).count(), 1)
    },
  )
}

///|
async test "keyed PATCH rejects fixed upstream's headless 401 without resending or renewing" {
  with_anonymous_keyed_patch(
    (conn, _, _) => {
      conn.send_response(401, "Unauthorized")
      conn.text.write("SyntheticKeyedGrant must not be echoed")
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(report.dispatched)
      assert_true(
        report.outcome
        is @zotctl.KeyedItemOutcome::Rejected(
          { reason: @zotctl.AuthRequired, http_status: Some(401), .. },
        ),
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
      assert_eq(requests.iter().filter(row => row.0 is Post).count(), 1)
      assert_true(requests.last() is Some((Patch, _)))
    },
  )
}

///|
async test "anonymous 204 with library version below original object is unknown" {
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      headers["Last-Modified-Version"] = "1"
      conn.send_response(204, "No content", extra_headers=headers)
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(
        report.outcome
        is @zotctl.KeyedItemOutcome::Unknown(
          { reason: @zotctl.InvalidResponse, .. },
        ),
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "missing group PATCH uses version zero and omits clears of absent fields" {
  let created = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") =>
          if created.val {
            keyed_record(
              conn,
              headers,
              42,
              18,
              { "itemType": "journalArticle", "title": "New" },
              group=true,
            )
          } else {
            conn.send_response(404, "Missing", extra_headers=headers)
          }
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, {})
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Patch, "/api/groups/42/items/ABCD2345") => {
          assert_false(created.val)
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          assert_eq(@json.parse(conn.text.read_all()), {
            "itemType": "journalArticle",
            "title": "New",
            "version": 0,
          })
          created.val = true
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("42")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = items.patch_or_create(
        key,
        @zotctl.AllowItemCreation,
        @zotctl.ItemPatch::parse("{\"DOI\":null,\"title\":\"New\"}"),
        item_type="journalArticle",
      ) catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) =>
          fail("harmless clear was not reduced away on missing key")
        e => raise e
      }
      assert_true(plan.may_create && plan.original_version is None)
      let grant = client.authorize("Fixture")
      assert_true(
        plan.operation().submit(grant~).outcome is @zotctl.Completed(_),
      )
      assert_true(items.get(key).raw is { "data": { "title": "New", .. }, .. })
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "missing personal PUT uses version zero but does not overwrite a key appearing after preflight" {
  let appeared = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          if appeared.val {
            keyed_record(conn, headers, 0, 18, {
              "itemType": "journalArticle",
              "title": "Other writer",
            })
          } else {
            conn.send_response(404, "Missing", extra_headers=headers)
          }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, {})
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Put, "/api/users/0/items/ABCD2345") => {
          appeared.val = true
          assert_eq(@json.parse(conn.text.read_all()), {
            "itemType": "journalArticle",
            "title": "Replacement",
            "version": 0,
            "creators": [],
            "collections": [],
            "tags": [],
          })
          conn.send_response(
            412,
            "Positive version appeared",
            extra_headers=headers,
          )
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.personal_library().items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = items.put_or_create(
        key,
        @zotctl.AllowItemReplacementAndCreation,
        @zotctl.NewItem::journal_article({ "title": "Replacement" }),
      )
      assert_true(plan.original_version is None)
      let grant = client.authorize("Fixture")
      let report = plan.operation().submit(grant~)
      assert_true(report.outcome is @zotctl.KeyedItemOutcome::Conflict(_))
      assert_true(report.check is @zotctl.ItemUpdateCheck::Current(_, false, _))
      assert_eq(requests.iter().filter(row => row.0 is Put).count(), 1)
      assert_true(
        items.get(key).raw is { "data": { "title": "Other writer", .. }, .. },
      )
    },
  )
}

///|
async test "typed PATCH can recreate a group key disappearing after final preflight but only confirms completion" {
  let recreated = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") => {
          let data : Json = if recreated.val {
            { "itemType": "journalArticle", "title": "New" }
          } else {
            {
              "itemType": "journalArticle",
              "title": "Old",
              "DOI": "10.1000/old",
            }
          }
          keyed_record(
            conn,
            headers,
            42,
            if recreated.val {
              18
            } else {
              17
            },
            data,
            group=true,
          )
        }
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Patch, "/api/groups/42/items/ABCD2345") => {
          // The original record is removed here, after every SDK GET has succeeded.
          recreated.val = true
          assert_eq(@json.parse(conn.text.read_all()), {
            "itemType": "journalArticle",
            "title": "New",
            "version": 17,
          })
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("42")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let preview = items.patch_or_create(
        key,
        @zotctl.AllowItemCreation,
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        item_type="journalArticle",
      )
      assert_true(
        preview.may_create && preview.original_version is Some(v) && v.0 == 17L,
      )
      let grant = client.authorize("Fixture")
      assert_true(
        preview.operation().submit(grant~).outcome is @zotctl.Completed(_),
      )
      assert_true(
        items.get(key).raw
        is { "data": { "title": "New", "DOI"? : None, .. }, .. },
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "keyed cancellation preserves whether dispatch occurred and starts no recovery" {
  for after_dispatch in [false, true] {
    let armed = Ref(false)
    let reached = @async.Semaphore(1, initial_value=0)
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") => {
            if armed.val && !after_dispatch {
              reached.release()
              @async.sleep(60000)
            }
            keyed_record(conn, headers, 0, 17, {
              "itemType": "journalArticle",
              "title": "Old",
            })
          }
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
            keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
          (Post, "/api/local/authorize") => keyed_grant(conn, headers)
          (Patch, "/api/users/0/items/ABCD2345") => {
            ignore(conn.read_all())
            reached.release()
            @async.sleep(60000)
            conn.send_response(204, "Late receipt", extra_headers=headers)
          }
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        let preview = client
          .personal_library()
          .items()
          .patch_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          )
        let grant = client.authorize("Fixture")
        let op = preview.operation()
        armed.val = true
        @async.with_timeout(5000, () => {
          @async.with_task_group(group => {
            let task = group.spawn(() => op.submit(grant~), allow_failure=true)
            reached.acquire()
            let count = requests.length()
            task.cancel()
            try task.wait() catch {
              _ => ()
            } noraise {
              _ => fail("expected cancellation")
            }
            let report = op.report()
            assert_eq(report.dispatched, after_dispatch)
            if after_dispatch {
              assert_true(
                report.outcome is @zotctl.KeyedItemOutcome::Unknown(_),
              )
            } else {
              assert_true(
                report.outcome is @zotctl.KeyedItemOutcome::NotAttempted,
              )
            }
            assert_true(report.check is @zotctl.ItemUpdateCheck::NotChecked)
            assert_eq(requests.length(), count)
          })
        })
      },
    )
  }
}

///|
async test "mutating public keyed preview JSON cannot alter the PATCH body" {
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      headers["Last-Modified-Version"] = "18"
      conn.send_response(204, "No content", extra_headers=headers)
    },
    (op, grant, requests) => {
      assert_true(op.submit(grant~).outcome is @zotctl.Completed(_))
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
    inspect_plan=plan => {
      guard plan.changes is { "title": Object(change), .. } else {
        fail("expected title diff")
      }
      change["after"] = "Attempted tampering"
    },
  )
}

///|
async test "keyed dispatch consumes a one-use grant and the operation never replays" {
  let second : Ref[@zotctl.KeyedItemOperation?] = Ref(None)
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      conn.send_response(403, "Rejected after dispatch", extra_headers=headers)
    },
    (op, grant, requests) => {
      let snapshot = op.report()
      assert_true(
        op.submit(grant~).outcome is @zotctl.KeyedItemOutcome::Rejected(_),
      )
      assert_false(snapshot.dispatched)
      assert_true(snapshot.outcome is @zotctl.KeyedItemOutcome::NotAttempted)
      let n = requests.length()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("one attempt cannot be repeated")
      }
      guard second.val is Some(other) else {
        fail("expected second bound attempt")
      }
      try other.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.AuthRequired, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("grant was not consumed on dispatch")
      }
      assert_eq(requests.length(), n)
    },
    inspect_plan=plan => second.val = Some(plan.operation()),
  )
}

///|
async test "personal missing PATCH and existing PUT and group missing PUT confirm and read back the original key" {
  for
    (group_library, replace, existed) in [
      (false, false, false),
      (false, true, true),
      (true, true, false),
    ] {
    let path = if group_library {
      "/api/groups/42/items"
    } else if existed {
      "/api/users/13/items"
    } else {
      "/api/users/0/items"
    }
    let id = if group_library { 42 } else if existed { 13 } else { 0 }
    let saved = Ref(false)
    with_keyed_fixture(
      (req, conn, headers) => {
        if req.meth is Get &&
          (
            req.path == path + "/ABCD2345" ||
            (!group_library && req.path == "/api/users/0/items/ABCD2345")
          ) {
          if existed || saved.val {
            keyed_record(
              conn,
              headers,
              id,
              if saved.val {
                18
              } else {
                17
              },
              {
                "itemType": "journalArticle",
                "title": if saved.val {
                  "New"
                } else {
                  "Old"
                },
              },
              group=group_library,
            )
          } else {
            conn.send_response(404, "Missing", extra_headers=headers)
          }
        } else if req.meth is Get &&
          req.path == path + "?includeTrashed=1&format=versions" {
          keyed_versions(
            conn,
            headers,
            17,
            if existed {
              { "ABCD2345": 17 }
            } else {
              {}
            },
          )
        } else if req.meth is Post && req.path == "/api/local/authorize" {
          keyed_grant(conn, headers)
        } else if req.path == path + "/ABCD2345" &&
          ((replace && req.meth is Put) || (!replace && req.meth is Patch)) {
          assert_false(saved.val)
          assert_eq(req.headers.get("Zotero-Write-Token"), None)
          let body = @json.parse(conn.text.read_all())
          let version = if existed { 17 } else { 0 }
          let expected : Json = if replace {
            {
              "itemType": "journalArticle",
              "title": "New",
              "version": version,
              "creators": [],
              "tags": [],
              "collections": [],
            }
          } else {
            { "itemType": "journalArticle", "title": "New", "version": version }
          }
          assert_eq(body, expected)
          saved.val = true
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        } else {
          conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        let items = if group_library {
          client.group_library(@zotctl.GroupId::parse("42")).items()
        } else {
          client.personal_library().items()
        }
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let preview = if replace {
          items.put_or_create(
            key,
            @zotctl.AllowItemReplacementAndCreation,
            @zotctl.NewItem::journal_article({ "title": "New" }),
          )
        } else {
          items.patch_or_create(
            key,
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
            item_type="journalArticle",
          )
        }
        let grant = client.authorize("Fixture")
        assert_true(
          preview.operation().submit(grant~).outcome
          is @zotctl.Completed(version) &&
          version.0 == 18L,
        )
        assert_true(
          items.get(key).raw is { "data": { "title": "New", .. }, .. },
        )
        assert_eq(
          requests.iter().filter(row => row.0 is (Put | Patch)).count(),
          1,
        )
      },
    )
  }
}
