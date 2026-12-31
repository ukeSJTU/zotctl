///|
async test "trash preview binds a live note without requesting authorization" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "note": "<p>Private note</p>",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unexpected trash preview request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = client.personal_library().items().trash(key)
      assert_eq(plan.library_version.0, 19L)
      let entry = plan.entries[0]
      assert_eq(entry.index, 0)
      assert_eq(entry.key.0, key.0)
      assert_eq(entry.original_version.0, 17L)
      assert_eq(entry.item_type, "note")
      assert_false(entry.was_deleted)
      assert_true(entry.will_be_deleted)
      assert_true(entry.disposition is ChangeDirectFlag)
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "trash_many uses the first input position of each key" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/0/items/EFGH2345") => {
          let key = if req.path.has_suffix("ABCD2345") {
            "ABCD2345"
          } else {
            "EFGH2345"
          }
          keyed_record(
            conn,
            headers,
            0,
            17,
            {
              "itemType": "note",
              "note": "<p>Note</p>",
              "tags": [],
              "collections": [],
              "relations": {},
            },
            key~,
          )
        }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "EFGH2345": 17 })
        _ => fail("unexpected batch preview request: \{req.path}")
      }
    },
    (client, _) => {
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("EFGH2345")
      let plan = client.personal_library().items().trash_many([a, a, b])
      assert_eq(
        plan.entries.iter().map(row => (row.index, row.key.0)).to_array(),
        [(0, "ABCD2345"), (2, "EFGH2345")],
      )
    },
  )
}

///|
async test "an empty Zotero note can be trashed when its body is omitted" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unexpected empty note request")
      }
    },
    (client, _) => {
      let plan = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      assert_true(plan.entries[0].disposition is ChangeDirectFlag)
    },
  )
}

///|
async test "trash preflight rejects duplicate direct collections on an otherwise valid note" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "note": "<p>Keep</p>",
            "tags": [],
            "collections": ["COLL2345", "COLL2345"],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unsafe replay should not trigger further actions")
      }
    },
    (client, requests) => {
      try
        client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      catch {
        @zotctl.ClientError(f) => assert_true(f.reason is InputError)
        e => raise e
      } noraise {
        _ => fail("duplicate direct collections are not stable on replay")
      }
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "trash can preview a group bibliography bound to runtime schema" {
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
              "itemType": "journalArticle",
              "title": "Fixture article",
              "DOI": "10.1000/retained",
              "creators": [{ "creatorType": "author", "name": "Fixture Lab" }],
              "tags": [],
              "collections": [],
              "relations": {},
            },
            group=true,
          )
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("unexpected group bibliography request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .trash(key)
      assert_true(plan.library is Group(id) && id.0 == 7L)
      assert_eq(plan.entries[0].item_type, "journalArticle")
      assert_true(requests.iter().any(pair => pair == (Get, "/api/schema")))
    },
  )
}

