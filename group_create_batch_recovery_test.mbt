///|
fn group_batch_page(target : String, offset : Int32) -> String {
  target + "?start=\{offset}&limit=100&sort=dateModified&direction=desc"
}

///|
async test "group create_batch shares one scoped recovery scan and keeps incomplete evidence" {
  let id = "9007199254740993"
  let target = "/api/groups/\{id}/items"
  let a = "ABCD2345"
  let b = "BCDE2345"
  let confirmed = "EFGH2345"
  let report = group_write_report(id, Some(a))
  for mode in ["stable", "foreign", "missing instance", "duplicate"] {
    create_service(
      conn => send_created(conn, report),
      (client, paths, tokens, _) => {
        let grant = client.authorize("Fixture")
        let child_a = @zotctl.NewItem::note(
          Html("match"),
          parent=@zotctl.ItemKey::parse(a),
        )
        let child_b = @zotctl.NewItem::note(
          Html("match"),
          parent=@zotctl.ItemKey::parse(b),
        )
        let op = group_batch_items(client, id).create_batch([
          child_a, child_a, child_b, child_a,
        ])
        paths.clear()
        guard op.submit(grant)
          is [Created(k, _), Unknown(u), Unknown(v), Unknown(duplicate)] else {
          fail("expected per-position evidence")
        }
        assert_eq(k.0, confirmed)
        for evidence in [u, v, duplicate] {
          assert_true(evidence.library is Group(g) && g.0 == 9007199254740993L)
          assert_true(evidence.failure.reason is InvalidResponse)
          assert_eq(evidence.checked_complete, mode == "stable")
        }
        let expected = if mode == "stable" {
          ["BBBB2345", "CCCC2345"]
        } else {
          ["BBBB2345"]
        }
        assert_eq(u.candidates.map(k => k.0), expected)
        assert_eq(duplicate.candidates.map(k => k.0), expected)
        assert_eq(v.candidates.map(k => k.0), ["DDDD2345"])
        assert_eq(paths, [
          "/api/",
          target + "/" + a,
          target + "/" + b,
          target,
          "/api/",
          group_batch_page(target, 0),
          group_batch_page(target, 7),
        ])
        assert_eq(tokens.length(), 1)
      },
      write_paths=[target],
      get=(req, conn) => {
        if req.path == target + "/" + a {
          return group_write_parent(conn, id, "9007199254740995", key=a)
        }
        if req.path == target + "/" + b {
          return group_write_parent(conn, id, "9007199254740995", key=b)
        }
        if req.path == group_batch_page(target, 0) {
          let deleted : Json = {
            "key": "KKKK2345",
            "version": 7,
            "library": write_library(id),
            "data": {
              "itemType": "note",
              "note": "match",
              "parentItem": a,
              "deleted": true,
            },
          }
          return batch_scan_page(conn, "8", [
            group_batch_note(id, "BBBB2345", Some(a), html="match"),
            group_batch_note(id, "DDDD2345", Some(b), html="match"),
            group_batch_note(id, confirmed, Some(a), html="match"),
            group_batch_note(id, "ABCD6789", Some(a), html="match"),
            group_batch_note(id, "GGGG2345", None, html="match"),
            group_batch_note(id, "HHHH2345", Some(a), html="different"),
            deleted,
          ])
        }
        assert_eq(req.path, group_batch_page(target, 7))
        let row = group_batch_note(
          if mode == "foreign" {
            "7"
          } else {
            id
          },
          if mode == "duplicate" {
            "BBBB2345"
          } else {
            "CCCC2345"
          },
          Some(a),
          html="match",
        )
        if mode == "missing instance" {
          conn.send_response(200, "Page", extra_headers={
            "Last-Modified-Version": "12",
            "Total-Results": "8",
          })
          conn.text.write(Json::array([row]).stringify())
        } else {
          batch_scan_page(conn, "8", [row])
        }
      },
    )
  }
}
