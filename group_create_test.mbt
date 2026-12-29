///|
fn write_library(id : String) -> Json {
  if id == "personal" {
    { "type": "user", "id": 0 }
  } else {
    { "type": "group", "id": Json::number(0.0, repr=id) }
  }
}

///|
fn group_write_report(id : String, parent : String?) -> Json {
  let data : Map[String, Json] = {
    "itemType": "note",
    "note": "ReplyBodySentinel",
  }
  if parent is Some(key) {
    data["parentItem"] = Json::string(key)
  }
  {
    "successful": {
      "0": {
        "key": "EFGH2345",
        "version": Json::number(9007199254740997.0, repr="9007199254740997"),
        "library": write_library(id),
        "data": Json::object(data),
      },
    },
    "success": { "0": "EFGH2345" },
    "failed": {},
    "unchanged": {},
  }
}

///|
async fn group_write_parent(
  conn : @http.ServerConnection,
  id : String,
  version : String,
  key~ : String = "ABCD2345",
) -> Unit {
  conn.send_response(200, "Parent", extra_headers={
    "Zotero-Server-ID": "writer",
    "Last-Modified-Version": version,
  })
  let item : Json = {
    "key": key,
    "version": @json.parse(version, preserve_number_repr=true),
    "library": write_library(id),
    "data": { "itemType": "book", "title": "Synthetic parent" },
  }
  conn.text.write(item.stringify())
}

