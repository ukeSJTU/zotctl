///|
const GROUP_NOTE_PATH = "/api/groups/7/items/ABCD2345"

///|
async test "group Notes::preview_update keeps distinct snapshots for same-key personal and group notes" {
  let mut sample = 0
  let samples : Array[(String, Json, Int64, Json)] = [
    (
      "/api/users/0/items/ABCD2345",
      { "type": "user", "id": 77 },
      7L,
      {
        "itemType": "note",
        "note": " <P>OldMarker & raw</P> ",
        "extra": "ResponseMarker",
      },
    ),
    (
      GROUP_NOTE_PATH,
      { "type": "group", "id": 7 },
      9007199254740993L,
      { "itemType": "note", "note": "", "parentItem": "EFGH2345" },
    ),
    (
      "/api/groups/9007199254740993/items/ABCD2345",
      {
        "type": "group",
        "id": Json::number(9007199254740992.0, repr="9007199254740993"),
      },
      9007199254740995L,
      { "itemType": "note", "note": "<P>OldMarker &amp;</P>" },
    ),
    (
      GROUP_NOTE_PATH,
      { "type": "group", "id": 7 },
      9007199254740997L,
      {
        "itemType": "note",
        "note": "<p>OldMarker &#38;</p>",
        "parentItem": "EFGH2345",
      },
    ),
  ]
  with_note_client(
    (req, conn) => {
      guard samples.get(sample) is Some((path, library, version, data)) else {
        fail("unexpected extra note detail request")
      }
      sample += 1
      assert_eq(req.path, path)
      note_detail(conn, data, library~, version~)
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let group = client.group_library(@zotctl.GroupId::parse("7")).notes()
      let large_group = client
        .group_library(@zotctl.GroupId::parse("9007199254740993"))
        .notes()
      let personal = client
        .personal_library()
        .notes()
        .preview_update(key, Text("DraftMarker 中文 & <A>\r\n尾"))
      let first = group.preview_update(
        key,
        Text("DraftMarker 群组 & <B>\r\n末行"),
      )
      let large = large_group.preview_update(
        key,
        Html("<P>OldMarker &amp;</P>"),
      )
      let later = group.preview_update(key, Html("<p>OldMarker &amp;</p>"))
      assert_true(personal.library is Personal)
      assert_true(first.library is Group(id) && id.0 == 7L)
      assert_true(large.library is Group(id) && id.0 == 9007199254740993L)
      assert_true(later.library is Group(id) && id.0 == 7L)
      for preview in [personal, first, large, later] {
        assert_eq(preview.server_id.0, "note-fixture")
        assert_eq(preview.key.0, "ABCD2345")
      }
      assert_eq(personal.parent.map(k => k.0), None)
      assert_eq(personal.version.0, 7L)
      assert_eq(personal.before, " <P>OldMarker & raw</P> ")
      assert_eq(
        personal.after,
        "<p>DraftMarker 中文 &amp; &lt;A&gt;<br>尾</p>",
      )
      assert_true(personal.changed)
      assert_eq(first.parent.map(k => k.0), Some("EFGH2345"))
      assert_eq(first.version.0, 9007199254740993L)
      assert_eq(first.before, "")
      assert_eq(
        first.after,
        "<p>DraftMarker 群组 &amp; &lt;B&gt;<br>末行</p>",
      )
      assert_true(first.changed)
      assert_eq(large.parent.map(k => k.0), None)
      assert_eq(large.version.0, 9007199254740995L)
      assert_eq(large.before, "<P>OldMarker &amp;</P>")
      assert_eq(large.after, "<P>OldMarker &amp;</P>")
      assert_false(large.changed)
      assert_eq(later.parent.map(k => k.0), Some("EFGH2345"))
      assert_eq(later.version.0, 9007199254740997L)
      assert_eq(later.before, "<p>OldMarker &#38;</p>")
      assert_eq(later.after, "<p>OldMarker &amp;</p>")
      assert_true(later.changed)
      check_note_requests(requests, [
        "/api/",
        "/api/users/0/items/ABCD2345",
        "/api/",
        GROUP_NOTE_PATH,
        "/api/",
        "/api/groups/9007199254740993/items/ABCD2345",
        "/api/",
        GROUP_NOTE_PATH,
      ])
    },
  )
}

