///|
async test "Items::delete binds a direct note to the positive personal route without authorization" {
  with_keyed_fixture(
    (req, conn, headers) => {
      let note : Json = {
        "itemType": "note",
        "deleted": true,
        "note": "PRIVATE",
      }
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
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(plan.personal_user_id, Some(7L))
      assert_eq(plan.library_version.0, 19L)
      assert_false(plan.batch)
      assert_eq(plan.entries[0].version.0, 17L)
      assert_eq(plan.roots[0].0, "ABCD2345")
      assert_eq(plan.impact[0].item_type, "note")
      assert_true(plan.impact[0].directly_deleted)
      assert_eq(
        requests
        .iter()
        .filter(pair => pair.1.has_suffix("format=versions"))
        .count(),
        2,
      )
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "Items::delete includes visible embedded images and annotations outside direct trash" {
  let book : Json = { "itemType": "book", "deleted": true }
  let note : Json = { "itemType": "note", "parentItem": "ABCD2345" }
  let pdf : Json = {
    "itemType": "attachment",
    "parentItem": "ABCD2345",
    "linkMode": "imported_file",
    "contentType": "application/pdf",
  }
  let image : Json = {
    "itemType": "attachment",
    "parentItem": "NATE2345",
    "linkMode": "embedded_image",
  }
  let annotation : Json = { "itemType": "annotation", "parentItem": "FILE2345" }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, book, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {
            "ABCD2345": 17,
            "NATE2345": 16,
            "FILE2345": 15,
            "IMAG2345": 14,
            "MARK2345": 13,
          })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("IMAG2345", 14, image, group=true),
            delete_fixture_row("NATE2345", 16, note, group=true),
            delete_fixture_row("MARK2345", 13, annotation, group=true),
            delete_fixture_row("ABCD2345", 17, book, group=true),
            delete_fixture_row("FILE2345", 15, pdf, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(plan.personal_user_id, None)
      let impact = Map::from_iter(
        plan.impact
        .iter()
        .map(row => {
          (row.key.0, (row.item_type, row.directly_deleted, row.root.0))
        }),
      )
      assert_eq(impact.length(), 5)
      assert_eq(impact.get("MARK2345"), Some(("annotation", false, "ABCD2345")))
      assert_eq(impact.get("IMAG2345"), Some(("attachment", false, "ABCD2345")))
    },
  )
}

///|
async test "Items::delete_many preserves original inputs when a duplicate and child collapse to one root" {
  let book : Json = { "itemType": "book", "deleted": true }
  let note : Json = {
    "itemType": "note",
    "deleted": 1,
    "parentItem": "ABCD2345",
  }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, book, group=true)
        (Get, "/api/groups/7/items/NATE2345") =>
          keyed_record(conn, headers, 7, 16, note, group=true, key="NATE2345")
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "NATE2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("NATE2345", 16, note, group=true),
            delete_fixture_row("ABCD2345", 17, book, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .delete_many([
          @zotctl.ItemKey::parse("NATE2345"),
          @zotctl.ItemKey::parse("ABCD2345"),
          @zotctl.ItemKey::parse("NATE2345"),
        ])
      assert_true(plan.batch)
      assert_eq(plan.roots.iter().map(key => key.0).to_array(), ["ABCD2345"])
      assert_eq(
        plan.entries
        .iter()
        .map(row => (row.index, row.key.0, row.root.0, row.duplicate_of))
        .to_array(),
        [
          (0, "NATE2345", "ABCD2345", None),
          (1, "ABCD2345", "ABCD2345", None),
          (2, "NATE2345", "ABCD2345", Some(0)),
        ],
      )
    },
  )
}

///|
async test "Items::delete_many rejects a directly deleted embedded image even with its note selected" {
  let note : Json = { "itemType": "note", "deleted": true }
  let image : Json = {
    "itemType": "attachment",
    "parentItem": "NATE2345",
    "linkMode": "embedded_image",
    "deleted": true,
  }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true, key="NATE2345")
        (Get, "/api/groups/7/items/IMAG2345") =>
          keyed_record(conn, headers, 7, 16, image, group=true, key="IMAG2345")
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "NATE2345": 17, "IMAG2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("NATE2345", 17, note, group=true),
            delete_fixture_row("IMAG2345", 16, image, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let failure = expect_failure(() => {
        ignore(
          items.delete_many([
            @zotctl.ItemKey::parse("NATE2345"),
            @zotctl.ItemKey::parse("IMAG2345"),
          ]),
        )
      })
      assert_true(failure.reason is InputError)
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "Items::delete rejects cascade with missing descendant attachment mode" {
  let book : Json = { "itemType": "book", "deleted": true }
  let attachment : Json = { "itemType": "attachment", "parentItem": "ABCD2345" }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, book, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "FILE2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, book, group=true),
            delete_fixture_row("FILE2345", 16, attachment, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => {
          ignore(items.delete(@zotctl.ItemKey::parse("ABCD2345")))
        }).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::delete rejects contradictory instance headers on the full object witness" {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) => {
          headers["Zotero-Server-ID"] = "keyed-fixture, other-instance"
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
          ])
        }
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => {
          ignore(items.delete(@zotctl.ItemKey::parse("ABCD2345")))
        }).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "TrashDeleteOperation keeps an anonymous personal library preview-only" {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, note)
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (
          Get,
          "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, id=0),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .delete(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(plan.personal_user_id, Some(0L))
      let read_count = requests.length()
      let op = plan.operation()
      let failure = expect_failure(() => {
        ignore(
          op.submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("must not authorize")
          }),
        )
      })
      assert_true(failure.reason is LibraryMismatch && op.report() is None)
      assert_eq(requests.length(), read_count)
    },
  )
}

