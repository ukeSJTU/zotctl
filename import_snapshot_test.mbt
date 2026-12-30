///|
async fn with_import_read_fixture(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  let server = listen_loopback_http()
  defer server.close()
  assert_registered_loopback_fixture(server.local_addr())
  with_groups(respond, run, server~)
}

///|
#warnings("-alert_internal")
async test "ImportSnapshot refuses to plan an append from caller-mutated scanned data" {
  with_import_read_fixture(
    (req, conn) => {
      assert_true(req.meth is Get)
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "1",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
        "Zotero-Schema-Version": "44",
      })
      let value : Json = if req.path == "/api/schema" {
        {
          "version": 44,
          "itemTypes": [
            {
              "itemType": "book",
              "fields": [{ "field": "title" }],
              "creatorTypes": [],
            },
          ],
        }
      } else if req.path.has_suffix("&format=versions") {
        { "AAAA2345": 1 }
      } else {
        [
          scan_row(
            "AAAA2345",
            {
              "itemType": "book",
              "title": "Original",
              "tags": [],
              "collections": [],
            },
            group=true,
          ),
        ]
      }
      conn.text.write(value.stringify())
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let scan = items.scan_import(with_schema=true, track_records=true)
      guard scan.entries is [{ item, .. }] &&
        item.raw is { "data": Object(fields), .. } else {
        fail("fixture did not produce a bibliography")
      }
      fields["title"] = Json::string("Caller replacement")
      let outcome = Ok(scan.plan_import_append(item, ["Reading"])) catch {
        e => Err(e)
      }
      assert_true(
        outcome is Err(@zotctl.ClientError({ reason: InputError, .. })),
      )
    },
  )
}

///|
async test "Items::scan_import reads the whole group including recycled bibliographies between full witnesses" {
  let versions = "/api/groups/7/items?includeTrashed=1&format=versions"
  let listing = "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1"
  let paths = []
  with_import_read_fixture(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_true(req.headers.get("Zotero-API-Key") is None)
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      paths.push(req.path)
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "2",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
      })
      if req.path == versions {
        conn.text.write("{\"AAAA2345\":1,\"BBBB2345\":1}")
      } else {
        assert_eq(req.path, listing)
        conn.text.write(
          Json::array([
            scan_row(
              "AAAA2345",
              { "itemType": "book", "deleted": true },
              group=true,
            ),
            scan_row("BBBB2345", { "itemType": "journalArticle" }, group=true),
          ]).stringify(),
        )
      }
    },
    (client, _) => {
      let group = @zotctl.GroupId::parse("7")
      let scan = client.group_library(group).items().scan_import()
      assert_eq(paths, [versions, listing, versions])
      assert_eq(scan.version.0, 5L)
      assert_eq(scan.entries.map(row => (row.item.key.0, row.recycled)), [
        ("AAAA2345", true),
        ("BBBB2345", false),
      ])
    },
  )
}

///|
async test "Items::scan_import rescans when a single body page has an old set under the current version header" {
  let mut requests = 0
  with_import_read_fixture(
    (req, conn) => {
      assert_true(req.meth is Get)
      let position = requests
      requests += 1
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "1",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
      })
      if req.path.has_suffix("&format=versions") {
        conn.text.write("{\"BBBB2345\":1}")
      } else {
        let key = if position == 1 { "AAAA2345" } else { "BBBB2345" }
        conn.text.write(
          Json::array([scan_row(key, { "itemType": "book" }, group=true)]).stringify(),
        )
      }
    },
    (client, _) => {
      let scan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import()
      assert_eq(requests, 6)
      assert_eq(scan.entries.map(row => row.item.key.0), ["BBBB2345"])
    },
  )
}

///|
async test "Items::scan_import rejects an unclassified recycled library row without rescanning" {
  let mut reads = 0
  with_import_read_fixture(
    (req, conn) => {
      reads += 1
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "1",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
      })
      if req.path.has_suffix("&format=versions") {
        conn.text.write("{\"AAAA2345\":1}")
      } else {
        conn.text.write(
          Json::array([
            scan_row(
              "AAAA2345",
              { "itemType": "futureType", "deleted": true },
              group=true,
            ),
          ]).stringify(),
        )
      }
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let failure = expect_failure(() => ignore(items.scan_import()))
      assert_true(failure.reason is InvalidResponse)
      assert_eq(reads, 2)
    },
  )
}

