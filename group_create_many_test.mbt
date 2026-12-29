///|
async test "group create_many dispatches explicit immutable chunks in the selected library" {
  let target = "/api/groups/9007199254740993/items"
  let id = "9007199254740993"
  let mut reply = Json::empty_object()
  let a = "ABCD2345"
  let b = "BCDE2345"
  create_service(
    conn => send_created(conn, reply),
    (client, paths, tokens, payloads) => {
      let items = group_batch_items(client, id)
      let grant = client.authorize("Synthetic group chunks")
      paths.clear()
      let empty = items.create_many([])
      assert_true(empty.next_index() is None && empty.outcomes().is_empty())
      let f = many_error(empty, grant)
      assert_true(f.reason is InputError && f.operation == "items.create_many")
      for (size, lengths) in [(51, [50, 1]), (101, [50, 50, 1])] {
        paths.clear()
        let child_a = @zotctl.NewItem::note(
          Text("读 & 写"),
          parent=@zotctl.ItemKey::parse(a),
        )
        let child_b = @zotctl.NewItem::note(
          Html("<p>Other</p>"),
          parent=@zotctl.ItemKey::parse(b),
        )
        let drafts = Array::make(size, child_a)
        drafts[1] = child_b
        drafts[50] = child_b
        let op = items.create_many(drafts)
        drafts[0] = child_b
        drafts.clear()
        assert_true(paths.is_empty() && op.next_index() == Some(0))
        let mut sent = 0
        for length in lengths {
          let expected : Array[Json] = Array::makei(length, i => {
            let parent = if sent + i == 1 || sent + i == 50 { b } else { a }
            {
              "itemType": "note",
              "parentItem": parent,
              "note": if parent == a {
                "<p>读 &amp; 写</p>"
              } else {
                "<p>Other</p>"
              },
            }
          })
          reply = group_many_report(id, expected)
          paths.clear()
          let prior_posts = tokens.length()
          op.submit_next(grant)
          assert_eq(tokens.length(), prior_posts + 1)
          assert_eq(payloads.length(), prior_posts + 1)
          assert_eq(payloads[prior_posts], Json::array(expected))
          assert_eq(
            paths,
            if sent == 0 {
              ["/api/", target + "/" + a, target + "/" + b, target]
            } else if sent == 50 && length == 50 {
              ["/api/", target + "/" + b, target + "/" + a, target]
            } else {
              ["/api/", target + "/" + (if sent == 50 { b } else { a }), target]
            },
          )
          sent += length
          assert_eq(
            op.next_index(),
            if sent == size {
              None
            } else {
              Some(sent)
            },
          )
          let snapshot = op.outcomes()
          assert_eq(snapshot.length(), size)
          for i, result in snapshot {
            assert_true(
              if i < sent {
                result is Some(Created(_, v)) && v.0 == 9007199254740997L
              } else {
                result is None
              },
            )
          }
        }
        paths.clear()
        let f = many_error(op, grant)
        assert_true(
          f.reason is InputError && f.operation == "items.create_many",
        )
        assert_true(paths.is_empty())
      }
      assert_eq(tokens.length(), 5)
      assert_eq(Set::from_array(tokens).length(), 5)
    },
    write_paths=[target],
    get=(req, conn) => {
      let key = req.path[target.length() + 1:].to_owned()
      assert_true(key == a || key == b)
      group_write_parent(conn, id, "9007199254740995", key~)
    },
  )
}

///|
fn group_many_report(id : String, payload : Array[Json]) -> Json raise {
  let objects : Map[String, Json] = Map([])
  let keys : Map[String, Json] = Map([])
  for i, row in payload {
    guard row is { "note": String(html), .. } else { fail("expected draft") }
    let parent = match row {
      { "parentItem": String(p), .. } => Some(p)
      _ => None
    }
    let key = batch_fixture_key(i)
    objects[i.to_string()] = group_batch_note(id, key, parent, html~)
    keys[i.to_string()] = Json::string(key)
  }
  {
    "successful": Json::object(objects),
    "success": Json::object(keys),
    "failed": {},
    "unchanged": {},
  }
}