///|
async test "trash then restore sends only the original key version and direct flag" {
  let version = Ref(17)
  let deleted = Ref(false)
  fn data() -> Json {
    let payload = {
      "itemType": Json::string("note"),
      "note": Json::string("<p>Retain me</p>"),
      "tags": Json::array([]),
      "collections": Json::array([]),
      "relations": Json::object(Map([])),
    }
    if deleted.val {
      payload["deleted"] = Json::boolean(true)
    }
    Json::object(payload)
  }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, version.val, data())
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, version.val, { "ABCD2345": version.val })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/7/items") => {
          let bytes = conn.read_all()
          assert_eq(
            req.headers.get("Content-Length"),
            Some(bytes.length().to_string()),
          )
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(req.headers.get("Zotero-Server-ID"), Some("keyed-fixture"))
          assert_eq(
            req.headers.get("Zotero-API-Key"),
            Some("SyntheticKeyedGrant"),
          )
          assert_eq(@json.parse(@utf8.decode(bytes)), [
            {
              "key": "ABCD2345",
              "version": version.val,
              "deleted": !deleted.val,
            },
          ])
          deleted.val = !deleted.val
          version.val += 1
          headers["Last-Modified-Version"] = version.val.to_string()
          conn.send_response(200, "Saved", extra_headers=headers)
          let receipt : Json = {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": version.val,
                "library": { "type": "user", "id": 7 },
                "data": data(),
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected trash/restore request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let items = client.personal_library().items()
      let trash = items.trash(key)
      let sent = trash.operation().submit(grant=client.authorize("Fixture"))
      assert_true(sent.dispatched)
      assert_true(sent.entries[0].outcome is Updated(v) && v.0 == 18L)
      assert_true(
        items.get(key).raw
        is {
          "data": { "deleted": True, "note": String("<p>Retain me</p>"), .. },
          ..
        },
      )
      let restore = items.restore(key)
      let sent = restore.operation().submit(grant=client.authorize("Fixture"))
      assert_true(sent.entries[0].outcome is Updated(v) && v.0 == 19L)
      assert_true(
        items.get(key).raw
        is {
          "data": { "deleted"? : None, "note": String("<p>Retain me</p>"), .. },
          ..
        },
      )
      assert_eq(
        requests
        .iter()
        .filter(pair => pair.0 is Post && pair.1 == "/api/users/7/items")
        .to_array()
        .length(),
        2,
      )
    },
  )
}

///|
async test "restore recognizes native removal of only a self dc:replaces relation" {
  let before : Json = {
    "itemType": "note",
    "note": "<p>Retained</p>",
    "tags": [],
    "collections": [],
    "relations": {
      "dc:replaces": [
        "http://zotero.org/groups/7/items/ABCD2345", "http://zotero.org/groups/7/items/ZZZZ2345",
      ],
      "dc:relation": "http://zotero.org/groups/7/items/EFGH2345",
    },
    "deleted": true,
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
            { "key": "ABCD2345", "version": 17, "deleted": false },
          ])
          let after : Json = {
            "itemType": "note",
            "note": "<p>Retained</p>",
            "tags": [],
            "collections": [],
            "relations": {
              "dc:replaces": "http://zotero.org/groups/7/items/ZZZZ2345",
              "dc:relation": "http://zotero.org/groups/7/items/EFGH2345",
            },
          }
          let receipt : Json = {
            "successful": {
              "0": {
                "key": "ABCD2345",
                "version": 20,
                "library": { "type": "group", "id": 7 },
                "data": after,
              },
            },
            "success": { "0": "ABCD2345" },
            "unchanged": {},
            "failed": {},
          }
          headers["Last-Modified-Version"] = "20"
          conn.send_response(200, "Saved", extra_headers=headers)
          conn.text.write(receipt.stringify())
        }
        _ => fail("restore must not issue a separate relation write")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let op = items.restore(@zotctl.ItemKey::parse("ABCD2345")).operation()
      assert_true(
        op.submit(grant=client.authorize("Fixture")).entries[0].outcome
        is Updated(_),
      )
    },
  )
}

///|
async test "a grant-colliding write response keeps both the report and recovery cooldown private" {
  let url = Ref("")
  let posted = Ref(false)
  with_keyed_fixture(
    observe_url=value => url.val = value,
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") => {
          assert_false(posted.val)
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers, key="88")
        (Post, "/api/users/0/items") => {
          assert_false(posted.val)
          posted.val = true
          ignore(conn.read_all())
          headers["Retry-After"] = "88"
          conn.send_response(503, "Rate limited", extra_headers=headers)
        }
        _ => fail("cooldown should prevent follow-up requests")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      let row = op.submit(grant=client.authorize("Fixture")).entries[0]
      assert_true(
        row.outcome is Unknown(f) &&
        f.http_status == Some(503) &&
        f.retry_after_seconds is None,
      )
      assert_true(row.check is CheckFailed(f) && f.retry_after_seconds is None)
      assert_eq(requests[requests.length() - 1], (Post, "/api/users/0/items"))
      let count = requests.length()
      try @zotctl.Client::new(base_url=url.val).server_info() catch {
        @zotctl.ClientError(f) => assert_eq(f.retry_after_seconds, None)
        e => raise e
      } noraise {
        _ => fail("cooldown must remain in force")
      }
      assert_eq(requests.length(), count)
    },
  )
}

