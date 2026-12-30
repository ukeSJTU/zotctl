///|
async test "Items::list_trash rejects duplicate keys across service pages" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, [row], total=2)
        "/api/groups/7/items/trash?start=1&limit=1&sort=dateModified&direction=desc" =>
          send_trash_fixture(conn, [row], total=2)
        _ => fail("unexpected trash page")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash(limit=1))).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::list_trash rejects changed library version between service pages" {
  let rows = [
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
    trash_fixture_item("NATE2345", "note", { "deleted": true }),
  ]
  with_groups(
    (req, conn) => {
      if req.path == GROUP_TRASH + TRASH_SCAN {
        send_trash_fixture(conn, [rows[0]], total=2)
      } else {
        assert_eq(
          req.path,
          GROUP_TRASH + "?start=1&limit=1&sort=dateModified&direction=desc",
        )
        send_trash_fixture(conn, [rows[1]], total=2, version="11")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is VersionConflict,
      )
    },
  )
}

///|
async test "Items::list_trash rejects changing totals at one library version" {
  let rows = [
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
    trash_fixture_item("NATE2345", "note", { "deleted": true }),
  ]
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, [rows[0]], total=3)
        "/api/groups/7/items/trash?start=1&limit=2&sort=dateModified&direction=desc" =>
          send_trash_fixture(conn, [rows[1]], total=2)
        _ => fail("unexpected trash page")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::list_trash rejects object versions newer than the library version" {
  let row = trash_fixture_item(
    "BAAK2345",
    "book",
    { "deleted": true },
    version=11,
  )
  with_trash_rows([row], items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects a Link to a different scope without following it" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      send_trash_fixture(
        conn,
        [row],
        link="</api/groups/7/items?limit=100>; rel=last",
      )
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Items::list_trash rejects a Link entry missing rel even beside an alternate" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      send_trash_fixture(
        conn,
        [row],
        link="<https://example.invalid/groups/7/items/trash>; rel=alternate, </api/groups/8/items/trash?limit=100>",
      )
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Items::list_trash rejects malformed or unknown relations on cross-library Links without following them" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  for
    parameters in [
      "rel=last=bogus", "rel=unrecognized", "rel=\"alternate unrecognized\"", "rel=alternate alternate",
      "rel=alternate; rel=alternate", "rel=alternate; rel", "rel=\"\\alternate\"",
    ] {
    with_groups(
      (req, conn) => {
        assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
        send_trash_fixture(
          conn,
          [row],
          link="</api/groups/8/items/trash?limit=100>; " + parameters,
        )
      },
      (client, requests) => {
        let items = client.group_library(@zotctl.GroupId::parse("7")).items()
        assert_true(
          expect_failure(() => ignore(items.list_trash())).reason
          is InvalidResponse,
        )
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Items::list_trash rejects a personal account change between pages" {
  let rows = [
    trash_fixture_item(
      "BAAK2345",
      "book",
      { "deleted": true },
      library_type="user",
      library_id=42,
    ),
    trash_fixture_item(
      "NATE2345",
      "note",
      { "deleted": true },
      library_type="user",
      library_id=43,
    ),
  ]
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == "/api/users/0/items/trash" + TRASH_SCAN =>
          send_trash_fixture(conn, [rows[0]], total=2)
        "/api/users/0/items/trash?start=1&limit=1&sort=dateModified&direction=desc" =>
          send_trash_fixture(conn, [rows[1]], total=2)
        _ => fail("unexpected personal page")
      }
    },
    (client, _) => {
      let items = client.personal_library().items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is LibraryMismatch,
      )
    },
  )
}

///|
async test "Items::list_trash rejects a joined instance header" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (_, conn) => {
      send_trash_fixture(conn, [row], instance="groups-fixture, duplicate")
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
    },
  )
}

///|
async test "Items::list_trash paginates only after sorting all service pages by version and ASCII key" {
  let rows = [
    trash_fixture_item("ZEBR2345", "book", { "deleted": true }, version=8),
    trash_fixture_item("NATE2345", "note", { "deleted": true }, version=6),
    trash_fixture_item("2ABC2345", "book", { "deleted": true }, version=8),
  ]
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, [rows[0]], total=3)
        "/api/groups/7/items/trash?start=1&limit=2&sort=dateModified&direction=desc" =>
          send_trash_fixture(conn, [rows[1], rows[2]], total=3)
        _ => fail("unexpected trash page")
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let page = items.list_trash(start=1, limit=1)
      assert_eq(page.entries.map(entry => entry.item.key.0), ["ZEBR2345"])
      assert_eq((page.total, page.next_start), (3, Some(2)))
    },
  )
}

///|
async test "Items::list_trash rejects an instance ID unsafe in projected output" {
  with_groups(
    (_, conn) => send_trash_fixture(conn, [], instance="unsafe\u009bidentity"),
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
      assert_eq(requests.length(), 1)
    },
    instance="unsafe\u009bidentity",
  )
}

///|
async test "Items::list_trash rejects an empty service page before the advertised end" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == GROUP_TRASH + TRASH_SCAN =>
          send_trash_fixture(conn, [row], total=2)
        "/api/groups/7/items/trash?start=1&limit=1&sort=dateModified&direction=desc" =>
          send_trash_fixture(conn, [], total=2)
        _ => fail("unexpected page after stalled scan")
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Items::list_trash rejects a new Zotero instance on a later page" {
  let rows = [
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
    trash_fixture_item("NATE2345", "note", { "deleted": true }),
  ]
  with_groups(
    (req, conn) => {
      if req.path == GROUP_TRASH + TRASH_SCAN {
        send_trash_fixture(conn, [rows[0]], total=2)
      } else {
        assert_eq(
          req.path,
          GROUP_TRASH + "?start=1&limit=1&sort=dateModified&direction=desc",
        )
        send_trash_fixture(
          conn,
          [rows[1]],
          total=2,
          instance="different-fixture",
        )
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InstanceChanged,
      )
    },
  )
}
