///|
async test "nonempty anonymous versions prove absence with a zero-ID witness" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items/WXYZ2345") =>
          keyed_record(
            conn,
            headers,
            0,
            17,
            { "itemType": "journalArticle", "title": "Witness" },
            key="WXYZ2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Patch, "/api/users/0/items/ABCD2345") => {
          assert_eq(@json.parse(conn.text.read_all()), {
            "itemType": "journalArticle",
            "title": "New",
            "version": 0,
          })
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          item_type="journalArticle",
        ) catch {
          @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
            fail("matching anonymous witness incorrectly rejected")
          e => raise e
        }
      assert_eq(plan.actual_library, Some(0L))
      let grant = client.authorize("Fixture")
      assert_true(
        plan.operation().submit(grant~).outcome is @zotctl.Completed(_),
      )
      assert_eq(
        requests
        .iter()
        .filter(row => row == (Get, "/api/users/0/items/WXYZ2345"))
        .count(),
        2,
      )
    },
  )
}

///|
async test "an anonymous witness turning positive stops without following its account route" {
  let user = Ref(0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items/WXYZ2345") =>
          keyed_record(
            conn,
            headers,
            user.val,
            17,
            { "itemType": "journalArticle", "title": "Witness" },
            key="WXYZ2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Get, "/api/users/13/items/ABCD2345") =>
          conn.send_response(404, "Followed new account", extra_headers=headers)
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ => fail("unexpected request")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          item_type="journalArticle",
        )
      assert_eq(plan.actual_library, Some(0L))
      let grant = client.authorize("Fixture")
      user.val = 13
      let op = plan.operation()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("a newly signed-in account requires a fresh preview")
      }
      assert_false(op.report().dispatched)
      assert_eq(requests.last(), Some((Get, "/api/users/0/items/WXYZ2345")))
    },
  )
}

///|
async test "nonempty personal versions bind a missing target before an account switch" {
  let account = Ref(13)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items/WXYZ2345") =>
          keyed_record(
            conn,
            headers,
            account.val,
            17,
            { "itemType": "journalArticle", "title": "Witness" },
            key="WXYZ2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Get, "/api/users/13/items/ABCD2345") =>
          if account.val == 13 {
            conn.send_response(404, "Missing", extra_headers=headers)
          } else {
            conn.send_response(400, "Wrong account", extra_headers=headers)
          }
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ => fail("unexpected request to switched account")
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
          item_type="journalArticle",
        )
      assert_eq(preview.actual_library, Some(13L))
      assert_true(
        requests.contains(
          (Get, "/api/users/13/items?includeTrashed=1&format=versions"),
        ),
      )
      let grant = client.authorize("Fixture")
      let n = requests.length()
      account.val = 14
      let op = preview.operation()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ http_status: Some(400), .. }) => ()
        e => raise e
      } noraise {
        _ => fail("account switch cannot proceed")
      }
      assert_false(op.report().dispatched)
      assert_true(
        requests[n:]
        .iter()
        .all(row => row.0 is Get && !row.1.has_prefix("/api/users/0/")),
      )
    },
  )
}

///|
async test "nonempty table after authorization invalidates an unanchored missing personal plan" {
  let authorized = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items/WXYZ2345") =>
          keyed_record(
            conn,
            headers,
            13,
            17,
            { "itemType": "journalArticle", "title": "Witness" },
            key="WXYZ2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(
            conn,
            headers,
            17,
            if authorized.val {
              { "WXYZ2345": 17 }
            } else {
              {}
            },
          )
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
        (Post, "/api/local/authorize") => {
          authorized.val = true
          keyed_grant(conn, headers)
        }
        (Patch, "/api/users/0/items/ABCD2345") => {
          ignore(conn.read_all())
          headers["Last-Modified-Version"] = "18"
          conn.send_response(204, "No content", extra_headers=headers)
        }
        _ => fail("unexpected keyed request")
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
          item_type="journalArticle",
        )
      assert_true(preview.actual_library is None)
      let grant = client.authorize("Fixture")
      let op = preview.operation()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("new account evidence requires a new preview")
      }
      assert_false(op.report().dispatched)
      assert_false(requests.iter().any(row => row.0 is Patch))
      assert_true(
        requests.contains(
          (Get, "/api/users/13/items?includeTrashed=1&format=versions"),
        ),
      )
    },
  )
}

