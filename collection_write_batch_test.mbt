///|
async test "Collections::preview_create_many rejects batch sizes outside one through fifty before discovery" {
  with_groups((_, _) => fail("invalid batch accessed service"), (
    client,
    requests,
  ) => {
    let collections = client.personal_library().collections()
    let row : @zotctl.CollectionCreate = { name: "Papers", parent: None, }
    for rows in [[], Array::make(51, row)] {
      let f = expect_failure(() => ignore(collections.preview_create_many(rows)))
      assert_true(f.reason is InputError)
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "CollectionWriteOperation::submit writes fifty creations in one ordered physical batch" {
  let rows : Array[@zotctl.CollectionCreate] = Array::makei(50, i => {
    name: "Papers \{i}",
    parent: None,
  })
  let keys = Array::makei(50, i => {
    "AAAA22\{(65 + i / 10).unsafe_to_char()}\{(65 + i % 10).unsafe_to_char()}"
  })
  let writes = Ref(0)
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [])
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/users/0/collections" => {
          writes.val += 1
          assert_true(req.meth is Post)
          assert_eq(
            @json.parse(conn.text.read_all()),
            Json::array(
              rows.map(row => { "name": row.name, "parentCollection": false }),
            ),
          )
          let successful : Map[String, Json] = Map([])
          let success : Map[String, Json] = Map([])
          for i in 0..<rows.length() {
            successful[i.to_string()] = collection_row(
              keys[i],
              rows[i].name,
              version=11,
            )
            success[i.to_string()] = Json::string(keys[i])
          }
          send_collection_write_receipt(conn, {
            "successful": Json::object(successful),
            "success": Json::object(success),
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected batch request")
      }
    },
    (client, _) => {
      let plan = client
        .personal_library()
        .collections()
        .preview_create_many(rows)
      let report = plan.operation().submit(grant=client.authorize("fixture"))
      assert_eq(report.entries.length(), 50)
      for i in 0..<50 {
        guard report.entries[i].outcome is CollectionSaved(key, _) else {
          fail("batch entry not confirmed")
        }
        assert_eq(key.0, keys[i])
      }
      assert_eq(writes.val, 1)
    },
  )
}

///|
async test "Collections::preview_update_many restores skipped and sent rows to original order" {
  let a = collection_row("AAAA2345", "A", kind="group", id=7)
  let b = collection_row("BBBB2345", "B", kind="group", id=7)
  let renamed = collection_row(
    "BBBB2345",
    "New B",
    kind="group",
    id=7,
    version=11,
  )
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [a, b])
        "/api/groups/7/collections/AAAA2345" => send_collection_detail(conn, a)
        "/api/groups/7/collections/BBBB2345" => send_collection_detail(conn, b)
        "/api/local/authorize" => send_collection_write_grant(conn)
        "/api/groups/7/collections" => {
          assert_true(req.meth is Post)
          assert_eq(
            @json.parse(conn.text.read_all()),
            Json::array([{ "key": "BBBB2345", "version": 8, "name": "New B" }]),
          )
          send_collection_write_receipt(conn, {
            "successful": { "0": renamed },
            "success": { "0": "BBBB2345" },
            "unchanged": {},
            "failed": {},
          })
        }
        _ => fail("unexpected strict batch request")
      }
    },
    (client, _) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let inputs : Array[@zotctl.CollectionUpdate] = [
        { selector: Name("A"), name: Some("A"), parent: KeepParent, },
        { selector: Name("B"), name: Some("New B"), parent: KeepParent, },
      ]
      let report = collections
        .preview_update_many(inputs)
        .operation()
        .submit(grant=client.authorize("fixture"))
      assert_eq(report.entries.length(), 2)
      assert_true(report.entries[0].outcome is NoCollectionChange)
      assert_true(
        report.entries[1].outcome is CollectionSaved(key, _) &&
        key.0 == "BBBB2345",
      )
    },
  )
}

///|
async test "Collections::preview_update_many rejects two selectors resolving to the same update key" {
  let row = collection_row("AAAA2345", "A")
  with_groups(
    (req, conn) => {
      if req.path.has_suffix("?start=0&limit=100") {
        send_collection_fixture(conn, [row])
      } else {
        send_collection_detail(conn, row)
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let failure = expect_failure(() => {
        ignore(
          collections.preview_update_many([
            { selector: Name("A"), name: Some("B"), parent: KeepParent, },
            { selector: Path(["A"]), name: Some("C"), parent: KeepParent, },
          ]),
        )
      })
      assert_true(failure.reason is InputError)
    },
  )
}

///|
async test "Collections::preview_update_many rejects interdependent moves before any authorization" {
  let a = collection_row("AAAA2345", "A")
  let b = collection_row("BBBB2345", "B")
  let c = collection_row("CCCC2345", "C", parent="BBBB2345")
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/users/0/collections?start=0&limit=100" =>
          send_collection_fixture(conn, [a, b, c])
        "/api/users/47/collections/AAAA2345" => send_collection_detail(conn, a)
        "/api/users/47/collections/BBBB2345" => send_collection_detail(conn, b)
        "/api/users/47/collections/CCCC2345" => send_collection_detail(conn, c)
        _ => fail("unexpected dependent move request")
      }
    },
    (client, _) => {
      let collections = client.personal_library().collections()
      let failure = expect_failure(() => {
        ignore(
          collections.preview_update_many([
            { selector: Name("A"), name: None, parent: SetParent(Name("C")), },
            { selector: Name("B"), name: None, parent: SetParent(Name("A")), },
          ]),
        )
      })
      assert_true(failure.reason is InputError)
    },
  )
}
