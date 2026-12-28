///|
fn group_batch_items(
  client : @zotctl.Client,
  id : String,
) -> @zotctl.Items raise @zotctl.ClientError {
  client.group_library(@zotctl.GroupId::parse(id)).items()
}

///|
fn group_batch_note(
  id : String,
  key : String,
  parent : String?,
  html~ : String = "normalized",
) -> Json {
  let data : Map[String, Json] = { "itemType": "note", "note": html }
  if parent is Some(p) {
    data["parentItem"] = Json::string(p)
  }
  {
    "key": key,
    "version": Json::number(0.0, repr="9007199254740997"),
    "library": write_library(id),
    "data": Json::object(data),
  }
}

///|
async test "group create_batch copies ordered drafts and writes once to each selected group" {
  let mut id = "7"
  let mut doc = Json::empty_object()
  let small = "/api/groups/7/items"
  let big = "/api/groups/9007199254740993/items"
  create_service(
    conn => send_created(conn, doc),
    (client, paths, tokens, payloads) => {
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("BCDE2345")
      let note = @zotctl.NewItem::note(Text("读 & 写"))
      let child_a = @zotctl.NewItem::note(Html("A"), parent=a)
      let child_b = @zotctl.NewItem::note(Html("B"), parent=b)
      for size in [0, 51] {
        try
          group_batch_items(client, id).create_batch(Array::make(size, note))
        catch {
          @zotctl.ClientError(f) =>
            assert_true(
              f.reason is InputError &&
              f.operation == "items.create_batch" &&
              f.item_key is None &&
              f.http_status is None,
            )
        } noraise {
          _ => fail("expected invalid batch size")
        }
      }
      assert_true(paths.is_empty())
      let grant = client.authorize("Fixture")
      for
        (target, group, size) in [
          (small, "7", 1),
          (big, "9007199254740993", 50),
          (small, "7", 4),
          (big, "9007199254740993", 4),
        ] {
        id = group
        paths.clear()
        let mixed = size == 4
        let input = if mixed {
          [child_b, note, child_a, child_b]
        } else {
          Array::make(size, note)
        }
        let objects : Map[String, Json] = Map([])
        let keys : Map[String, Json] = Map([])
        for i in 0..<size {
          let key = "ABCDEF" + (i / 8 + 2).to_string() + (i % 8 + 2).to_string()
          let parent = if mixed {
            match i {
              0 | 3 => Some(b.0)
              2 => Some(a.0)
              _ => None
            }
          } else {
            None
          }
          objects[i.to_string()] = group_batch_note(id, key, parent)
          keys[i.to_string()] = Json::string(key)
        }
        doc = {
          "successful": Json::object(objects),
          "success": Json::object(keys),
          "failed": {},
          "unchanged": {},
        }
        let op = group_batch_items(client, id).create_batch(input)
        input[0] = @zotctl.NewItem::note(Text("replacement"))
        input.push(input[0])
        assert_true(paths.is_empty() && op.outcomes() is None)
        let result = op.submit(grant)
        assert_eq(result.length(), size)
        assert_true(
          result[0] is Created(k, v) &&
          k.0 == "ABCDEF22" &&
          v.0 == 9007199254740997L,
        )
        assert_true(
          result
          .iter()
          .all(out => out is Created(_, v) && v.0 == 9007199254740997L),
        )
        assert_eq(
          paths,
          if mixed {
            ["/api/", target + "/BCDE2345", target + "/ABCD2345", target]
          } else {
            ["/api/", target]
          },
        )
        let standalone : Json = {
          "itemType": "note",
          "note": "<p>读 &amp; 写</p>",
        }
        let child1 : Json = {
          "itemType": "note",
          "note": "B",
          "parentItem": b.0,
        }
        let child2 : Json = {
          "itemType": "note",
          "note": "A",
          "parentItem": a.0,
        }
        let expected = if mixed {
          [child1, standalone, child2, child1]
        } else {
          Array::make(size, standalone)
        }
        assert_eq(payloads.pop(), Some(Json::array(expected)))
      }
      assert_eq(tokens.length(), 4)
      for i in 0..<tokens.length() {
        assert_true(tokens[i] != "ABCD6789")
        for j in 0..<i {
          assert_true(tokens[i] != tokens[j])
        }
      }
    },
    write_paths=[small, big],
    get=(req, conn) => {
      let target = "/api/groups/\{id}/items/"
      assert_true(
        req.path == target + "ABCD2345" || req.path == target + "BCDE2345",
      )
      let version = if id == "7" { "7" } else { "9007199254740995" }
      group_write_parent(
        conn,
        id,
        version,
        key=req.path[target.length():].to_owned(),
      )
    },
  )
}

///|
async fn group_batch_failure(
  op : @zotctl.CreateBatchOperation,
  grant : @zotctl.Authorization,
) -> @zotctl.Failure {
  try op.submit(grant) catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected batch rejection")
  }
}