///|
async test "nonempty personal versions require a witness detail with the same key and version" {
  for (witness_key, witness_version) in [("WXYZ2345", 16), ("FGHJ2345", 17)] {
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") =>
            conn.send_response(404, "Missing", extra_headers=headers)
          (Get, "/api/users/0/items/WXYZ2345") =>
            keyed_record(
              conn,
              headers,
              13,
              witness_version,
              { "itemType": "journalArticle", "title": "Witness" },
              key=witness_key,
            )
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
            keyed_versions(conn, headers, 17, { "WXYZ2345": 17 })
          _ => fail("invalid witness cannot establish a numeric route")
        }
      },
      (client, requests) => {
        try
          client
          .personal_library()
          .items()
          .patch_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
            item_type="journalArticle",
          )
        catch {
          @zotctl.ClientError(
            {
              reason: @zotctl.Reason::VersionConflict
              | @zotctl.InvalidResponse,
              ..
            },
          ) => ()
          e => raise e
        } noraise {
          _ => fail("witness identity did not match the full table")
        }
        assert_eq(requests.last(), Some((Get, "/api/users/0/items/WXYZ2345")))
      },
    )
  }
}

///|
async test "keyed items reject a detail 404 contradicted by the unfiltered versions table in either library" {
  for
    (is_group, path) in [
      (false, "/api/users/0/items"),
      (true, "/api/groups/42/items"),
    ] {
    with_keyed_fixture(
      (req, conn, headers) => {
        match req.path {
          route if route == path + "/ABCD2345" =>
            conn.send_response(
              404,
              "Hidden recycled record",
              extra_headers=headers,
            )
          route if route == path + "?includeTrashed=1&format=versions" => {
            headers["Last-Modified-Version"] = "17"
            headers["Total-Results"] = "1"
            conn.send_response(200, "Versions", extra_headers=headers)
            conn.text.write("{\"ABCD2345\":17}")
          }
          route if route.has_prefix(path + "?itemKey=") => {
            headers["Last-Modified-Version"] = "17"
            headers["Total-Results"] = "0"
            conn.send_response(200, "Filtered", extra_headers=headers)
            conn.text.write("{}")
          }
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        let items = if is_group {
          client.group_library(@zotctl.GroupId::parse("42")).items()
        } else {
          client.personal_library().items()
        }
        let key = @zotctl.ItemKey::parse("ABCD2345")
        try
          items.patch_or_create(
            key,
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"Replacement\"}"),
            item_type="journalArticle",
          )
        catch {
          @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
            ()
          e => raise e
        } noraise {
          _ => fail("expected evidence of a hidden key to stop preview")
        }
        assert_true(
          requests.contains((Get, path + "?includeTrashed=1&format=versions")),
        )
        assert_true(
          requests
          .iter()
          .all(row => row.0 is Get && !row.1.contains("itemKey=")),
        )
      },
    )
  }
}

///|
async test "keyed items reject an incomplete versions table instead of treating the key as absent" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") => {
          headers["Last-Modified-Version"] = "17"
          headers["Total-Results"] = "1"
          conn.send_response(200, "Truncated versions", extra_headers=headers)
          conn.text.write("{}")
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"Replacement\"}"),
          item_type="journalArticle",
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.InvalidResponse, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("incomplete version map is not absence evidence")
      }
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "typed PATCH rejects clear-only actual wire data on an existing item" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 13, 17, {
            "itemType": "journalArticle",
            "title": "Original",
            "DOI": "10.1000/old",
          })
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"DOI\":null}"),
          item_type="journalArticle",
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("typed clear-only PATCH could recreate a blank item")
      }
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "typed PATCH cannot use an unchanged title as creation content" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 13, 17, {
            "itemType": "journalArticle",
            "title": "Original",
            "DOI": "10.1000/old",
          })
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"Original\",\"DOI\":null}"),
          item_type="journalArticle",
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("unchanged title is not sent when clearing DOI")
      }
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "keyed PUT stops before grant use when a changed collection snapshot drifts" {
  let collection_name = Ref("Before")
  let collection_reads = Ref(0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/42/items/ABCD2345") =>
          keyed_record(
            conn,
            headers,
            42,
            17,
            {
              "itemType": "journalArticle",
              "title": "Original",
              "collections": [],
            },
            group=true,
          )
        (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Get, "/api/groups/42/collections/CLLK2345") => {
          collection_reads.val += 1
          headers["Last-Modified-Version"] = "9"
          conn.send_response(200, "Collection", extra_headers=headers)
          let row : Json = {
            "key": "CLLK2345",
            "version": 9,
            "library": { "type": "group", "id": 42 },
            "data": { "name": collection_name.val, "parentCollection": false },
          }
          conn.text.write(row.stringify())
        }
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("42"))
        .items()
        .put_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemReplacementAndCreation,
          @zotctl.NewItem::journal_article({
            "title": "Replacement",
            "collections": ["CLLK2345"],
          }),
        )
      assert_eq(collection_reads.val, 1)
      collection_name.val = "Drifted"
      let op = plan.operation()
      let grant = client.authorize("Fixture")
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("changed collection evidence must stop dispatch")
      }
      assert_false(op.report().dispatched)
      assert_eq(collection_reads.val, 2)
      assert_false(requests.iter().any(row => row.0 is Put))
    },
  )
}