///|
async test "group create_many keeps interleaved operations on their original libraries" {
  let a = "/api/groups/9007199254740993/items"
  let b = "/api/groups/7/items"
  let key = "ABCD2345"
  create_service(
    conn => send_created(conn, Json::empty_object()),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Synthetic interleaved groups")
      let draft = @zotctl.NewItem::note(
        Html("match"),
        parent=@zotctl.ItemKey::parse(key),
      )
      let left = group_batch_items(client, "9007199254740993").create_many(
        Array::make(51, draft),
      )
      let right = group_batch_items(client, "7").create_many(
        Array::make(51, draft),
      )
      for
        (op, position, path, group, version) in [
          (left, 0, a, 9007199254740993L, 9007199254740995L),
          (right, 0, b, 7L, 7L),
          (left, 50, a, 9007199254740993L, 9007199254740995L),
        ] {
        paths.clear()
        op.submit_next(grant)
        let results = op.outcomes()
        assert_eq(results.length(), 51)
        guard results[position] is Some(Unknown(u)) else {
          fail("expected unconfirmed note")
        }
        assert_true(
          u.index == position &&
          u.library is Group(id) &&
          id.0 == group &&
          u.parent_version is Some(v) &&
          v.0 == version,
        )
        assert_eq(paths, [
          "/api/",
          path + "/" + key,
          path,
          "/api/",
          group_batch_page(path, 0),
        ])
      }
      assert_true(left.next_index() is None && right.next_index() == Some(50))
      assert_eq(tokens.length(), 3)
    },
    write_paths=[a, b],
    get=(req, conn) => {
      if req.path.contains("?") {
        batch_scan_page(conn, "0", [])
      } else if req.path == a + "/" + key {
        group_write_parent(conn, "9007199254740993", "9007199254740995")
      } else {
        assert_eq(req.path, b + "/" + key)
        group_write_parent(conn, "7", "7")
      }
    },
  )
}

///|
fn group_many_prefix(
  outcomes : Array[@zotctl.CreateOutcome?],
  length : Int32,
) -> String {
  let rows : Array[Json] = Array::makei(length, i => {
    match outcomes[i] {
      None => { "state": "pending" }
      Some(Created(key, version)) =>
        { "state": "created", "key": key.0, "version": version.0.to_string() }
      Some(Failed(code)) => { "state": "failed", "status": code }
      Some(Rejected(f)) =>
        { "state": "rejected", "failure": @debug.to_string(f) }
      Some(Unknown(u)) =>
        {
          "state": "unknown",
          "index": u.index,
          "server": u.server_id.0,
          "library": match u.library {
            Personal => "personal"
            Group(g) => "group:\{g.0}"
          },
          "parent": u.parent.map(p => p.0).unwrap_or(""),
          "parent_version": u.parent_version
          .map(v => v.0.to_string())
          .unwrap_or(""),
          "failure": @debug.to_string(u.failure),
          "response_keys": u.response_keys.map(k => k.0),
          "candidates": u.candidates.map(k => k.0),
          "checked_complete": u.checked_complete,
        }
    }
  })
  Json::array(rows).stringify()
}