///|
async test "group create_batch validates later parents before spending a single-use grant" {
  let target = "/api/groups/7/items"
  let mut state = 404
  let report : Json = {
    "successful": {
      "0": group_batch_note("7", "EFGH2345", Some("ABCD2345")),
      "1": group_batch_note("7", "FGHJ2345", Some("BCDE2345")),
    },
    "success": { "0": "EFGH2345", "1": "FGHJ2345" },
    "failed": {},
    "unchanged": {},
  }
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Fixture")
      let a = @zotctl.NewItem::note(
        Html("A"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let b = @zotctl.NewItem::note(
        Html("B"),
        parent=@zotctl.ItemKey::parse("BCDE2345"),
      )
      let op = group_batch_items(client, "7").create_batch([a, b])
      for code in [404, 200] {
        state = code
        paths.clear()
        let f = group_batch_failure(op, grant)
        if code == 404 {
          assert_true(
            f.reason is NotFound && f.item_key.map(k => k.0) == Some("BCDE2345"),
          )
        } else {
          assert_true(f.reason is InvalidResponse && f.item_key is None)
        }
        assert_eq(f.operation, "items.get")
        assert_eq(f.http_status, Some(code))
        assert_true(op.outcomes() is None && tokens.is_empty())
        assert_eq(paths, ["/api/", target + "/ABCD2345", target + "/BCDE2345"])
      }
      state = 0
      paths.clear()
      assert_true(
        op.submit(grant) is [Created(a, _), Created(b, _)] &&
        a.0 == "EFGH2345" &&
        b.0 == "FGHJ2345",
      )
      assert_eq(tokens.length(), 1)
      assert_eq(paths, [
        "/api/",
        target + "/ABCD2345",
        target + "/BCDE2345",
        target,
      ])
      paths.clear()
      assert_true(group_batch_failure(op, grant).reason is InputError)
      assert_true(
        group_batch_failure(
          client.personal_library().items().create_batch([a]),
          grant,
        ).reason
        is AuthRequired,
      )
      assert_true(
        group_batch_failure(
          group_batch_items(client, "8").create_batch([b]),
          grant,
        ).reason
        is AuthRequired,
      )
      assert_true(paths.is_empty())
    },
    remember=false,
    write_paths=[target],
    get=(req, conn) => {
      if req.path == target + "/ABCD2345" {
        group_write_parent(conn, "7", "7")
      } else if req.path == target + "/BCDE2345" {
        if state == 404 {
          conn.send_response(404, "Missing")
        } else {
          let id = if state == 200 { "8" } else { "7" }
          group_write_parent(conn, id, "7", key="BCDE2345")
        }
      } else {
        fail("unexpected group batch read")
      }
    },
  )
}

///|
fn assert_group_batch_input(f : @zotctl.Failure) -> Unit raise {
  assert_true(
    f.reason is InputError &&
    f.operation == "items.create_batch" &&
    f.item_key is None &&
    f.http_status is None,
  )
}

///|
async test "group create_batch rejects exact identifier collisions before service and grant checks" {
  let mut key = "7"
  let report = group_write_report("17", None)
  let ok_path = "/api/groups/17/items"
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let body_sentinel = "Hidden fixture body"
      let note = @zotctl.NewItem::note(Text(body_sentinel))
      let grant = client.authorize("Fixture")
      paths.clear()
      let collision = group_batch_items(client, "7").create_batch([note])
      assert_group_batch_input(group_batch_failure(collision, grant))
      assert_true(paths.is_empty() && collision.outcomes() is None)
      create_service(
        _ => fail("unexpected write"),
        (other, other_paths, _, _) => {
          let exact = group_batch_items(other, "7").create_batch([note])
          assert_group_batch_input(group_batch_failure(exact, grant))
          assert_true(exact.outcomes() is None)
          let changed = group_batch_items(other, "17").create_batch([note])
          let failure = group_batch_failure(changed, grant)
          assert_true(
            failure.reason is InstanceChanged &&
            failure.item_key is None &&
            failure.http_status is None,
          )
          assert_true(
            changed.outcomes() is None &&
            paths.is_empty() &&
            other_paths.is_empty(),
          )
        },
        nested=true,
      )
      assert_true(
        group_batch_items(client, "17").create_batch([note]).submit(grant)
        is [Created(_, _)],
      )
      assert_eq(paths, ["/api/", ok_path])
      paths.clear()
      assert_group_batch_input(group_batch_failure(collision, grant))
      assert_true(paths.is_empty() && collision.outcomes() is None)
      key = "BCDE2345"
      let next_grant = client.authorize("Fixture")
      paths.clear()
      let a = @zotctl.NewItem::note(
        Html("A"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let b = @zotctl.NewItem::note(
        Html(body_sentinel),
        parent=@zotctl.ItemKey::parse(key),
      )
      let parent_collision = group_batch_items(client, "17").create_batch([a, b])
      let failure = group_batch_failure(parent_collision, next_grant)
      assert_group_batch_input(failure)
      assert_false(@debug.to_string(failure).contains(key))
      assert_false(@debug.to_string(failure).contains(body_sentinel))
      assert_true(paths.is_empty() && parent_collision.outcomes() is None)
      assert_true(
        group_batch_items(client, "17").create_batch([note]).submit(next_grant)
        is [Created(_, _)],
      )
      assert_eq(paths, ["/api/", ok_path])
      assert_eq(tokens.length(), 2)
    },
    remember=false,
    active_key=() => key,
    write_paths=[ok_path],
  )
}