///|
async test "a grant-colliding revalidation cooldown stays hidden for independent clients of the same service" {
  let authorized = Ref(false)
  let url = Ref("")
  with_keyed_fixture(
    observe_url=value => url.val = value,
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") if authorized.val => {
          headers["Retry-After"] = "77"
          conn.send_response(429, "Rate limited", extra_headers=headers)
        }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => {
          authorized.val = true
          keyed_grant(conn, headers, key="77")
        }
        _ => fail("cooldown must block writes")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      try op.submit(authorize=() => client.authorize("Fixture")) catch {
        @zotctl.ClientError(f) => {
          assert_eq(f.http_status, Some(429))
          assert_eq(f.retry_after_seconds, None)
        }
        e => raise e
      } noraise {
        _ => fail("expected private cooldown")
      }
      assert_false(op.report().dispatched)
      let total = requests.length()
      let independent = @zotctl.Client::new(base_url=url.val)
      try independent.server_info() catch {
        @zotctl.ClientError(f) => assert_eq(f.retry_after_seconds, None)
        e => raise e
      } noraise {
        _ => fail("cooldown must hold across clients")
      }
      assert_eq(requests.length(), total)
    },
  )
}

///|
async test "the final versions read distinguishes same-instance schema drift from invalid headers" {
  for
    (schema, instance) in [
      (Some("45"), "keyed-fixture"),
      (None, "keyed-fixture"),
      (Some("45, 44"), "keyed-fixture"),
      (Some("45"), "other-fixture"),
    ] {
    let reads = Ref(0)
    let posted = Ref(false)
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") =>
            keyed_record(conn, headers, 0, 17, {
              "itemType": "note",
              "tags": [],
              "collections": [],
              "relations": {},
            })
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") => {
            reads.val += 1
            if reads.val >= 4 {
              headers["Zotero-Server-ID"] = instance
              if schema is Some(value) {
                headers["Zotero-Schema-Version"] = value
              } else {
                headers.remove("Zotero-Schema-Version")
              }
            }
            keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
          }
          (Post, "/api/local/authorize") => keyed_grant(conn, headers)
          (Post, "/api/users/0/items") => {
            ignore(conn.read_all())
            posted.val = true
            conn.send_response(
              403,
              "Unexpected dispatch",
              extra_headers=headers,
            )
          }
          _ => fail("unexpected schema drift request")
        }
      },
      (client, _) => {
        let op = client
          .personal_library()
          .items()
          .trash(@zotctl.ItemKey::parse("ABCD2345"))
          .operation()
        try op.submit(grant=client.authorize("Fixture")) catch {
          @zotctl.ClientError(f) =>
            if instance != "keyed-fixture" {
              assert_true(f.reason is InstanceChanged)
            } else if schema == Some("45") {
              assert_true(f.reason is VersionConflict)
            } else {
              assert_true(f.reason is InvalidResponse)
            }
          e => raise e
        } noraise {
          _ => fail("final schema mismatch must stop dispatch")
        }
        assert_false(posted.val)
        assert_eq(reads.val, 4)
      },
    )
  }
}