///|
async test "group Notes::preview_update retries only the selected detail after zero Retry-After" {
  let mut retried = false
  with_note_client(
    (_, conn) => {
      if !retried {
        retried = true
        conn.send_response(503, "ResponseMarker", extra_headers={
          "Retry-After": "0",
          "Zotero-Server-ID": "note-fixture",
        })
      } else {
        note_detail(conn, { "itemType": "note", "note": "OldMarker" }, library={
          "type": "group",
          "id": 7,
        })
      }
    },
    (client, requests) => {
      ignore(client.server_info())
      requests.clear()
      let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
      let preview = notes.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        Text("DraftMarker"),
      )
      assert_true(preview.changed)
      assert_eq(preview.before, "OldMarker")
      assert_eq(preview.after, "<p>DraftMarker</p>")
      check_note_requests(requests, ["/api/", GROUP_NOTE_PATH, GROUP_NOTE_PATH])
    },
  )
}

///|
async test "group Notes::preview_update stops when discovery reports a replacement instance" {
  let mut instance = "note-fixture"
  with_note_client(
    (_, _) => fail("discovery mismatch must not reach a detail route"),
    (client, requests) => {
      ignore(client.server_info())
      instance = "replacement-instance"
      requests.clear()
      let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
      let failure = expect_failure(() => {
        ignore(
          notes.preview_update(
            @zotctl.ItemKey::parse("ABCD2345"),
            Text("DraftMarker"),
          ),
        )
      })
      check_note_failure(
        failure,
        reason => reason is InstanceChanged,
        operation="server_info",
        key=None,
      )
      check_note_requests(requests, ["/api/"])
    },
    root=conn => note_root(conn, id=instance),
  )
}

///|
async test "group Notes::preview_update classifies instance headers before a stalled detail body" {
  let cases : Array[(Int32, String, (@zotctl.Reason) -> Bool, String?)] = [
    (200, "", reason => reason is InvalidResponse, None),
    (
      200,
      "Zotero-Server-ID: other-instance\r\n",
      reason => reason is InstanceChanged,
      None,
    ),
    (
      412,
      "Zotero-Server-ID: note-fixture\r\n",
      reason => reason is InstanceChanged,
      Some("ABCD2345"),
    ),
  ]
  for (status, instance_header, matches_reason, item_key) in cases {
    let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer server.close()
    let mut detail_attempts = 0
    let audited = @async.Semaphore(1, initial_value=0)
    @async.with_task_group() <| group => {
      group.spawn_bg(no_wait=true) <| () => {
        raw_note_root(server)
        for ;; {
          let detail = server.accept()
          defer detail.close()
          detail_attempts += 1
          check_raw_note_get(detail, GROUP_NOTE_PATH)
          let label = if status == 200 { "OK" } else { "Precondition Failed" }
          // A partial body exercises header-only classification without ever finishing the body.
          detail.write(
            @utf8.encode(
              "HTTP/1.1 \{status} \{label}\r\n\{instance_header}Last-Modified-Version: 7\r\nContent-Length: 500\r\nConnection: close\r\n\r\nResponseMarker OldMarker",
            ),
          )
          assert_eq(detail.read_all(), b"")
          audited.release()
        }
      }
      let client = @zotctl.Client::new(
        base_url="http://\{server.local_addr()}/api/",
        timeout_ms=300,
      )
      let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
      let failure = expect_failure(() => {
        ignore(
          notes.preview_update(
            @zotctl.ItemKey::parse("ABCD2345"),
            Text("DraftMarker"),
          ),
        )
      })
      check_note_failure(
        failure,
        matches_reason,
        operation="items.get",
        status=Some(status),
        key=item_key,
      )
      @async.with_timeout(1000, () => audited.acquire())
      assert_eq(detail_attempts, 1)
    }
  }
}

///|
async test "group Notes::preview_update rejects headerless success without tightening ordinary get" {
  with_note_client(
    (_, conn) => {
      note_detail(
        conn,
        { "itemType": "note", "note": "OldMarker", "extra": "ResponseMarker" },
        library={ "type": "group", "id": 7 },
        instance=None,
      )
    },
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let failure = expect_failure(() => {
        ignore(library.notes().preview_update(key, Text("DraftMarker")))
      })
      check_note_failure(
        failure,
        reason => reason is InvalidResponse,
        operation="items.get",
        key=None,
      )
      let item = library.items().get(key)
      assert_true(item.library is Group(id) && id.0 == 7L)
      assert_eq(item.key.0, "ABCD2345")
      check_note_requests(requests, ["/api/", GROUP_NOTE_PATH, GROUP_NOTE_PATH])
    },
  )
}

