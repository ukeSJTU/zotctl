///|
async test "Items::trash_tags preserves special names, types and service counts from inherited items" {
  let name = "Study / β + &? #%"
  let rows = [
    trash_fixture_item("BAAK2345", "book", {
      "deleted": true,
      "tags": [{ "tag": name }],
    }),
    trash_fixture_item("NATE2345", "note", {
      "parentItem": "BAAK2345",
      "tags": [{ "tag": name, "type": 1 }],
    }),
  ]
  let tags : Array[Json] = [
    { "tag": name, "meta": { "type": 1, "numItems": 8 } },
    { "tag": name, "meta": { "type": 0, "numItems": 27 } },
  ]
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      match req.path {
        "/api/groups/7/items/trash/tags" => send_trash_fixture(conn, tags)
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, rows)
        _ => fail("unexpected trash tag scope")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let page = items.trash_tags(all=true)
      assert_eq(page.entries.map(t => (t.tag, t.tag_type, t.num_items)), [
        (name, 0L, 27L),
        (name, 1L, 8L),
      ])
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async fn with_group_trash_tags(
  items : Array[Json],
  tags : Array[Json],
  run : async (@zotctl.Items) -> Unit,
  tag_version~ : String = "10",
  tag_link? : String,
  item_instance~ : String = "groups-fixture",
) -> Unit {
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      match req.path {
        "/api/groups/7/items/trash/tags" =>
          send_trash_fixture(conn, tags, version=tag_version, link?=tag_link)
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, items, instance=item_instance)
        _ => fail("unexpected tag request")
      }
    },
    (client, _) => {
      run(client.group_library(@zotctl.GroupId::parse("7")).items())
    },
  )
}

///|
async test "Items::trash_tags rejects rounded or underflowing tag types in catalog and item evidence" {
  for (expected, invalid) in [("1", "1.00000000000000001"), ("0", "1e-9999")] {
    for (catalog_type, item_type) in [(invalid, expected), (expected, invalid)] {
      let tag = @json.parse(
        "{\"tag\":\"reading\",\"meta\":{\"type\":\{catalog_type},\"numItems\":1}}",
        preserve_number_repr=true,
      )
      let fields = @json.parse(
        "{\"deleted\":true,\"tags\":[{\"tag\":\"reading\",\"type\":\{item_type}}]}",
        preserve_number_repr=true,
      )
      let row = trash_fixture_item("BAAK2345", "book", fields)
      assert_true(
        tag.stringify().contains(invalid) || row.stringify().contains(invalid),
      )
      with_group_trash_tags([row], [tag], items => {
        assert_true(
          expect_failure(() => ignore(items.trash_tags())).reason
          is InvalidResponse,
        )
      })
    }
  }
}