///|
async test "group create_many maps mixed group receipts and one scoped scan to global positions" {
  let id = "9007199254740993"
  let target = "/api/groups/\{id}/items"
  let a = "ABCD2345"
  let b = "BCDE2345"
  let html = "same"
  for
    (wrong_report, wrong_page) in [
      (false, false),
      (false, true),
      (true, false),
      (true, true),
    ] {
    let first_payload : Array[Json] = Array::make(50, { "note": html })
    let mut reply = group_many_report(id, first_payload)
    create_service(
      conn => send_created(conn, reply),
      (client, paths, tokens, _) => {
        let grant = client.authorize("Synthetic mixed group")
        let draft = @zotctl.NewItem::note(Html(html))
        let child_a = @zotctl.NewItem::note(
          Html(html),
          parent=@zotctl.ItemKey::parse(a),
        )
        let child_b = @zotctl.NewItem::note(
          Html(html),
          parent=@zotctl.ItemKey::parse(b),
        )
        let drafts = Array::make(101, draft)
        drafts[50] = child_a
        drafts[52] = child_a
        drafts[53] = child_b
        let op = group_batch_items(client, id).create_many(drafts)
        op.submit_next(grant)
        let first = op.outcomes()
        assert_eq(first.length(), 101)
        reply = {
          "successful": {
            "2": group_batch_note(id, "CCCC2345", Some(a), html~),
            "0": group_batch_note(
              if wrong_report {
                "7"
              } else {
                id
              },
              "DDDD2345",
              Some(a),
              html~,
            ),
          },
          "success": { "3": "EEEE2345", "2": "CCCC2345", "0": "DDDD2345" },
          "failed": { "1": { "key": "", "code": 403, "message": "synthetic" } },
          "unchanged": {},
        }
        paths.clear()
        op.submit_next(grant)
        let second = op.outcomes()
        assert_eq(second.length(), 101)
        let prefix = group_many_prefix(second, 100)
        for i in 0..<50 {
          assert_true(
            first[i] is Some(Created(k, v)) &&
            second[i] is Some(Created(s, w)) &&
            k.0 == s.0 &&
            v.0 == w.0,
          )
        }
        assert_true(
          second[51] is Some(Failed(403)) &&
          second[52] is Some(Created(k, _)) &&
          k.0 == "CCCC2345",
        )
        for
          (index, parent, hint, candidate) in [
            (50, a, "DDDD2345", "FFFF2345"),
            (53, b, "EEEE2345", "GGGG2345"),
          ] {
          if index == 50 && !wrong_report {
            assert_true(
              second[index] is Some(Created(k, v)) &&
              k.0 == hint &&
              v.0 == 9007199254740997L,
            )
            continue
          }
          guard second[index] is Some(Unknown(u)) else {
            fail("missing unknown")
          }
          assert_true(
            u.index == index &&
            u.library is Group(g) &&
            g.0 == 9007199254740993L &&
            u.server_id.0 == "writer",
          )
          assert_true(
            u.parent is Some(p) &&
            p.0 == parent &&
            u.parent_version is Some(v) &&
            v.0 == 9007199254740995L,
          )
          assert_true(
            u.failure.reason is InvalidResponse &&
            u.failure.http_status == Some(200),
          )
          assert_eq(u.response_keys.map(k => k.0), [hint])
          let expected = if index == 53 && !wrong_page {
            [candidate, "HHHH2345"]
          } else {
            [candidate]
          }
          assert_eq(u.candidates.map(k => k.0), expected)
          assert_eq(u.checked_complete, !wrong_page)
          u.candidates.clear()
          u.response_keys.clear()
          second[index] = None
        }
        let after_mutation = op.outcomes()
        assert_eq(after_mutation.length(), 101)
        assert_eq(group_many_prefix(after_mutation, 100), prefix)
        assert_eq(paths, [
          "/api/",
          target + "/" + a,
          target + "/" + b,
          target,
          "/api/",
          group_batch_page(target, 0),
          group_batch_page(target, 5),
        ])
        assert_true(
          first[50] is None &&
          second[100] is None &&
          op.next_index() == Some(100),
        )
        assert_eq(tokens.length(), 2)
        reply = group_many_report(id, [{ "note": html }])
        paths.clear()
        op.submit_next(grant)
        let completed = op.outcomes()
        assert_eq(completed.length(), 101)
        assert_eq(group_many_prefix(completed, 100), prefix)
        assert_eq(paths, ["/api/", target])
        assert_eq(tokens.length(), 3)
        assert_true(
          op.next_index() is None &&
          completed[100] is Some(Created(_, _)) &&
          completed[51] is Some(Failed(403)),
        )
      },
      write_paths=[target],
      get=(req, conn) => {
        if req.path == target + "/" + a || req.path == target + "/" + b {
          return group_write_parent(
            conn,
            id,
            "9007199254740995",
            key=req.path[target.length() + 1:].to_owned(),
          )
        }
        if req.path == group_batch_page(target, 0) {
          return batch_scan_page(conn, "6", [
            group_batch_note(id, batch_fixture_key(0), Some(a), html~),
            group_batch_note(id, "CCCC2345", Some(a), html~),
            group_batch_note(id, "FFFF2345", Some(a), html~),
            group_batch_note(id, "GGGG2345", Some(b), html~),
            group_batch_note(id, "JJJJ2345", None, html~),
          ])
        }
        assert_eq(req.path, group_batch_page(target, 5))
        batch_scan_page(conn, "6", [
          group_batch_note(
            if wrong_page {
              "7"
            } else {
              id
            },
            "HHHH2345",
            Some(b),
            html~,
          ),
        ])
      },
    )
  }
}