///|
async test "foreign identity on an unselected parent receipt blocks anonymous checks without discarding a valid write" {
  let posted = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") => {
          assert_false(
            posted.val,
            msg="must not check the anonymous route after identity contradiction",
          )
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "parentItem": "PPPP2345",
            "tags": [],
            "relations": {},
          })
        }
        (Get, "/api/users/0/items/PPPP2345") =>
          keyed_record(
            conn,
            headers,
            0,
            18,
            { "itemType": "journalArticle" },
            key="PPPP2345",
          )
        (Get, "/api/users/0/items/EFGH2345") =>
          keyed_record(
            conn,
            headers,
            0,
            16,
            {
              "itemType": "note",
              "tags": [],
              "collections": [],
              "relations": {},
            },
            key="EFGH2345",
          )
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {
            "ABCD2345": 17,
            "PPPP2345": 18,
            "EFGH2345": 16,
          })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          ignore(conn.read_all())
          posted.val = true
          headers["Last-Modified-Version"] = "21"
          conn.send_response(200, "Saved", extra_headers=headers)
          let receipt : Json = {
            "successful": {
              "0": { "key": "PPPP2345", "library": { "type": "user", "id": 7 } },
              "1": {
                "key": "EFGH2345",
                "version": 21,
                "library": { "type": "user", "id": 0 },
                "data": {
                  "itemType": "note",
                  "tags": [],
                  "collections": [],
                  "relations": {},
                  "deleted": true,
                },
              },
            },
            "success": { "0": "PPPP2345", "1": "EFGH2345" },
            "unchanged": {},
            "failed": {},
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected identity request")
      }
    },
    (client, requests) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let op = client.personal_library().items().trash_many(keys).operation()
      let report = op.submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(
        report.entries[0].check is CheckFailed(f) && f.reason is LibraryMismatch,
      )
      assert_true(report.entries[1].outcome is Updated(v) && v.0 == 21L)
      assert_true(report.stopped is Some(f) && f.reason is LibraryMismatch)
      assert_eq(requests[requests.length() - 1], (Post, "/api/users/0/items"))
    },
  )
}

///|
async test "a contradictory anonymous receipt identity takes precedence over malformed claims and forbids readback" {
  let posted = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/0/items/EFGH2345") => {
          assert_false(
            posted.val,
            msg="anonymous recovery could read the newly logged-in account",
          )
          let key = if req.path.has_suffix("ABCD2345") {
            "ABCD2345"
          } else {
            "EFGH2345"
          }
          keyed_record(
            conn,
            headers,
            0,
            17,
            {
              "itemType": "note",
              "tags": [],
              "collections": [],
              "relations": {},
            },
            key~,
          )
        }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "EFGH2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          assert_eq(@json.parse(conn.text.read_all()), [
            { "key": "ABCD2345", "version": 17, "deleted": true },
            { "key": "EFGH2345", "version": 17, "deleted": true },
          ])
          posted.val = true
          conn.send_response(200, "Saved", extra_headers=headers)
          let receipt : Json = {
            "successful": {
              "99": {
                "key": "ABCD2345",
                "version": 20,
                "library": { "type": "user", "id": 7 },
                "data": { "itemType": "note", "deleted": true },
              },
            },
          }
          conn.text.write(receipt.stringify())
        }
        _ => fail("unexpected identity request")
      }
    },
    (client, requests) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let op = client.personal_library().items().trash_many(keys).operation()
      let report = op.submit(grant=client.authorize("Fixture"))
      assert_true(
        report.entries[0].outcome is Unknown(f) && f.reason is LibraryMismatch,
      )
      assert_true(
        report.entries[0].check is CheckFailed(f) && f.reason is LibraryMismatch,
      )
      assert_true(report.entries[1].outcome is Unknown(_))
      assert_true(
        report.entries[1].check is CheckFailed(f) && f.reason is LibraryMismatch,
      )
      assert_eq(requests[requests.length() - 1], (Post, "/api/users/0/items"))
    },
  )
}