///|
async test "Items::trash_tags rejects names without direct evidence in the trash" {
  let row = trash_fixture_item("BAAK2345", "book", {
    "deleted": true,
    "tags": [],
  })
  let extra : Json = {
    "tag": "active-only",
    "meta": { "type": 0, "numItems": 1 },
  }
  with_group_trash_tags([row], [extra], items => {
    assert_true(
      expect_failure(() => ignore(items.trash_tags())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::trash_tags rejects an empty catalog that omits evidenced tags" {
  let row = trash_fixture_item("BAAK2345", "book", {
    "deleted": true,
    "tags": [{ "tag": "reading" }],
  })
  with_group_trash_tags([row], [], items => {
    assert_true(
      expect_failure(() => ignore(items.trash_tags())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::trash_tags rejects missing tag fields rather than interpreting them as empty" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_group_trash_tags([row], [], items => {
    let failure = expect_failure(() => ignore(items.trash_tags()))
    assert_true(failure.reason is InvalidResponse)
    assert_eq(failure.operation, "tags.membership_unavailable")
  })
}

///|
async test "Items::trash_tags rejects version drift even with a truly empty catalog" {
  let row = trash_fixture_item("BAAK2345", "book", {
    "deleted": true,
    "tags": [],
  })
  with_group_trash_tags([row], [], tag_version="9", items => {
    assert_true(
      expect_failure(() => ignore(items.trash_tags())).reason is VersionConflict,
    )
  })
}

///|
async test "Items::trash_tags rejects a tag attributed to a different personal account" {
  let row = trash_fixture_item(
    "BAAK2345",
    "book",
    { "deleted": true, "tags": [{ "tag": "reading" }] },
    library_type="user",
    library_id=42,
  )
  let tag : Json = {
    "tag": "reading",
    "meta": { "type": 0, "numItems": 1 },
    "library": { "type": "user", "id": 43 },
  }
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/items/trash/tags" => send_trash_fixture(conn, [tag])
        path if path == "/api/users/0/items/trash" + TRASH_SCAN =>
          send_trash_fixture(conn, [row])
        _ => fail("unexpected tag route")
      }
    },
    (client, _) => {
      let items = client.personal_library().items()
      assert_true(
        expect_failure(() => ignore(items.trash_tags())).reason
        is LibraryMismatch,
      )
    },
  )
}

///|
async test "Items::trash_tags rejects a pagination Link outside its unpaged tag scope" {
  with_group_trash_tags(
    [],
    [],
    tag_link="</api/groups/7/items/trash/top/tags>; rel=last",
    items => {
      assert_true(
        expect_failure(() => ignore(items.trash_tags())).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::trash_tags rejects missing, empty and unknown rel values on tag Link entries" {
  for rel in ["", "; rel=", "; rel=\"\"", "; rel=\"  \"", "; rel=unrecognized"] {
    with_group_trash_tags(
      [],
      [],
      tag_link="</api/groups/8/items/trash/tags>" + rel,
      items => {
        assert_true(
          expect_failure(() => ignore(items.trash_tags())).reason
          is InvalidResponse,
        )
      },
    )
  }
}

///|
async test "Items::trash_tags top confirms a genuinely empty personal tag catalog" {
  let row = trash_fixture_item(
    "BAAK2345",
    "book",
    { "deleted": true, "tags": [] },
    library_type="user",
    library_id=42,
  )
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      match req.path {
        "/api/users/0/items/trash/top/tags" =>
          send_trash_fixture(
            conn,
            [],
            link="</api/users/0/items/trash/top/tags>; rel=last, <https://example.invalid/users/42/items/trash/top/tags>; rel=alternate",
          )
        path if path == "/api/users/0/items/trash/top" + TRASH_SCAN =>
          send_trash_fixture(conn, [row])
        _ => fail("unexpected personal top tag route")
      }
    },
    (client, requests) => {
      let page = client.personal_library().items().trash_tags(top=true)
      assert_true(page.entries.is_empty())
      assert_eq(page.personal_user_id(), Some(42L))
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Items::trash_tags top joins only the corresponding group routes" {
  let row = trash_fixture_item("BAAK2345", "book", {
    "deleted": true,
    "tags": [{ "tag": "top" }],
  })
  let tag : Json = { "tag": "top", "meta": { "type": 0, "numItems": 23 } }
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      match req.path {
        "/api/groups/7/items/trash/top/tags" => send_trash_fixture(conn, [tag])
        path if path == GROUP_TRASH + "/top" + TRASH_SCAN =>
          send_trash_fixture(conn, [row])
        _ => fail("unexpected top tag scope")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let page = items.trash_tags(top=true)
      assert_eq(page.entries.map(t => (t.tag, t.num_items)), [("top", 23L)])
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Items::trash_tags rejects a joined instance identity on its evidence response" {
  with_group_trash_tags([], [], item_instance="groups-fixture, duplicate", items => {
    assert_true(
      expect_failure(() => ignore(items.trash_tags())).reason is InvalidResponse,
    )
  })
}