///|
async test "group Notes::preview_update refuses a different group or personal response to its detail read" {
  let libraries : Array[(Json, Bool)] = [
    ({ "type": "group", "id": 7 }, true),
    ({ "type": "group", "id": 8 }, false),
    ({ "type": "user", "id": 7 }, false),
  ]
  for (library, matches_library) in libraries {
    with_note_client(
      (_, conn) => {
        note_detail(
          conn,
          { "itemType": "note", "note": "OldMarker", "extra": "ResponseMarker" },
          library~,
        )
      },
      (client, requests) => {
        let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
        let key = @zotctl.ItemKey::parse("ABCD2345")
        if matches_library {
          let preview = notes.preview_update(key, Text("DraftMarker"))
          assert_true(preview.library is Group(id) && id.0 == 7L)
          assert_eq(preview.server_id.0, "note-fixture")
          assert_eq(preview.key.0, key.0)
          assert_eq(preview.version.0, 7L)
          assert_eq(preview.before, "OldMarker")
          assert_eq(preview.after, "<p>DraftMarker</p>")
          assert_true(preview.changed)
        } else {
          let failure = expect_failure(() => {
            ignore(notes.preview_update(key, Text("DraftMarker")))
          })
          check_note_failure(
            failure,
            reason => reason is InvalidResponse,
            operation="items.get",
            key=None,
          )
        }
        check_note_requests(requests, ["/api/", GROUP_NOTE_PATH])
      },
    )
  }
}

///|
async test "group Notes::preview_update preserves authorization and not-found errors without authorization or writes" {
  let cases : Array[
    (Int32, Map[@http.CaseInsensitiveString, String], (@zotctl.Reason) -> Bool),
  ] = [
    (
      401,
      { "Zotero-Server-ID": "note-fixture" },
      reason => reason is AuthRequired,
    ),
    (404, {}, reason => reason is NotFound),
  ]
  for (status, headers, matches_reason) in cases {
    with_note_client(
      (_, conn) => {
        conn.send_response(status, "ResponseMarker", extra_headers=headers)
        conn.write(b"OldMarker in the response")
      },
      (client, requests) => {
        let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
        let failure = expect_failure(() => {
          ignore(
            notes.preview_update(
              @zotctl.ItemKey::parse("ABCD2345"),
              Text("DraftMarker"),
            ),
          )
        })
        check_note_failure(
          failure,
          matches_reason,
          operation="items.get",
          status=Some(status),
        )
        check_note_requests(requests, ["/api/", GROUP_NOTE_PATH])
      },
    )
  }
}

///|
async test "group Notes::preview_update rejects unsuitable or malformed note data with the target key" {
  let cases : Array[(Json, Int64, (@zotctl.Reason) -> Bool)] = [
    (
      { "itemType": "book", "title": "ResponseMarker" },
      7L,
      reason => reason is InputError,
    ),
    (
      { "itemType": "note", "note": "OldMarker", "deleted": true },
      7L,
      reason => reason is InputError,
    ),
    (
      { "itemType": "note", "note": "OldMarker" },
      0L,
      reason => reason is InputError,
    ),
    (
      { "itemType": "note", "note": ["ResponseMarker"] },
      7L,
      reason => reason is InvalidResponse,
    ),
    (
      { "itemType": "note", "note": "OldMarker", "parentItem": "ABCD2345" },
      7L,
      reason => reason is InvalidResponse,
    ),
    (
      { "itemType": "note", "note": "OldMarker", "deleted": "ResponseMarker" },
      7L,
      reason => reason is InvalidResponse,
    ),
  ]
  for (data, version, matches_reason) in cases {
    with_note_client(
      (_, conn) => {
        note_detail(conn, data, version~, library={ "type": "group", "id": 7 })
      },
      (client, requests) => {
        let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
        let failure = expect_failure(() => {
          ignore(
            notes.preview_update(
              @zotctl.ItemKey::parse("ABCD2345"),
              Text("DraftMarker"),
            ),
          )
        })
        check_note_failure(failure, matches_reason)
        check_note_requests(requests, ["/api/", GROUP_NOTE_PATH])
      },
    )
  }
}