///|
async test "an ambiguous instance on detail 404 is invalid, not a different known instance or absence" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") => {
          // HTTP combines repeated instance header values into this form.
          headers["Zotero-Server-ID"] = "keyed-fixture,keyed-fixture"
          conn.send_response(404, "Ambiguous", extra_headers=headers)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          item_type="journalArticle",
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.InvalidResponse, .. }) => ()
        @zotctl.ClientError({ reason: @zotctl.InstanceChanged, .. }) =>
          fail("duplicate header is not a uniquely different instance")
        e => raise e
      } noraise {
        _ => fail("uncertain 404 cannot authorize planning a creation")
      }
      assert_true(requests.last() is Some((Get, "/api/users/0/items/ABCD2345")))
    },
  )
}

///|
async test "anchored library version regression stops without a keyed write" {
  let clock = Ref(23)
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
          keyed_versions(conn, headers, clock.val, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("42")).items()
      let plan = items.patch_or_create(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.AllowItemCreation,
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
      clock.val = 20
      let op = plan.operation()
      let grant = client.authorize("Fixture")
      try op.submit(grant~) catch {
        @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
          ()
        e => raise e
      } noraise {
        _ => fail("regressed anchored evidence must stop dispatch")
      }
      assert_false(op.report().dispatched)
      assert_false(requests.iter().any(row => row.0 is Patch))
    },
  )
}

///|
async test "collection evidence anchors a missing personal PUT to its positive user ID" {
  let created = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (
          Get,
          "/api/users/0/items?includeTrashed=1&format=versions"
          | "/api/users/13/items?includeTrashed=1&format=versions",
        ) => keyed_versions(conn, headers, 17, {})
        (
          Get,
          "/api/users/0/collections/CLLK2345"
          | "/api/users/13/collections/CLLK2345",
        ) => {
          headers["Last-Modified-Version"] = "12"
          conn.send_response(200, "Collection", extra_headers=headers)
          let row : Json = {
            "key": "CLLK2345",
            "version": 12,
            "library": { "type": "user", "id": 13 },
            "data": { "name": "Fixture collection", "parentCollection": false },
          }
          conn.text.write(row.stringify())
        }
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Put, "/api/users/13/items/ABCD2345") => {
          assert_false(created.val)
          assert_eq(@json.parse(conn.text.read_all()), {
            "itemType": "journalArticle",
            "title": "Replacement",
            "version": 0,
            "creators": [],
            "collections": ["CLLK2345"],
            "tags": [],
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
      let items = client.personal_library().items()
      let plan = items.put_or_create(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.AllowItemReplacementAndCreation,
        @zotctl.NewItem::journal_article({
          "title": "Replacement",
          "collections": ["CLLK2345"],
        }),
      )
      assert_eq(plan.actual_library, Some(13L))
      assert_true(
        requests.contains(
          (Get, "/api/users/13/items?includeTrashed=1&format=versions"),
        ),
      )
      let checked = requests.length()
      let grant = client.authorize("Fixture")
      assert_true(
        plan.operation().submit(grant~).outcome is @zotctl.Completed(_),
      )
      assert_true(
        requests[checked:].iter().all(row => !row.1.has_prefix("/api/users/0/")),
      )
      assert_eq(requests.iter().filter(row => row.0 is Put).count(), 1)
    },
  )
}

///|
async test "unchanged PATCH revalidates with zero grants and zero writes" {
  let details = Ref(0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") => {
          details.val += 1
          keyed_record(conn, headers, 13, 17, {
            "itemType": "journalArticle",
            "title": "Old",
          })
        }
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"Old\"}"),
          item_type="journalArticle",
        )
      assert_false(plan.may_create)
      assert_eq(plan.changes, {})
      let report = plan.operation().submit()
      assert_true(report.outcome is @zotctl.KeyedItemOutcome::Unchanged)
      assert_false(report.dispatched)
      assert_eq(details.val, 2)
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "malformed unfiltered versions cannot establish keyed absence" {
  for
    body in [
      "{\"WXYZ2345\":17,\"WXYZ2345\":17}", "{\"bad\":17}", "{\"WXYZ2345\":16.5}",
      "{\"WXYZ2345\":18}",
    ] {
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") =>
            conn.send_response(404, "Missing", extra_headers=headers)
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") => {
            headers["Last-Modified-Version"] = "17"
            headers["Total-Results"] = "1"
            conn.send_response(200, "Versions", extra_headers=headers)
            conn.text.write(body)
          }
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        try
          client
          .personal_library()
          .items()
          .patch_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
            item_type="journalArticle",
          )
        catch {
          @zotctl.ClientError({ reason: @zotctl.InvalidResponse, .. }) => ()
          e => raise e
        } noraise {
          _ => fail("malformed versions are not absence evidence")
        }
        assert_true(requests.iter().all(row => row.0 is Get))
      },
    )
  }
}