///|
async test "group create_many protects secrets from a failed group parent preflight" {
  let id = "7"
  let target = "/api/groups/7/items"
  let old = "BCDE6789"
  let parent = "ABCD2345"
  let secret_text = "Synthetic sensitive body"
  let service_text = "Synthetic sensitive service reply"
  let mut key = "FirstSynthetic"
  let mut missing = true
  let mut reply = group_many_report(id, Array::make(50, { "note": "first" }))
  create_service(
    conn => send_created(conn, reply),
    (client, paths, tokens, _) => {
      let first = client.authorize("Synthetic first")
      let items = group_batch_items(client, id)
      let note = @zotctl.NewItem::note(Html(secret_text))
      let child = @zotctl.NewItem::note(
        Html(secret_text),
        parent=@zotctl.ItemKey::parse(parent),
      )
      let drafts = Array::make(101, note)
      drafts[50] = child
      drafts[100] = @zotctl.NewItem::note(
        Html(secret_text),
        parent=@zotctl.ItemKey::parse(old),
      )
      let op = items.create_many(drafts)
      op.submit_next(first)
      key = old
      let old_grant = client.authorize("Synthetic preflight")
      paths.clear()
      let failure = many_error(op, old_grant)
      assert_true(
        failure.reason is NotFound && failure.http_status == Some(404),
      )
      assert_false(@debug.to_string(failure).contains(service_text))
      assert_eq(paths, ["/api/", target + "/" + parent])
      let unsent = op.outcomes()
      assert_eq(unsent.length(), 101)
      assert_true(
        op.next_index() == Some(50) &&
        unsent[50] is None &&
        tokens.length() == 1,
      )
      key = "ReplacementSynthetic"
      let next = client.authorize("Synthetic replacement")
      missing = false
      reply = {
        "successful": {
          "0": group_batch_note(id, old, Some(parent), html=secret_text),
        },
        "success": { "0": old },
        "failed": {},
        "unchanged": {},
      }
      paths.clear()
      op.submit_next(next)
      assert_eq(paths, [
        "/api/",
        target + "/" + parent,
        target,
        "/api/",
        group_batch_page(target, 0),
      ])
      let recovered = op.outcomes()
      assert_eq(recovered.length(), 101)
      assert_true(
        op.next_index() == Some(100) &&
        tokens.length() == 2 &&
        recovered[100] is None,
      )
      guard recovered[50] is Some(Unknown(u)) else {
        fail("secret confirmed as key")
      }
      assert_true(
        u.failure.reason is InvalidResponse && u.response_keys.is_empty(),
      )
      assert_eq(u.candidates.map(k => k.0), ["FFFF2345"])
      for secret in [old, secret_text, service_text] {
        assert_false(@debug.to_string(u.failure).contains(secret))
      }
      key = "ThirdSynthetic"
      let third = client.authorize("Synthetic third")
      paths.clear()
      let f = many_error(op, third)
      assert_group_batch_input(f)
      assert_false(@debug.to_string(f).contains(old))
      let blocked = op.outcomes()
      assert_eq(blocked.length(), 101)
      assert_true(
        paths.is_empty() && op.next_index() == Some(100) && blocked[100] is None,
      )
      // The original single-use grant was not spent by the failed preflight.
      key = old
      reply = group_many_report(id, [{ "note": "standalone" }])
      let proof = items.create_many([note])
      proof.submit_next(old_grant)
      assert_true(
        proof.outcomes() is [Some(Created(_, _))] && tokens.length() == 3,
      )
    },
    remember=false,
    active_key=() => key,
    write_paths=[target],
    get=(req, conn) => {
      if req.path == target + "/" + parent {
        if missing {
          conn.send_response(404, "Missing")
          conn.text.write(service_text)
        } else {
          group_write_parent(conn, id, "7")
        }
      } else {
        assert_eq(req.path, group_batch_page(target, 0))
        batch_scan_page(conn, "2", [
          group_batch_note(id, old, Some(parent), html=secret_text),
          group_batch_note(id, "FFFF2345", Some(parent), html=secret_text),
        ])
      }
    },
  )
}

