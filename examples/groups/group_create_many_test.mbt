///|
async test "independent Native SDK consumer submits 51 notes in group batches" {
  let instance = "group-note-many-example"
  let id = @sdk.GroupId::parse("9007199254740993")
  let target = "/api/groups/9007199254740993/items"
  let lengths = []
  let tokens = []
  with_group_example(
    instance,
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      if req.path == "/api/local/authorize" {
        assert_true(
          req.meth is Post && req.headers.get("Zotero-API-Key") is None,
        )
        assert_eq(conn.read_all(), b"{\"appName\":\"Synthetic group notes\"}")
        conn.send_response(200, "Grant", extra_headers={
          "Zotero-Server-ID": instance,
        })
        conn.text.write("{\"key\":\"ManyExampleOnly\",\"remember\":true}")
        return
      }
      assert_eq(req.path, target)
      assert_true(req.meth is Post)
      assert_eq(req.headers.get("Zotero-API-Key"), Some("ManyExampleOnly"))
      tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
      guard @json.parse(@utf8.decode(conn.read_all())) is Array(rows) else {
        fail("expected a note batch")
      }
      let first = lengths.is_empty()
      lengths.push(rows.length())
      let expected : Json = if first {
        { "itemType": "note", "note": "<p>Reading note</p>" }
      } else {
        { "itemType": "note", "note": "<p>Last note</p>" }
      }
      assert_true(rows.iter().all(row => row == expected))
      let successful : Map[String, Json] = Map([])
      let success : Map[String, Json] = Map([])
      for i in 0..<rows.length() {
        let key = if first {
          "ABCDEF" + (i / 8 + 2).to_string() + (i % 8 + 2).to_string()
        } else {
          "ZZZZ2345"
        }
        successful[i.to_string()] = {
          "key": key,
          "version": Json::number(0.0, repr="9007199254740997"),
          "library": {
            "type": "group",
            "id": Json::number(0.0, repr="9007199254740993"),
          },
          "data": expected,
        }
        success[i.to_string()] = Json::string(key)
      }
      let report : Json = {
        "successful": Json::object(successful),
        "success": Json::object(success),
        "failed": {},
        "unchanged": {},
      }
      conn.send_response(200, "Report", extra_headers={
        "Zotero-Server-ID": instance,
        "Last-Modified-Version": "42",
      })
      conn.text.write(report.stringify())
    },
    (client, paths) => {
      let drafts = Array::make(50, @sdk.NewItem::note(Text("Reading note")))
      drafts.push(@sdk.NewItem::note(Text("Last note")))
      let op = client.group_library(id).items().create_many(drafts)
      assert_true(paths.is_empty() && op.next_index() == Some(0))
      let grant = client.authorize("Synthetic group notes")
      assert_true(grant.remember)
      op.submit_next(grant)
      let first = op.outcomes()
      assert_eq(first.length(), 51)
      assert_true(first[50] is None && op.next_index() == Some(50))
      assert_eq(lengths, [50])
      for i in 0..<50 {
        assert_true(first[i] is Some(Created(_, v)) && v.0 == 9007199254740997L)
      }
      // Continue explicitly only after reviewing this successful batch.
      op.submit_next(grant)
      assert_true(op.next_index() is None)
      let completed = op.outcomes()
      assert_eq(completed.length(), 51)
      assert_true(
        completed[50] is Some(Created(k, v)) &&
        k.0 == "ZZZZ2345" &&
        v.0 == 9007199254740997L,
      )
      assert_eq(lengths, [50, 1])
      assert_eq(tokens.length(), 2)
      assert_true(tokens[0] != tokens[1])
      assert_eq(paths, [
        "/api/", "/api/local/authorize", "/api/", target, "/api/", target,
      ])
    },
    allow_write=true,
  )
}