///|
async test "group Items::create submits only the selected library with an exact draft" {
  let targets = [
    "/api/groups/7/items", "/api/groups/9007199254740993/items", "/api/users/0/items",
  ]
  let mut id = "7"
  let mut parent : String? = None
  create_service(
    conn => send_created(conn, group_write_report(id, parent)),
    (client, paths, tokens, payloads) => {
      let standalone = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .create(@zotctl.NewItem::note(Text("读 & 写")))
      assert_true(standalone.outcome() is None && paths.is_empty())
      let grant = client.authorize("Synthetic group writer")
      paths.clear()
      assert_true(
        standalone.submit(grant) is Created(k, v) &&
        k.0 == "EFGH2345" &&
        v.0 == 9007199254740997L,
      )
      assert_eq(paths, ["/api/", targets[0]])
      assert_eq(
        payloads.pop(),
        Some([{ "itemType": "note", "note": "<p>读 &amp; 写</p>" }]),
      )
      parent = Some("ABCD2345")
      let draft = @zotctl.NewItem::note(
        Text("读 & 写"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      for
        (target, observed, version) in [
          (targets[1], "9007199254740993", 9007199254740995L),
          (targets[2], "personal", 2L),
          (targets[0], "7", 7L),
        ] {
        id = observed
        let library = if observed == "personal" {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse(observed))
        }
        let items = library.items()
        let op = items.create(draft)
        paths.clear()
        assert_true(op.outcome() is None && paths.is_empty())
        let preview = items.preview_create(draft)
        assert_true(preview.parent_version is Some(v) && v.0 == version)
        assert_true(
          op.submit(grant) is Created(k, v) &&
          k.0 == "EFGH2345" &&
          v.0 == 9007199254740997L,
        )
        assert_true(
          op.outcome() is Some(Created(k, v)) &&
          k.0 == "EFGH2345" &&
          v.0 == 9007199254740997L,
        )
        assert_eq(paths, [
          "/api/",
          target + "/ABCD2345",
          "/api/",
          target + "/ABCD2345",
          target,
        ])
        assert_eq(
          payloads.pop(),
          Some([
            {
              "itemType": "note",
              "note": "<p>读 &amp; 写</p>",
              "parentItem": "ABCD2345",
            },
          ]),
        )
      }
      assert_eq(tokens.length(), 4)
      for i in 0..<tokens.length() {
        for j in 0..<i {
          assert_true(tokens[i] != tokens[j])
        }
      }
    },
    write_paths=targets,
    get=(req, conn) => {
      let (path, version) = match id {
        "7" => (targets[0], "7")
        "personal" => (targets[2], "2")
        _ => (targets[1], "9007199254740995")
      }
      assert_eq(req.path, path + "/ABCD2345")
      group_write_parent(conn, id, version)
    },
  )
}

///|
async test "group CreateOperation preflight failures preserve one use across libraries" {
  let path = "/api/groups/7/items"
  let mut parent_state = "missing"
  let mut instance = "writer"
  create_service(
    conn => send_created(conn, group_write_report("7", Some("ABCD2345"))),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Synthetic group writer")
      let draft = @zotctl.NewItem::note(
        Text("Body"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let op = items.create(draft)
      paths.clear()
      for (state, status) in [("missing", 404), ("foreign", 200)] {
        parent_state = state
        let f = refused(op, grant)
        assert_true(
          if status == 404 {
            f.reason is NotFound
          } else {
            f.reason is InvalidResponse
          },
        )
        assert_eq(f.operation, "items.get")
        assert_eq(f.http_status, Some(status))
        assert_eq(
          f.item_key.map(k => k.0),
          if status == 404 {
            Some("ABCD2345")
          } else {
            None
          },
        )
        assert_true(op.outcome() is None && tokens.is_empty())
        assert_eq(paths, ["/api/", path + "/ABCD2345"])
        paths.clear()
      }
      instance = "switched"
      let changed = refused(op, grant)
      assert_true(changed.reason is InstanceChanged)
      assert_eq(changed.operation, "server_info")
      assert_eq(changed.http_status, Some(200))
      assert_true(
        changed.item_key is None && op.outcome() is None && tokens.is_empty(),
      )
      assert_eq(paths, ["/api/"])
      paths.clear()
      instance = "writer"
      parent_state = "valid"
      assert_true(op.submit(grant) is Created(_, _))
      assert_eq(paths, ["/api/", path + "/ABCD2345", path])
      assert_eq(tokens.length(), 1)
      paths.clear()
      assert_true(refused(op, grant).reason is InputError)
      for
        library in [
          client.personal_library(),
          client.group_library(@zotctl.GroupId::parse("9007199254740993")),
        ] {
        let fresh = library.items().create(draft)
        let used = refused(fresh, grant)
        assert_true(used.reason is AuthRequired && fresh.outcome() is None)
        assert_eq(used.operation, "items.create")
      }
      assert_true(paths.is_empty())
    },
    remember=false,
    discovered_id=() => instance,
    write_paths=[path],
    get=(req, conn) => {
      assert_eq(req.path, path + "/ABCD2345")
      if parent_state == "missing" {
        conn.send_response(404, "Missing")
      } else {
        group_write_parent(
          conn,
          if parent_state == "valid" {
            "7"
          } else {
            "8"
          },
          "9007199254740995",
        )
      }
    },
  )
}

///|
async test "group CreateOperation rejects a grant from another port before preflight" {
  let path = "/api/groups/7/items"
  create_service(
    conn => send_created(conn, group_write_report("7", None)),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Synthetic group writer")
      paths.clear()
      let draft = @zotctl.NewItem::note(Text("Body"))
      let id = @zotctl.GroupId::parse("7")
      create_service(
        _ => fail("grant crossed ports"),
        (other, other_paths, other_tokens, _) => {
          let op = other.group_library(id).items().create(draft)
          let f = refused(op, grant)
          assert_true(
            f.reason is InstanceChanged &&
            f.http_status is None &&
            f.item_key is None,
          )
          assert_eq(f.operation, "items.create")
          assert_true(
            op.outcome() is None &&
            other_paths.is_empty() &&
            other_tokens.is_empty(),
          )
        },
        nested=true,
        write_paths=[path],
      )
      assert_true(paths.is_empty())
      assert_true(
        client.group_library(id).items().create(draft).submit(grant)
        is Created(_, _),
      )
      assert_eq(paths, ["/api/", path])
      assert_eq(tokens.length(), 1)
    },
    remember=false,
    write_paths=[path],
  )
}

///|
async test "group CreateOperation distinguishes item failure from request rejection" {
  let path = "/api/groups/7/items"
  let mut per_item = true
  create_service(
    conn => {
      if per_item {
        send_created(conn, {
          "successful": {},
          "success": {},
          "unchanged": {},
          "failed": {
            "0": {
              "key": "",
              "code": 403,
              "message": "Synthetic private detail",
            },
          },
        })
      } else {
        conn.send_response(403, "Rejected", extra_headers={
          "Zotero-Server-ID": "writer",
        })
        conn.text.write("Synthetic private detail")
      }
    },
    (client, paths, tokens, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let grant = client.authorize("Synthetic group writer")
      let draft = @zotctl.NewItem::note(Text("Body"))
      paths.clear()
      let first = items.create(draft)
      assert_true(
        first.submit(grant) is Failed(403) &&
        first.outcome() is Some(Failed(403)),
      )
      per_item = false
      let second = items.create(draft)
      let f = refused(second, grant)
      assert_true(
        f.reason is ReadOnly && f.http_status is Some(403) && f.item_key is None,
      )
      assert_eq(f.operation, "items.create")
      assert_true(
        second.outcome() is Some(Rejected(saved)) &&
        @debug.to_string(saved) == @debug.to_string(f),
      )
      assert_false(@debug.to_string(f).contains("Synthetic private detail"))
      assert_eq(paths, ["/api/", path, "/api/", path])
      assert_eq(tokens.length(), 2)
    },
    write_paths=[path],
  )
}

///|
async test "group CreateOperation rejects exactly a group ID equal to a grant key" {
  let key = "9007199254740993"
  let other = "19007199254740993"
  let path = "/api/groups/19007199254740993/items"
  create_service(
    conn => send_created(conn, group_write_report(other, None)),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Synthetic collision writer")
      let draft = @zotctl.NewItem::note(Text("DraftBodySentinel"))
      let collision = client
        .group_library(@zotctl.GroupId::parse(key))
        .items()
        .create(draft)
      paths.clear()
      let failure = refused(collision, grant)
      assert_true(
        failure.reason is InputError &&
        failure.http_status is None &&
        failure.item_key is None &&
        failure.retry_after_seconds is None,
      )
      assert_eq(failure.operation, "items.create")
      let rendered = @debug.to_string(failure)
      assert_false(
        rendered.contains(key) || rendered.contains("DraftBodySentinel"),
      )
      assert_true(
        collision.outcome() is None && paths.is_empty() && tokens.is_empty(),
      )
      let distinct = client
        .group_library(@zotctl.GroupId::parse(other))
        .items()
        .create(draft)
      assert_true(distinct.submit(grant) is Created(_, _))
      assert_eq(paths, ["/api/", path])
      assert_eq(tokens.length(), 1)
      paths.clear()
      assert_true(refused(collision, grant).reason is AuthRequired)
      assert_true(collision.outcome() is None && paths.is_empty())
    },
    key~,
    remember=false,
    write_paths=[path],
  )
}