///|
async fn with_trash_readback_identity_fixture(
  first_readback : Json,
  check : (Array[@zotctl.TrashWriteResult], Array[String]) -> Unit raise,
  readback_schema~ : String? = Some("44"),
  readback_instance~ : String = "keyed-fixture",
) -> Unit {
  let posted = Ref(false)
  let recovered : Array[String] = []
  let before : Json = {
    "itemType": "note",
    "tags": [],
    "collections": [],
    "relations": {},
  }
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, [.. "/api/users/0/items/", .. key]) => {
          let key = key.to_owned()
          if posted.val {
            recovered.push(key)
          }
          if posted.val && key == "ABCD2345" {
            headers["Zotero-Server-ID"] = readback_instance
            match readback_schema {
              Some(value) => headers["Zotero-Schema-Version"] = value
              None => headers.remove("Zotero-Schema-Version")
            }
            headers["Last-Modified-Version"] = "20"
            conn.send_response(200, "Readback", extra_headers=headers)
            conn.text.write(first_readback.stringify())
          } else {
            keyed_record(conn, headers, 0, 17, before, key~)
          }
        }
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17, "EFGH2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          assert_false(posted.val)
          ignore(conn.read_all())
          posted.val = true
          headers["Last-Modified-Version"] = "20"
          conn.send_response(200, "Ambiguous", extra_headers=headers)
          conn.text.write(
            (
              { "successful": {}, "success": {}, "failed": {}, "unchanged": {} } :
              Json).stringify(),
          )
        }
        _ => fail("unexpected trash readback request")
      }
    },
    (client, _) => {
      let keys = ["ABCD2345", "EFGH2345"].map(@zotctl.ItemKey::parse)
      let items = client.personal_library().items()
      let report = items
        .trash_many(keys)
        .operation()
        .submit(grant=client.authorize("Fixture"))
      check(report.entries.iter().to_array(), recovered)
    },
  )
}

///|
async test "a foreign anonymous readback with a bad nested key prohibits the next GET" {
  with_trash_readback_identity_fixture(
    {
      "key": "ABCD2345",
      "version": 20,
      "library": { "type": "user", "id": 7 },
      "data": { "key": "ZZZZ2345", "version": 20, "itemType": "note" },
    },
    (rows, recovered) => {
      assert_eq(recovered, ["ABCD2345"])
      for row in rows {
        assert_true(row.outcome is Unknown(_))
        assert_true(row.check is CheckFailed(f) && f.reason is LibraryMismatch)
      }
    },
  )
}

///|
async test "foreign anonymous readback identity wins over a missing malformed or drifting schema header" {
  for schema in [None, Some("44, 45"), Some("45")] {
    with_trash_readback_identity_fixture(
      {
        "key": "ABCD2345",
        "version": 20,
        "library": { "type": "user", "id": 7 },
        "data": { "version": 20, "itemType": "note" },
      },
      readback_schema=schema,
      (rows, recovered) => {
        assert_eq(recovered, ["ABCD2345"])
        assert_true(
          rows[0].check is CheckFailed(f) && f.reason is LibraryMismatch,
        )
        assert_true(
          rows[1].check is CheckFailed(f) && f.reason is LibraryMismatch,
        )
      },
    )
  }
}

///|
async test "malformed anonymous readback with no identity conflict does not block the next key" {
  let malformed_key : Json = {
    "key": "ABCD2345",
    "version": 20,
    "library": { "type": "user", "id": 0 },
    "data": { "key": "ZZZZ2345", "version": 20, "itemType": "note" },
  }
  for schema in [Some("44"), None, Some("44, 45"), Some("45")] {
    with_trash_readback_identity_fixture(
      malformed_key,
      readback_schema=schema,
      (rows, recovered) => {
        assert_eq(recovered, ["ABCD2345", "EFGH2345"])
        if schema == Some("45") {
          assert_true(
            rows[0].check is CheckFailed(f) && f.reason is VersionConflict,
          )
        } else {
          assert_true(
            rows[0].check is CheckFailed(f) && f.reason is InvalidResponse,
          )
        }
        assert_true(rows[1].check is Current(v, false, true) && v.0 == 17L)
      },
    )
  }
}

///|
async test "a foreign instance readback stops anonymous checks without trusting its body identity" {
  with_trash_readback_identity_fixture(
    {
      "key": "ABCD2345",
      "version": 20,
      "library": { "type": "user", "id": 7 },
      "data": { "key": "ZZZZ2345", "itemType": "note" },
    },
    readback_instance="other-fixture",
    readback_schema=None,
    (rows, recovered) => {
      assert_eq(recovered, ["ABCD2345"])
      assert_true(
        rows[0].check is CheckFailed(f) && f.reason is InstanceChanged,
      )
      assert_true(
        rows[1].check is CheckFailed(f) && f.reason is InstanceChanged,
      )
    },
  )
}