///|
async test "group create_many rejects a colliding group ID before service mismatch or spent grants" {
  let target = "/api/groups/17/items"
  let report = group_many_report("17", [{ "note": "standalone" }])
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let note = @zotctl.NewItem::note(Text("Synthetic private note"))
      let grant = client.authorize("Synthetic collision")
      let collision = group_batch_items(client, "7").create_many([note])
      paths.clear()
      assert_group_batch_input(many_error(collision, grant))
      assert_true(
        paths.is_empty() &&
        collision.next_index() == Some(0) &&
        collision.outcomes() is [None],
      )
      let other_group = group_batch_items(client, "17").create_many([note])
      let mut report_size = 50
      create_service(
        conn => {
          send_created(
            conn,
            group_many_report(
              "7",
              Array::make(report_size, { "note": "standalone" }),
            ),
          )
        },
        nested=true,
        key="NoncollidingSynthetic",
        remember=false,
        write_paths=["/api/groups/7/items"],
        (other, foreign_paths, foreign_tokens, _) => {
          let foreign = group_batch_items(other, "7").create_many(
            Array::make(51, note),
          )
          let first = other.authorize("Synthetic first foreign batch")
          foreign.submit_next(first)
          foreign_paths.clear()
          let initial = foreign.outcomes()
          assert_eq(initial.length(), 51)
          assert_true(initial[49] is Some(Created(_, _)) && initial[50] is None)
          let before_collision = group_many_prefix(initial, 51)
          async fn check_foreign_collision(expected_local_posts : Int32) {
            assert_group_batch_input(many_error(foreign, grant))
            let unchanged = foreign.outcomes()
            assert_eq(unchanged.length(), 51)
            assert_eq(group_many_prefix(unchanged, 51), before_collision)
            assert_true(foreign.next_index() == Some(50))
            assert_true(paths.is_empty() && foreign_paths.is_empty())
            assert_eq(tokens.length(), expected_local_posts)
            assert_eq(foreign_tokens.length(), 1)
          }
          check_foreign_collision(0)
          // Both local and cross-port collisions left the single-use grant intact.
          other_group.submit_next(grant)
          assert_eq(paths, ["/api/", target])
          assert_true(other_group.outcomes() is [Some(Created(_, _))])
          paths.clear()
          assert_group_batch_input(many_error(collision, grant))
          assert_true(paths.is_empty() && foreign_paths.is_empty())
          assert_true(
            collision.next_index() == Some(0) && collision.outcomes() is [None],
          )
          check_foreign_collision(1)
          let fresh = other.authorize("Synthetic noncolliding")
          foreign_paths.clear()
          report_size = 1
          foreign.submit_next(fresh)
          assert_eq(foreign_paths, ["/api/", "/api/groups/7/items"])
          let completed = foreign.outcomes()
          assert_eq(completed.length(), 51)
          assert_true(
            foreign.next_index() is None &&
            completed[50] is Some(Created(_, _)) &&
            foreign_tokens.length() == 2,
          )
        },
      )
      assert_eq(tokens.length(), 1)
    },
    remember=false,
    key="7",
    write_paths=[target],
  )
}

///|
async test "empty and exhausted group create_many do not spend single-use grants" {
  let target = "/api/groups/7/items"
  let report = group_many_report("7", [{ "note": "standalone" }])
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let items = group_batch_items(client, "7")
      let note = @zotctl.NewItem::note(Text("Synthetic note"))
      let empty = items.create_many([])
      let exhausted = items.create_many([note])
      for
        (op, ready) in [
          (empty, exhausted),
          (exhausted, items.create_many([note])),
        ] {
        let grant = client.authorize("Synthetic single-use")
        paths.clear()
        assert_true(op.next_index() is None)
        let f = many_error(op, grant)
        assert_true(
          f.reason is InputError && f.operation == "items.create_many",
        )
        assert_true(paths.is_empty())
        ready.submit_next(grant)
        assert_eq(paths, ["/api/", target])
        assert_true(ready.outcomes() is [Some(Created(_, _))])
      }
      assert_eq(tokens.length(), 2)
    },
    remember=false,
    write_paths=[target],
  )
}
