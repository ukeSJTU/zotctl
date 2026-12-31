///|
async test "group stored attachment uses native metadata handling without a settings or file request" {
  let before : Json = {
    "itemType": "attachment",
    "linkMode": "imported_file",
    "filename": "Fixture.pdf",
    "contentType": "application/pdf",
    "charset": "",
    "note": "<p>Retained</p>",
    "tags": [],
    "collections": [],
    "relations": {},
    "mtime": 27,
    "md5": "0123456789abcdef0123456789abcdef",
  }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, before, group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/groups/7/items") => {
          assert_eq(@json.parse(conn.text.read_all()), [
            { "key": "ABCD2345", "version": 17, "deleted": true },
          ])
          guard before is Object(fields) else { fail("expected data") }
          let after = fields.copy()
          after["deleted"] = Json::boolean(true)
          headers["Last-Modified-Version"] = "20"
          conn.send_response(200, "Saved", extra_headers=headers)
          let receipt : Json = {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 20,
                "library": { "type": "group", "id": 7 },
                "meta": { "lastModifiedByUser": { "id": 42 } },
                "data": Json::object(after),
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("must not touch settings or files: \{req.path}")
      }
    },
    (client, requests) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(plan.entries[0].item_type, "attachment")
      assert_true(plan.entries[0].native_group_attachment_last_read_possible)
      let report = plan.operation().submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Updated(_))
      assert_eq(requests.iter().filter(pair => pair.0 is Post).to_array(), [
        (Post, "/api/local/authorize"),
        (Post, "/api/groups/7/items"),
      ])
    },
  )
}

///|
async test "unsupported attachment mode combinations are rejected even if already trashed" {
  let fixtures : Array[Json] = [
    {
      "itemType": "attachment",
      "linkMode": "linked_file",
      "path": "attachments:fixture.pdf",
      "deleted": true,
    },
    {
      "itemType": "attachment",
      "linkMode": "imported_url",
      "filename": "../private.pdf",
      "deleted": true,
    },
    {
      "itemType": "attachment",
      "linkMode": "linked_url",
      "url": "https://fixture.invalid/",
      "filename": "private.pdf",
      "deleted": true,
    },
    { "itemType": "attachment", "linkMode": "embedded_image", "deleted": true },
    { "itemType": "annotation", "deleted": true },
  ]
  let selected = Ref(0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, fixtures[selected.val], group=true)
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unsafe preflight must not dispatch")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      for pos in 0..<fixtures.length() {
        selected.val = pos
        try items.trash(@zotctl.ItemKey::parse("ABCD2345")) catch {
          @zotctl.ClientError(f) => assert_true(f.reason is InputError)
          e => raise e
        } noraise {
          _ => fail("unsupported record accepted at fixture \{pos}")
        }
      }
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "an ordinary linked URL can be trashed without reading its remote address" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(
            conn,
            headers,
            7,
            17,
            {
              "itemType": "attachment",
              "linkMode": "linked_url",
              "url": "https://fixture.invalid/article",
              "contentType": "text/html",
              "charset": "",
              "tags": [],
              "collections": [],
              "relations": {},
            },
            group=true,
          )
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unexpected read in linked URL preview")
      }
    },
    (client, _) => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      assert_true(plan.entries[0].disposition is ChangeDirectFlag)
      assert_false(plan.entries[0].native_group_attachment_last_read_possible)
    },
  )
}

///|
async test "restoring a linked file with an unproved base directory stays unknown" {
  let before : Json = {
    "itemType": "attachment",
    "linkMode": "linked_file",
    "path": "attachments:sub/Fixture.pdf",
    "contentType": "application/pdf",
    "charset": "",
    "tags": [],
    "collections": [],
    "relations": {},
    "deleted": true,
  }
  let saved : Ref[Json?] = Ref(None)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          match saved.val {
            Some(data) => keyed_record(conn, headers, 0, 20, data)
            None => keyed_record(conn, headers, 0, 17, before)
          }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          assert_eq(@json.parse(conn.text.read_all()), [
            { "key": "ABCD2345", "version": 17, "deleted": false },
          ])
          guard before is Object(fields) else { fail("expected data") }
          let after = fields.copy()
          after["path"] = Json::string(
            if @path.sep == '\\' {
              "C:\\synthetic-base\\sub\\Fixture.pdf"
            } else {
              "/synthetic-base/sub/Fixture.pdf"
            },
          )
          after.remove("deleted")
          assert_true(saved.val is None)
          saved.val = Some(Json::object(after))
          headers["Last-Modified-Version"] = "20"
          conn.send_response(200, "Saved", extra_headers=headers)
          let receipt : Json = {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 20,
                "library": { "type": "user", "id": 0 },
                "data": Json::object(after),
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("must not access files to compare link paths")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .restore(@zotctl.ItemKey::parse("ABCD2345"))
      let report = plan.operation().submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(
        report.entries[0].check is Current(v, true, false) && v.0 == 20L,
      )
      assert_eq(
        requests
        .iter()
        .filter(pair => pair == (Post, "/api/users/0/items"))
        .count(),
        1,
      )
    },
  )
}