///|
async test "a lost trash response after save is checked once without replay" {
  let saved = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, if saved.val { 20 } else { 17 }, {
            "itemType": "note",
            "deleted": saved.val,
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          assert_false(saved.val)
          assert_eq(@json.parse(conn.text.read_all()), [
            { "key": "ABCD2345", "version": 17, "deleted": true },
          ])
          saved.val = true
          conn.close()
          raise KeyedFixtureDisconnected
        }
        _ => fail("unexpected trash response recovery request")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      let report = op.submit(grant=client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Unknown(_))
      assert_true(
        report.entries[0].check is Current(version, true, true) &&
        version.0 == 20L,
      )
      assert_eq(requests.iter().filter(pair => pair.0 is Post).to_array(), [
        (Post, "/api/local/authorize"),
        (Post, "/api/users/0/items"),
      ])
      assert_eq(
        requests[requests.length() - 1],
        (Get, "/api/users/0/items/ABCD2345"),
      )
    },
  )
}

///|
async test "cancelling after the trash receipt headers retains an unknown and does not replay" {
  let entered = @async.Semaphore(1, initial_value=0)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          ignore(conn.read_all())
          headers["Last-Modified-Version"] = "20"
          conn.send_response(200, "Saved", extra_headers=headers)
          conn.text.write("{")
          conn.flush_partial_data()
          entered.release()
          @async.sleep(10000)
        }
        _ => fail("unexpected cancellation request")
      }
    },
    (client, requests) => {
      let op = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
        .operation()
      let grant = client.authorize("Fixture")
      @async.with_timeout(500, () => {
        @async.with_task_group(tasks => {
          let task = tasks.spawn(() => op.submit(grant~))
          entered.acquire()
          while !(op.report().entries[0].outcome is Unknown(f) &&
                f.http_status == Some(200)) {
            @async.sleep(1)
          }
          task.cancel()
          let cancelled = Ok(task.wait()) catch { e => Err(e) }
          assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
        })
      })
      assert_true(
        op.report().entries[0].outcome is Unknown(f) &&
        f.http_status == Some(200),
      )
      assert_true(op.report().entries[0].check is NotChecked)
      try op.submit(grant~) catch {
        @zotctl.ClientError(f) => assert_true(f.reason is InputError)
        e => raise e
      } noraise {
        _ => fail("operation may not be replayed")
      }
      assert_eq(requests[requests.length() - 1], (Post, "/api/users/0/items"))
    },
  )
}

///|
async test "a same-instance request-level 403 is read only, not write unknown" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "note": "<p>Keep</p>",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Post, "/api/users/0/items") => {
          ignore(conn.read_all())
          conn.send_response(403, "Read only", extra_headers=headers)
        }
        _ => fail("read-only request should not be replayed")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      let report = plan.operation().submit(grant=client.authorize("Fixture"))
      assert_true(
        report.entries[0].outcome is Rejected(f) && f.reason is ReadOnly,
      )
      assert_true(report.stopped is Some(f) && f.reason is ReadOnly)
      assert_false(report.has_batch_results)
      assert_eq(requests[requests.length() - 1], (Post, "/api/users/0/items"))
    },
  )
}