///|
async test "Items::scan_import uses the observed positive personal account for the closing witness" {
  let routes = []
  with_import_read_fixture(
    (req, conn) => {
      routes.push(req.path)
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "1",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
      })
      if req.path.has_suffix("&format=versions") {
        conn.text.write("{\"AAAA2345\":1}")
      } else {
        conn.text.write(
          Json::array([
            scan_row("AAAA2345", { "itemType": "book" }, user_id=17L),
          ]).stringify(),
        )
      }
    },
    (client, _) => {
      let scan = client.personal_library().items().scan_import()
      assert_eq(scan.user_id, Some(17L))
      assert_eq(routes, [
        "/api/users/0/items?includeTrashed=1&format=versions", "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
        "/api/users/17/items?includeTrashed=1&format=versions",
      ])
    },
  )
}

///|
async test "Items::scan_import interprets a runtime schema DOI alias on a recycled record" {
  with_import_read_fixture(
    (req, conn) => {
      conn.send_response(200, "Fixture", extra_headers={
        "Total-Results": "1",
        "Last-Modified-Version": "5",
        "Zotero-Server-ID": "groups-fixture",
        "Zotero-Schema-Version": "44",
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"},{\"field\":\"publisherDoi\",\"baseField\":\"DOI\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.text.write("{\"AAAA2345\":1}")
      } else {
        conn.text.write(
          Json::array([
            scan_row(
              "AAAA2345",
              {
                "itemType": "book",
                "publisherDoi": "10.42/Alias",
                "deleted": true,
              },
              group=true,
            ),
          ]).stringify(),
        )
      }
    },
    (client, _) => {
      let scan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
      assert_true(
        scan.entries
        is [
          {
            recycled: true,
            item: { data: Bibliography({ doi: Some("10.42/Alias"), .. }), .. },
          },
        ],
      )
    },
  )
}

///|
async test "ImportSnapshot::create_batch sends a version-zero condition for an empty library" {
  create_service(
    conn => {
      let report : Json = {
        "successful": {
          "0": {
            "key": "EFGH2345",
            "version": 1,
            "library": { "type": "user", "id": 0 },
            "data": { "itemType": "book", "title": "Example" },
          },
        },
        "success": { "0": "EFGH2345" },
        "failed": {},
        "unchanged": {},
      }
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "1",
      })
      conn.text.write(report.stringify())
    },
    (client, _, _, payloads) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
      assert_true(snapshot.user_id is None)
      let draft = @zotctl.NewItem::book({ "title": "Example" })
      let batch = snapshot.create_batch([draft])
      let outcomes = batch.submit(client.authorize("Synthetic import"))
      assert_true(
        outcomes is [Created(key, version)] &&
        key.0 == "EFGH2345" &&
        version.0 == 1L,
      )
      assert_eq(payloads, [[{ "itemType": "book", "title": "Example" }]])
    },
    version_condition=Some("0"),
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": "0",
        "Last-Modified-Version": "0",
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.text.write("{}")
      } else {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.text.write("[]")
      }
    },
  )
}

///|
async test "ImportSnapshot::create_batch cannot confirm a created receipt with a pre-existing object version" {
  create_service(
    conn => {
      let report : Json = {
        "successful": {
          "0": {
            "key": "EFGH2345",
            "version": 5,
            "library": { "type": "user", "id": 0 },
            "data": { "itemType": "book", "title": "Example" },
          },
        },
        "success": { "0": "EFGH2345" },
        "failed": {},
        "unchanged": {},
      }
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "6",
      })
      conn.text.write(report.stringify())
    },
    (client, _, tokens, _) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
      let batch = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "Example" }),
      ])
      let outcomes = batch.submit(client.authorize("Synthetic import"))
      assert_true(
        outcomes is [Unknown({ response_keys: [key], .. })] &&
        key.0 == "EFGH2345",
      )
      assert_eq(tokens.length(), 1)
    },
    version_condition=Some("5"),
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": "0",
        "Last-Modified-Version": "5",
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.write(b"{}")
      } else {
        conn.write(b"[]")
      }
    },
  )
}

