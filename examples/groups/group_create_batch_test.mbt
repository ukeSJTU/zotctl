///|
async test "independent Native SDK consumer submits a mixed batch to one group" {
  let instance = "group-note-batch-example"
  let group_id = @sdk.GroupId::parse("9007199254740993")
  let target = "/api/groups/9007199254740993/items"
  let scan = target + "?start=0&limit=100&sort=dateModified&direction=desc"
  with_group_example(
    instance,
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      match req.path {
        "/api/local/authorize" => {
          assert_true(
            req.meth is Post && req.headers.get("Zotero-API-Key") is None,
          )
          assert_eq(conn.read_all(), b"{\"appName\":\"Synthetic group batch\"}")
          conn.send_response(200, "Grant", extra_headers={
            "Zotero-Server-ID": instance,
          })
          conn.text.write("{\"key\":\"BatchExampleOnly\",\"remember\":false}")
        }
        p if p == target => {
          assert_true(
            req.meth is Post && req.headers.get("Zotero-Write-Token") is Some(_),
          )
          assert_eq(req.headers.get("Zotero-API-Key"), Some("BatchExampleOnly"))
          assert_eq(@json.parse(@utf8.decode(conn.read_all())), [
            { "itemType": "note", "note": "<p>Keep</p>" },
            { "itemType": "note", "note": "<p>Denied</p>" },
            { "itemType": "note", "note": "<p>Review</p>" },
          ])
          conn.send_response(200, "Report", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "42",
          })
          let report =
            #|{"successful":{"0":{"key":"ABCD2345","version":9007199254740997,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"<p>Keep</p>"}}},"success":{"0":"ABCD2345"},"failed":{"1":{"key":"","code":403,"message":"Example refusal"}},"unchanged":{}}
          conn.text.write(report)
        }
        p if p == scan => {
          assert_true(
            req.meth is Get &&
            req.headers.get("Zotero-API-Key") is None &&
            req.headers.get("Zotero-Write-Token") is None,
          )
          assert_eq(conn.read_all(), b"")
          conn.send_response(200, "Notes", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "42",
            "Total-Results": "1",
          })
          let rows =
            #|[{"key":"BCDE2345","version":9007199254740997,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"<p>Review</p>"}}]
          conn.text.write(rows)
        }
        _ => fail("unexpected batch example request")
      }
    },
    (client, paths) => {
      let items = client.group_library(group_id).items()
      let batch = items.create_batch([
        @sdk.NewItem::note(Text("Keep")),
        @sdk.NewItem::note(Text("Denied")),
        @sdk.NewItem::note(Text("Review")),
      ])
      assert_true(batch.outcomes() is None && paths.is_empty())
      let grant = client.authorize("Synthetic group batch")
      guard batch.submit(grant)
        is [Created(key, version), Failed(403), Unknown(u)] else {
        fail("expected mixed results in input order")
      }
      assert_true(key.0 == "ABCD2345" && version.0 == 9007199254740997L)
      assert_true(
        u.index == 2 &&
        u.library is Group(g) &&
        g.0 == group_id.0 &&
        u.checked_complete,
      )
      assert_eq(u.candidates.map(k => k.0), ["BCDE2345"])
      assert_eq(paths, [
        "/api/", "/api/local/authorize", "/api/", target, "/api/", scan,
      ])
    },
    allow_write=true,
  )
}