///|
async test "an unselected parent changed during authorization blocks the child's POST" {
  let parent_version = Ref(17)
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items/ABCD2345") =>
          keyed_record(
            conn,
            headers,
            7,
            16,
            {
              "itemType": "note",
              "note": "<p>Keep</p>",
              "parentItem": "PPPP2345",
              "tags": [],
              "relations": {},
            },
            group=true,
          )
        (Get, "/api/groups/7/items/PPPP2345") =>
          keyed_record(
            conn,
            headers,
            7,
            parent_version.val,
            { "itemType": "journalArticle", "deleted": parent_version.val > 17 },
            group=true,
            key="PPPP2345",
          )
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, {
            "ABCD2345": 16,
            "PPPP2345": parent_version.val,
          })
        (Post, "/api/local/authorize") => {
          parent_version.val = 18
          keyed_grant(conn, headers)
        }
        _ => fail("the stale parent proof must block dispatch")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let op = items.trash(@zotctl.ItemKey::parse("ABCD2345")).operation()
      try op.submit(authorize=() => client.authorize("Fixture")) catch {
        @zotctl.ClientError(f) => assert_true(f.reason is VersionConflict)
        e => raise e
      } noraise {
        _ => fail("stale parent cannot authorize dispatch")
      }
      assert_false(op.report().dispatched)
      assert_eq(requests.iter().filter(pair => pair.0 is Post).to_array(), [
        (Post, "/api/local/authorize"),
      ])
    },
  )
}

///|
async test "an account change during authorization blocks the anchored personal write" {
  let authorized = Ref(false)
  with_keyed_fixture(
    (req, conn, headers) => {
      if req.path.has_prefix("/api/users/7/") && authorized.val {
        assert_true(req.meth is Get)
        conn.send_response(400, "Different account", extra_headers=headers)
        return
      }
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, {
            "itemType": "note",
            "note": "<p>Keep</p>",
            "tags": [],
            "collections": [],
            "relations": {},
          })
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        (Post, "/api/local/authorize") => {
          authorized.val = true
          keyed_grant(conn, headers)
        }
        _ => fail("unexpected request after account drift")
      }
    },
    (client, requests) => {
      let plan = client
        .personal_library()
        .items()
        .trash(@zotctl.ItemKey::parse("ABCD2345"))
      let op = plan.operation()
      try op.submit(authorize=() => client.authorize("Fixture")) catch {
        @zotctl.ClientError(f) =>
          assert_true(f.reason is LibraryMismatch && f.http_status == Some(400))
        e => raise e
      } noraise {
        _ => fail("account changed")
      }
      assert_false(op.report().dispatched)
      assert_eq(requests.iter().filter(pair => pair.0 is Post).to_array(), [
        (Post, "/api/local/authorize"),
      ])
    },
  )
}

///|
async test "a directly trashed note submits as an unauthorized no-op" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, 17, {
            "itemType": "note",
            "deleted": true,
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 19, { "ABCD2345": 17 })
        _ => fail("no-op must not authorize or write")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = client.personal_library().items().trash(key)
      let before = requests.length()
      let result = plan.operation().submit()
      assert_false(result.dispatched)
      assert_true(result.entries[0].outcome is Unchanged)
      assert_true(result.entries[0].entry.disposition is AlreadySatisfied)
      assert_true(
        requests[before:].iter().any(pair => pair.1.has_suffix("/ABCD2345")),
      )
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}

///|
async test "restore preview skips a child that is only in trash through its parent" {
  with_keyed_fixture(
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345" | "/api/users/7/items/ABCD2345") =>
          keyed_record(conn, headers, 7, 17, {
            "itemType": "note",
            "parentItem": "PPPP2345",
            "note": "<p>Child</p>",
            "tags": [],
            "relations": {},
          })
        (Get, "/api/users/7/items/PPPP2345") =>
          keyed_record(
            conn,
            headers,
            7,
            19,
            { "itemType": "journalArticle", "deleted": true },
            key="PPPP2345",
          )
        (Get, "/api/users/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, 20, { "ABCD2345": 17, "PPPP2345": 19 })
        _ => fail("unexpected inherited restore request: \{req.path}")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let plan = client.personal_library().items().restore(key)
      let entry = plan.entries[0]
      assert_true(entry.parent_key is Some(parent) && parent.0 == "PPPP2345")
      assert_true(entry.parent_was_deleted)
      assert_false(entry.was_deleted)
      assert_false(entry.will_be_deleted)
      assert_true(entry.disposition is InheritedOnly)
      assert_true(requests.iter().all(pair => pair.0 is Get))
    },
  )
}
