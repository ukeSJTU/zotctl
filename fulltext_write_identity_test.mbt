///|
async test "Z109 fulltext execution does not request cache after the original detail changes" {
  for change in ["library", "parent", "object-version"] {
    let instance = "fulltext-execution-target"
    let identity = Some(instance)
    let mut executing = false
    let mut late_reads = 0
    with_groups(
      (req, conn) => {
        match (req.path, req.meth) {
          ("/api/local/authorize", Post) =>
            fulltext_response(
              conn,
              "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
              identity~,
            )
          ("/api/users/0/items/ABCD2345", Get) => {
            let id = if executing && change == "library" { "32" } else { "31" }
            let parent = if executing && change == "parent" {
              "CHANGE22"
            } else {
              "PARENT22"
            }
            let version = if executing && change == "object-version" {
              "42"
            } else {
              "41"
            }
            let body =
              $|{"key":"ABCD2345","version":\{version},"library":{"type":"user","id":\{id}},"data":{"itemType":"attachment","linkMode":"imported_file","contentType":"application/pdf","parentItem":"\{parent}"}}
            fulltext_response(conn, body, version=Some(version), identity~)
          }
          ("/api/users/0/items/ABCD2345/fulltext", Get) => {
            if executing {
              late_reads += 1
            }
            fulltext_response(
              conn,
              "{\"content\":\"wanted\"}",
              version=Some("73"),
              identity~,
            )
          }
          _ => fail("unexpected request")
        }
      },
      (client, requests) => {
        let text = client.personal_library().fulltext()
        let update = @zotctl.FulltextUpdate::new(
          @zotctl.ItemKey::parse("ABCD2345"),
          "wanted",
        )
        let plan = text.preview_put(update)
        let grant = client.authorize("Fixture")
        executing = true
        let report = text.put(plan, grant)
        if change == "library" {
          assert_true(
            report.entries[0].outcome is NotDispatched(f) &&
            f.reason is LibraryMismatch,
          )
        } else {
          assert_true(report.entries[0].outcome is TargetChanged)
        }
        assert_eq(late_reads, 0)
        assert_eq(requests.last().unwrap().path, "/api/users/0/items/ABCD2345")
      },
      instance~,
    )
  }
}

///|
async test "Z110 fulltext recovery never fetches cache for a different real library or attachment target" {
  for changed_library in [true, false] {
    let instance = "fulltext-recovery-target"
    let identity = Some(instance)
    let mut writes = 0
    let mut late_reads = 0
    with_groups(
      (req, conn) => {
        match (req.path, req.meth) {
          ("/api/local/authorize", Post) =>
            fulltext_response(
              conn,
              "{\"key\":\"FixtureFulltextSecret\",\"remember\":false}",
              identity~,
            )
          ("/api/users/0/items/ABCD2345", Get) => {
            let id = if writes > 0 && changed_library { "32" } else { "31" }
            let parent = if writes > 0 && !changed_library {
              "CHANGE22"
            } else {
              "PARENT22"
            }
            let metadata = ",\"linkMode\":\"imported_file\",\"contentType\":\"application/pdf\",\"parentItem\":\"\{parent}\""
            fulltext_response(
              conn,
              fulltext_attachment_detail(id~, metadata~),
              version=Some("41"),
              identity~,
            )
          }
          ("/api/users/0/items/ABCD2345/fulltext", Get) => {
            if writes > 0 {
              late_reads += 1
            }
            fulltext_response(conn, "", status=404, identity~)
          }
          ("/api/users/0/items/ABCD2345/fulltext", Put) => {
            writes += 1
            ignore(conn.read_all())
            fulltext_response(conn, "", status=500, identity~)
          }
          _ => fail("unexpected request")
        }
      },
      (client, requests) => {
        let text = client.personal_library().fulltext()
        let update = @zotctl.FulltextUpdate::new(
          @zotctl.ItemKey::parse("ABCD2345"),
          "new",
        )
        let plan = text.preview_put(update)
        let report = text.put(plan, client.authorize("Fixture"))
        assert_true(
          report.entries[0].outcome is Unknown(_) &&
          report.entries[0].check is Unconfirmed,
        )
        assert_eq(writes, 1)
        assert_eq(late_reads, 0)
        assert_eq(requests.last().unwrap().path, "/api/users/0/items/ABCD2345")
      },
      instance~,
    )
  }
}