///|
async test "a missing key cannot be planned against an unavailable group library" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (
          Get,
          "/api/groups/42/items/ABCD2345"
          | "/api/groups/42/items?includeTrashed=1&format=versions",
        ) => conn.send_response(404, "Group gone", extra_headers=headers)
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .group_library(@zotctl.GroupId::parse("42"))
        .items()
        .put_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemReplacementAndCreation,
          @zotctl.NewItem::journal_article({ "title": "New" }),
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.NotFound, .. }) => ()
        e => raise e
      } noraise {
        _ => fail("an unavailable group is not an empty library")
      }
      assert_true(
        requests.last()
        is Some((Get, "/api/groups/42/items?includeTrashed=1&format=versions")),
      )
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "replacement rejects an existing wrong type, recycled item, or protected data" {
  let originals : Array[Json] = [
    { "itemType": "book", "title": "Old" },
    { "itemType": "journalArticle", "title": "Old", "deleted": true },
    {
      "itemType": "journalArticle",
      "title": "Old",
      "extra": "Fixture metadata",
    },
    {
      "itemType": "journalArticle",
      "title": "Old",
      "relations": { "dc:relation": ["fixture"] },
    },
    { "itemType": "journalArticle", "title": "Old", "inPublications": true },
    {
      "itemType": "journalArticle",
      "title": "Old",
      "otherField": "Unknown data",
    },
  ]
  for original in originals {
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") =>
            keyed_record(conn, headers, 13, 17, original)
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        try
          client
          .personal_library()
          .items()
          .put_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemReplacementAndCreation,
            @zotctl.NewItem::journal_article({ "title": "New" }),
          )
        catch {
          @zotctl.ClientError({ reason: @zotctl.InputError, .. }) => ()
          e => raise e
        } noraise {
          _ => fail("unsafe bibliography cannot be replaced")
        }
        assert_true(requests.iter().all(row => row.0 is Get))
      },
    )
  }
}

///|
async test "missing PATCH needs an explicit type in addition to creation consent" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          conn.send_response(404, "Missing", extra_headers=headers)
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, {})
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
        )
      catch {
        @zotctl.ClientError({ reason: @zotctl.InputError, .. }) => ()
        e => raise e
      } noraise {
        _ =>
          fail("creation consent does not substitute for a bibliography type")
      }
      assert_true(requests.iter().all(row => row.0 is Get))
    },
  )
}

///|
async test "pinned personal preflight never falls back to a different user" {
  let changed = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, if changed.val { 14 } else { 13 }, 17, {
            "itemType": "journalArticle",
            "title": "Old",
          })
        (Get, "/api/users/13/items/ABCD2345") =>
          conn.send_response(400, "User changed", extra_headers=headers)
        (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 17, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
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
      changed.val = true
      let before = requests.length()
      let op = preview.operation()
      try op.submit(grant~) catch {
        @zotctl.ClientError({ http_status: Some(400), .. }) => ()
        e => raise e
      } noraise {
        _ => fail("the old user route cannot be rebound")
      }
      assert_false(op.report().dispatched)
      assert_true(
        requests[before:]
        .iter()
        .all(row => row.0 is Get && !row.1.has_prefix("/api/users/0/")),
      )
    },
  )
}

///|
async test "either direction of keyed existence drift before dispatch requires a fresh preview" {
  for existed in [false, true] {
    let present = Ref(existed)
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/groups/42/items/ABCD2345") =>
            if present.val {
              keyed_record(
                conn,
                headers,
                42,
                17,
                { "itemType": "journalArticle", "title": "Old" },
                group=true,
              )
            } else {
              conn.send_response(404, "Missing", extra_headers=headers)
            }
          (Get, "/api/groups/42/items?includeTrashed=1&format=versions") =>
            keyed_versions(
              conn,
              headers,
              17,
              if present.val {
                { "ABCD2345": 17 }
              } else {
                {}
              },
            )
          (Post, "/api/local/authorize") => keyed_grant(conn, headers)
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        let items = client.group_library(@zotctl.GroupId::parse("42")).items()
        let plan = items.patch_or_create(
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.AllowItemCreation,
          @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          item_type="journalArticle",
        )
        let grant = client.authorize("Fixture")
        present.val = !existed
        let op = plan.operation()
        try op.submit(grant~) catch {
          @zotctl.ClientError({ reason: @zotctl.Reason::VersionConflict, .. }) =>
            ()
          e => raise e
        } noraise {
          _ => fail("existence transition invalidates preview")
        }
        assert_false(op.report().dispatched)
        assert_false(requests.iter().any(row => row.0 is Patch))
      },
    )
  }
}