///|
async test "CreateBatchOperation::import_checkpoint rejects an unexplained version jump after a confirmed creation" {
  let mut written = false
  create_service(
    conn => {
      written = true
      let report : Json = {
        "successful": {
          "0": {
            "key": "EFGH2345",
            "version": 6,
            "library": { "type": "user", "id": 0 },
            "data": { "itemType": "book", "title": "Example" },
          },
        },
        "success": { "0": "EFGH2345" },
        "failed": {},
        "unchanged": {},
      }
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "7",
      })
      conn.text.write(report.stringify())
    },
    (client, _, tokens, _) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
      let batch = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "Example" }),
      ])
      assert_true(
        batch.submit(client.authorize("Synthetic import")) is [Created(_, _)],
      )
      let failure = expect_failure(() => ignore(batch.import_checkpoint()))
      assert_true(failure.reason is VersionConflict)
      assert_true(batch.outcomes() is Some([Created(_, _)]))
      assert_eq(tokens.length(), 1)
    },
    version_condition=Some("5"),
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": if written {
          "1"
        } else {
          "0"
        },
        "Last-Modified-Version": if written {
          "7"
        } else {
          "5"
        },
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.text.write(if written { "{\"EFGH2345\":6}" } else { "{}" })
      } else if written {
        conn.text.write(
          "[{\"key\":\"EFGH2345\",\"version\":6,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\",\"title\":\"Example\"}}]",
        )
      } else {
        conn.write(b"[]")
      }
    },
  )
}

///|
async test "Conditional import 412 remains unknown and reads recycled candidates without replay" {
  let mut dispatched = false
  create_service(
    conn => {
      dispatched = true
      conn.send_response(412, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
      })
    },
    (client, _, tokens, _) => {
      let snapshot = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
      let batch = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "Example" }),
      ])
      let result = batch.submit(client.authorize("Synthetic import"))
      assert_true(
        result is [Unknown({ candidates: [key], checked_complete: true, .. })] &&
        key.0 == "EFGH2345",
      )
      assert_eq(tokens.length(), 1)
    },
    write_paths=["/api/groups/7/items"],
    version_condition=Some("5"),
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": if dispatched {
          "1"
        } else {
          "0"
        },
        "Last-Modified-Version": if dispatched {
          "6"
        } else {
          "5"
        },
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.text.write(if dispatched { "{\"EFGH2345\":6}" } else { "{}" })
      } else if dispatched && req.path.has_suffix("&includeTrashed=1") {
        conn.text.write(
          "[{\"key\":\"EFGH2345\",\"version\":6,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"Example\",\"deleted\":true}}]",
        )
      } else {
        conn.write(b"[]")
      }
    },
  )
}

///|
async test "Items::scan_import rejects non-JS-safe group identifiers without a request" {
  with_import_read_fixture((_, _) => fail("unsafe numeric route"), (
    client,
    requests,
  ) => {
    let group = @zotctl.GroupId::parse("9007199254740993")
    let items = client.group_library(group).items()
    let error = expect_failure(() => ignore(items.scan_import(with_schema=true)))
    assert_true(error.reason is InputError)
    assert_true(requests.is_empty())
  })
}

///|
async test "Conditional import rejects contradictory duplicate metadata after authorization even when the version table is unchanged" {
  let mut changed = false
  create_service(
    conn => conn.send_response(409, "Unexpected dispatch"),
    (client, _, tokens, _) => {
      let snapshot = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
      let grant = client.authorize_import("Synthetic import")
      changed = true
      let batch = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "New", "DOI": "10.42/new" }),
      ])
      let failure = expect_failure(() => ignore(batch.submit(grant)))
      assert_true(failure.reason is VersionConflict)
      assert_true(batch.outcomes() is None && tokens.is_empty())
    },
    version_condition=Some("5"),
    write_paths=["/api/groups/7/items"],
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": "1",
        "Last-Modified-Version": "5",
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"},{\"field\":\"DOI\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.write(b"{\"AAAA2345\":1}")
      } else {
        let doi = if changed { "10.42/new" } else { "10.42/old" }
        conn.text.write(
          Json::array([
            scan_row(
              "AAAA2345",
              { "itemType": "book", "DOI": Json::string(doi) },
              group=true,
            ),
          ]).stringify(),
        )
      }
    },
  )
}

///|
async test "Conditional import leaves an unbound refusal unknown rather than assuming nothing ran" {
  create_service(
    conn => conn.send_response(403, "Unbound response"),
    (client, _, tokens, _) => {
      let snapshot = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
      let batch = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "New" }),
      ])
      let result = batch.submit(client.authorize_import("Synthetic import"))
      assert_true(
        result is [Unknown({ failure: { http_status: Some(403), .. }, .. })],
      )
      assert_eq(tokens.length(), 1)
    },
    version_condition=Some("5"),
    get=(req, conn) => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Zotero-Schema-Version": "44",
        "Total-Results": "0",
        "Last-Modified-Version": "5",
      })
      if req.path == "/api/schema" {
        conn.text.write(
          "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
        )
      } else if req.path.has_suffix("&format=versions") {
        conn.write(b"{}")
      } else {
        conn.write(b"[]")
      }
    },
  )
}