///|
priv enum GroupCreateGrantCollision {
  ParentKey
  InstanceId
}

///|
async test "group CreateOperation rejects exact parent and instance grant collisions before preflight" {
  for
    (kind, id, key, target) in [
      (ParentKey, "writer", "ABCD2345", "7"),
      (InstanceId, "InstanceGrantMarker", "InstanceGrantMarker", "personal"),
    ] {
    let colliding_parent = kind is ParentKey
    let path = if colliding_parent {
      "/api/groups/7/items"
    } else {
      "/api/users/0/items"
    }
    create_service(
      conn => {
        conn.send_response(200, "Created", extra_headers={
          "Zotero-Server-ID": id,
          "Last-Modified-Version": "12",
        })
        conn.text.write(
          group_write_report(
            target,
            if colliding_parent {
              Some("BBBB2345")
            } else {
              None
            },
          ).stringify(),
        )
      },
      (client, paths, tokens, _) => {
        let grant = client.authorize("Synthetic collision writer")
        let items = client.group_library(@zotctl.GroupId::parse("7")).items()
        let draft = @zotctl.NewItem::note(
          Text("DraftBodySentinel"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        )
        let collision = items.create(draft)
        paths.clear()
        let failure = refused(collision, grant)
        assert_true(
          failure.reason is InputError &&
          failure.http_status is None &&
          failure.item_key is None &&
          failure.retry_after_seconds is None,
        )
        assert_eq(failure.operation, "items.create")
        assert_false(@debug.to_string(failure).contains(key))
        assert_true(
          collision.outcome() is None && paths.is_empty() && tokens.is_empty(),
        )
        let other = if colliding_parent {
          items.create(
            @zotctl.NewItem::note(
              Text("DraftBodySentinel"),
              parent=@zotctl.ItemKey::parse("BBBB2345"),
            ),
          )
        } else {
          client
          .personal_library()
          .items()
          .create(@zotctl.NewItem::note(Text("DraftBodySentinel")))
        }
        assert_true(other.submit(grant) is Created(_, _))
        assert_eq(
          paths,
          if colliding_parent {
            ["/api/", path + "/BBBB2345", path]
          } else {
            ["/api/", path]
          },
        )
        assert_eq(tokens.length(), 1)
        paths.clear()
        assert_true(refused(collision, grant).reason is AuthRequired)
        assert_true(collision.outcome() is None && paths.is_empty())
      },
      id~,
      key~,
      remember=false,
      write_paths=[path],
      get=(req, conn) => {
        assert_eq(req.path, path + "/BBBB2345")
        group_write_parent(conn, "7", "9", key="BBBB2345")
      },
    )
  }
}