///|
async test "Items::delete rejects unmarked items even when a parent is directly trashed" {
  let trashed_parent : Json = { "itemType": "book", "deleted": true }
  let inherited : Json = { "itemType": "note", "parentItem": "ABCD2345" }
  let active : Json = { "itemType": "note", "deleted": false }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/NATE2345") =>
          keyed_record(
            conn,
            headers,
            7,
            16,
            inherited,
            group=true,
            key="NATE2345",
          )
        (Get, "/api/groups/7/items/KEEP2345") =>
          keyed_record(conn, headers, 7, 15, active, group=true, key="KEEP2345")
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {
            "ABCD2345": 17,
            "NATE2345": 16,
            "KEEP2345": 15,
          })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, trashed_parent, group=true),
            delete_fixture_row("NATE2345", 16, inherited, group=true),
            delete_fixture_row("KEEP2345", 15, active, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      for key in ["NATE2345", "KEEP2345"] {
        assert_true(
          expect_failure(() => ignore(items.delete(@zotctl.ItemKey::parse(key)))).reason
          is InputError,
        )
      }
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "Items::delete cannot resolve a missing target using the same key in another library" {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          conn.send_response(404, "Not found", extra_headers=headers)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {})
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) => delete_fixture_page(conn, headers, 19, [])
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note)
        (Get, "/api/users/7/items/ABCD2345") =>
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
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      assert_eq(
        client.personal_library().items().delete(key).entries[0].key.0,
        key.0,
      )
      let before = requests.length()
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.delete(key))).reason is NotFound,
      )
      assert_true(
        requests[before:]
        .iter()
        .all(pair => pair.0 is Get && pair.1.has_prefix("/api/groups/7/")),
      )
    },
  )
}

///|
async test "Items::delete cannot exclude an orphaned visible item from the planned cascade" {
  let root : Json = { "itemType": "book", "deleted": true }
  let orphan : Json = { "itemType": "annotation", "parentItem": "FILE2345" }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, root, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "MARK2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, root, group=true),
            delete_fixture_row("MARK2345", 16, orphan, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => {
          ignore(items.delete(@zotctl.ItemKey::parse("ABCD2345")))
        }).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::delete refuses disagreement between the two complete version witnesses" {
  let note : Json = { "itemType": "note", "deleted": true }
  let witnesses = Ref(0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") => {
          witnesses.val += 1
          let other = if witnesses.val == 1 { "KEEP2345" } else { "ELSE2345" }
          keyed_versions(
            conn,
            headers,
            19,
            Map([("ABCD2345", Json::number(17)), (other, Json::number(16))]),
          )
        }
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
            delete_fixture_row(
              "KEEP2345",
              16,
              { "itemType": "book" },
              group=true,
            ),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => {
          ignore(items.delete(@zotctl.ItemKey::parse("ABCD2345")))
        }).reason
        is VersionConflict,
      )
      assert_eq(witnesses.val, 2)
    },
  )
}

///|
async test "Items::delete blocks when a visible mandatory child lacks a parent key" {
  for
    child in [
      ({ "itemType": "attachment", "linkMode": "embedded_image" } : Json),
      { "itemType": "annotation" },
    ] {
    expect_invalid_delete_relationship(child)
  }
}

///|
async test "Items::delete blocks a visible attachment missing both parentItem and linkMode" {
  expect_invalid_delete_relationship({ "itemType": "attachment" })
}

///|
async test "Items::delete blocks an unparented attachment with an illegal linkMode" {
  for mode in ["unsupported_mode", "linked_file"] {
    expect_invalid_delete_relationship({
      "itemType": "attachment",
      "linkMode": mode,
    })
  }
}

///|
async fn expect_invalid_delete_relationship(child : Json) -> Unit {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "FILE2345": 16 })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
            delete_fixture_row("FILE2345", 16, child, group=true),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let failure = expect_failure(() => {
        ignore(
          items
          .delete(@zotctl.ItemKey::parse("ABCD2345"))
          .operation()
          .submit(accept=AcceptPermanentCascade, authorize=() => {
            fail("must not authorize with invalid relationship evidence")
          }),
        )
      })
      assert_true(failure.reason is InvalidResponse)
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "Items::delete blocks a disconnected visible ancestor cycle" {
  let note : Json = { "itemType": "note", "deleted": true }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, note, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {
            "ABCD2345": 17,
            "NATE2345": 16,
            "FILE2345": 15,
          })
        (
          Get,
          "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        ) =>
          delete_fixture_page(conn, headers, 19, [
            delete_fixture_row("ABCD2345", 17, note, group=true),
            delete_fixture_row(
              "NATE2345",
              16,
              { "itemType": "note", "parentItem": "FILE2345" },
              group=true,
            ),
            delete_fixture_row(
              "FILE2345",
              15,
              {
                "itemType": "attachment",
                "linkMode": "embedded_image",
                "parentItem": "NATE2345",
              },
              group=true,
            ),
          ])
        _ => fail("unexpected request: \{req.path}")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let failure = expect_failure(() => {
        ignore(items.delete(@zotctl.ItemKey::parse("ABCD2345")))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
fn delete_fixture_row(
  key : String,
  version : Int32,
  data : Json,
  group~ : Bool = false,
  id~ : Int32 = 7,
) -> Json {
  {
    "key": key,
    "version": version,
    "library": { "type": if group { "group" } else { "user" }, "id": id },
    "data": data,
  }
}

///|
async fn delete_fixture_page(
  conn : @http.ServerConnection,
  headers : @http.Headers,
  version : Int32,
  rows : Array[Json],
) -> Unit {
  headers["Last-Modified-Version"] = version.to_string()
  headers["Total-Results"] = rows.length().to_string()
  conn.send_response(200, "Items", extra_headers=headers)
  conn.text.write(Json::array(rows).stringify())
}
