///|
async test "group create_batch resolves mixed report positions without trusting receipt libraries" {
  let id = "9007199254740993"
  let target = "/api/groups/\{id}/items"
  let parent = "ABCD2345"
  let reply_sentinel = "ReplyBodySentinel"
  let objects : Map[String, Json] = Map([])
  let keys : Map[String, Json] = Map([])
  for
    (index, library, key, p) in [
      (10, id, "EFGH2345", Some(parent)),
      (6, id, "BBBB2345", None),
      (2, "7", "CDEF2345", Some(parent)),
      (5, id, "BBBB2345", None),
      (3, "personal", "DEFG2345", None),
      (0, id, "FGHJ2345", Some(parent)),
      (4, id, "GHJK2345", Some("BCDE2345")),
      (7, id, "ABCD6789", None),
    ] {
    objects[index.to_string()] = group_batch_note(
      library,
      key,
      p,
      html=reply_sentinel,
    )
    keys[index.to_string()] = Json::string(key)
  }
  let report : Json = {
    "successful": Json::object(objects),
    "success": Json::object(keys),
    "failed": {
      "1": { "key": "", "message": "ServerTextSentinel", "code": 403 },
    },
    "unchanged": { "8": "JKLM2345" },
  }
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Fixture")
      let parent_key = @zotctl.ItemKey::parse(parent)
      let child = @zotctl.NewItem::note(
        Html("DraftBodySentinel"),
        parent=parent_key,
      )
      let note = @zotctl.NewItem::note(Html("DraftBodySentinel"))
      let items = group_batch_items(client, id)
      let drafts = [
        child, note, child, note, child, note, note, note, note, note, child,
      ]
      let op = items.create_batch(drafts)
      paths.clear()
      let result = op.submit(grant)
      assert_eq(result.length(), 11)
      assert_true(
        result[0] is Created(k, v) &&
        k.0 == "FGHJ2345" &&
        v.0 == 9007199254740997L,
      )
      assert_true(result[1] is Failed(403))
      assert_true(
        result[10] is Created(k, v) &&
        k.0 == "EFGH2345" &&
        v.0 == 9007199254740997L,
      )
      for
        (i, response) in [
          (2, ["CDEF2345"]),
          (3, ["DEFG2345"]),
          (4, ["GHJK2345"]),
          (5, ["BBBB2345"]),
          (6, ["BBBB2345"]),
          (7, []),
          (8, []),
          (9, []),
        ] {
        guard result[i] is Unknown(u) else { fail("missing unknown \{i}") }
        assert_eq(u.index, i)
        assert_eq(u.server_id.0, "writer")
        assert_true(u.library is Group(g) && g.0 == 9007199254740993L)
        let is_child = i == 2 || i == 4
        assert_eq(
          u.parent.map(k => k.0),
          if is_child {
            Some(parent)
          } else {
            None
          },
        )
        assert_eq(
          u.parent_version.map(v => v.0),
          if is_child {
            Some(9007199254740995L)
          } else {
            None
          },
        )
        assert_true(
          u.failure.reason is InvalidResponse &&
          u.failure.http_status == Some(200) &&
          u.failure.item_key is None &&
          u.checked_complete &&
          u.candidates.is_empty(),
        )
        assert_eq(u.response_keys.map(k => k.0), response)
        for
          sentinel in [
            "DraftBodySentinel",
            "ServerTextSentinel",
            reply_sentinel,
            "ABCD6789",
            tokens[0],
          ] {
          assert_false(@debug.to_string(u.failure).contains(sentinel))
        }
      }
      guard result[2] is Unknown(u) else { fail("missing unknown") }
      u.response_keys.clear()
      u.candidates.push(parent_key)
      result.clear()
      guard op.outcomes().unwrap()[2] is Unknown(saved) else {
        fail("missing snapshot")
      }
      assert_eq(saved.response_keys.map(k => k.0), ["CDEF2345"])
      assert_true(saved.candidates.is_empty())
      assert_eq(paths, [
        "/api/",
        target + "/" + parent,
        target,
        "/api/",
        group_batch_page(target, 0),
      ])
      // The otherwise identical receipt is accepted only with the requested ID.
      objects["2"] = group_batch_note(
        id,
        "CDEF2345",
        Some(parent),
        html=reply_sentinel,
      )
      paths.clear()
      let control = items.create_batch(drafts).submit(grant)
      assert_true(
        control[2] is Created(k, v) &&
        k.0 == "CDEF2345" &&
        v.0 == 9007199254740997L,
      )
      assert_eq(paths, [
        "/api/",
        target + "/" + parent,
        target,
        "/api/",
        group_batch_page(target, 0),
      ])
    },
    write_paths=[target],
    get=(req, conn) => {
      if req.path == target + "/" + parent {
        return group_write_parent(conn, id, "9007199254740995", key=parent)
      }
      assert_eq(req.path, group_batch_page(target, 0))
      batch_scan_page(conn, "0", [])
    },
  )
}

///|
async test "group create_batch distinguishes rejection from unconfirmed request responses" {
  let target = "/api/groups/7/items"
  for (status, id) in [(403, "writer"), (200, "switched"), (412, "writer")] {
    create_service(
      conn => {
        conn.send_response(status, "Synthetic", extra_headers={
          "Zotero-Server-ID": id,
          "Last-Modified-Version": "12",
        })
        conn.text.write(group_write_report("7", None).stringify())
      },
      (client, paths, tokens, _) => {
        let grant = client.authorize("Fixture")
        let op = group_batch_items(client, "7").create_batch(
          Array::make(2, @zotctl.NewItem::note(Html("BodySentinel"))),
        )
        paths.clear()
        if status == 403 {
          let f = group_batch_failure(op, grant)
          assert_true(f.reason is ReadOnly && f.http_status == Some(403))
          assert_true(
            op.outcomes() is Some([Rejected(a), Rejected(b)]) &&
            a.reason is ReadOnly &&
            b.reason is ReadOnly,
          )
        } else {
          guard op.submit(grant) is [Unknown(first), Unknown(second)] else {
            fail("expected two unknown positions")
          }
          for i, u in [first, second] {
            assert_true(
              u.index == i &&
              u.library is Group(g) &&
              g.0 == 7L &&
              u.server_id.0 == "writer",
            )
            assert_true(
              u.parent is None &&
              u.parent_version is None &&
              u.response_keys.is_empty() &&
              u.candidates.is_empty(),
            )
            assert_eq(u.failure.http_status, Some(status))
            assert_true(
              if status == 200 {
                u.failure.reason is InstanceChanged && !u.checked_complete
              } else {
                u.failure.reason is HttpError && u.checked_complete
              },
            )
            for
              sentinel in [
                "BodySentinel",
                "ReplyBodySentinel",
                "ABCD6789",
                tokens[0],
              ] {
              assert_false(@debug.to_string(u.failure).contains(sentinel))
            }
          }
        }
        assert_eq(
          paths,
          if status == 412 {
            ["/api/", target, "/api/", group_batch_page(target, 0)]
          } else {
            ["/api/", target]
          },
        )
        assert_eq(tokens.length(), 1)
        assert_true(group_batch_failure(op, grant).reason is InputError)
      },
      write_paths=[target],
      get=(req, conn) => {
        assert_eq(req.path, group_batch_page(target, 0))
        batch_scan_page(conn, "0", [])
      },
    )
  }
}
