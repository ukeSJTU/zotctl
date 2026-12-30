///|
async test "Tags::add_items previews a direct manual tag without a grant" {
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/items/NATE2345")
      assert_eq(req.headers.get("Zotero-API-Key"), None)
      headers["Last-Modified-Version"] = "7"
      tag_test_reply(
        conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Fixture</p>\",\"tags\":[]}}",
      )
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let plan = tags.add_items("组会", [tag_test_key()])
      assert_eq(plan.entries.length(), 1)
      assert_true(plan.entries[0].failure is None)
      assert_eq(plan.entries[0].changes, {
        "tags": { "before": [], "after": [{ "tag": "组会" }] },
      })
    },
  )
}

///|
async test "Tags::add_items binds the first personal detail and stops before granting on skipped-account drift" {
  let switched = Ref(false)
  let callbacks = Ref(0)
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      let (item, id, tags) = match req.path {
        "/api/users/0/items/NATE2345" if !switched.val => ("NATE2345", 47, "[]")
        "/api/users/47/items/NATE2345" => ("NATE2345", 47, "[]")
        "/api/users/47/items/NATE2346" =>
          (
            "NATE2346",
            if switched.val {
              48
            } else {
              47
            },
            "[{\"tag\":\"reading\"}]",
          )
        _ => fail("wrong route")
      }
      headers["Last-Modified-Version"] = "7"
      tag_test_reply(
        conn,
        headers,
        "{\"key\":\"\{item}\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":\{id}},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Fixture</p>\",\"tags\":\{tags}}}",
      )
    },
    client => {
      let plan = client
        .personal_library()
        .tags()
        .add_items("reading", [
          tag_test_key(),
          @zotctl.ItemKey::parse("NATE2346"),
        ])
      assert_true(plan.entries[1].failure is None)
      switched.val = true
      let result = Ok(
        plan
        .operation()
        .submit(authorize=() => {
          callbacks.val += 1
          client.authorize("Synthetic grant")
        }),
      ) catch {
        e => Err(e)
      }
      assert_eq(callbacks.val, 0)
      assert_true(
        result is Err(@zotctl.ClientError({ reason: LibraryMismatch, .. })),
      )
    },
  )
}

///|
async test "Tags::add_items rejects an unsafe note without exposing its body or Extra" {
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/items/NATE2345")
      headers["Last-Modified-Version"] = "7"
      tag_test_reply(
        conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Private sentinel\",\"extra\":\"Other sentinel\",\"tags\":[]}}",
      )
    },
    client => {
      let plan = client
        .group_library(@zotctl.GroupId::parse("7"))
        .tags()
        .add_items("reading", [tag_test_key()])
      assert_true(
        plan.entries[0].failure
        is Some(
          { operation: "tags.membership.unsafe_note", reason: InputError, .. },
        ),
      )
      assert_eq(plan.entries[0].changes, {})
      let report = plan.operation().submit()
      assert_true(report.entries[0].outcome is Rejected(_))
      assert_false(report.dispatched)
    },
  )
}

///|
async test "Tag preview verifies a same-library live top-level bibliography for a child note" {
  let parent_reads = Ref(0)
  let dead = Ref(false)
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      headers["Last-Modified-Version"] = "7"
      let body = match req.path {
        "/api/groups/7/items/NATE2345" =>
          "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"parentItem\":\"PRNT2345\",\"note\":\"Fixture\",\"tags\":[]}}"
        "/api/groups/7/items/PRNT2345" => {
          parent_reads.val += 1
          "{\"key\":\"PRNT2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"Fixture\",\"deleted\":\{dead.val},\"tags\":[]}}"
        }
        _ => fail("unexpected route")
      }
      tag_test_reply(conn, headers, body)
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      assert_true(
        tags.add_items("reading", [tag_test_key()]).entries[0].failure is None,
      )
      dead.val = true
      assert_true(
        tags.add_items("reading", [tag_test_key()]).entries[0].failure
        is Some({ operation: "tags.membership.unsafe_parent", .. }),
      )
      assert_eq(parent_reads.val, 2)
    },
  )
}

///|
async test "Tag preview distinguishes omitted, ambiguous, and normalization-unsafe tag arrays from empty tags" {
  let suffix = Ref("")
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      assert_eq(req.path, "/api/groups/7/items/NATE2345")
      headers["Last-Modified-Version"] = "7"
      tag_test_reply(
        conn,
        headers,
        "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"Fixture\"\{suffix.val}}}",
      )
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      for
        fields in [
          "", ",\"tags\":null", ",\"tags\":[{\"tag\":\"reading\"},{\"tag\":\"reading\",\"type\":1}]",
          ",\"tags\":[{\"tag\":\"other\",\"type\":1.00000000000000000000001}]", ",\"tags\":[{\"tag\":\"other\",\"meta\":{}}]",
          ",\"tags\":[{\"tag\":\" trailing \"}]", ",\"tags\":[{\"tag\":\"e\\u0301\"}]",
        ] {
        suffix.val = fields
        let preview = tags.add_items("reading", [tag_test_key()])
        assert_true(
          preview.entries[0].failure
          is Some(
            {
              reason: InputError,
              operation: "tags.membership.invalid_tags",
              ..
            },
          ),
        )
        assert_eq(preview.entries[0].changes, {})
      }
    },
  )
}

///|
async test "Tag preview refuses to replay a decomposed retained bibliography field" {
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      match req.path {
        "/api/schema" => {
          headers["Zotero-Schema-Version"] = "44"
          tag_test_reply(
            conn, headers, "{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[{\"creatorType\":\"author\"}]}]}",
          )
        }
        "/api/groups/7/items/NATE2345" => {
          headers["Last-Modified-Version"] = "7"
          tag_test_reply(
            conn, headers, "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"e\\u0301\",\"tags\":[]}}",
          )
        }
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let e = tags.add_items("reading", [tag_test_key()]).entries[0]
      assert_true(
        e.failure
        is Some(
          {
            reason: InputError,
            operation: "tags.membership.unsafe_bibliography",
            ..
          },
        ),
      )
      assert_eq(e.changes, {})
    },
  )
}

///|
async test "Tag preview permits a safe linked URL child but rejects file, embedded, and annotation records" {
  let parent_type = Ref("book")
  let fields = Ref("")
  with_tag_write_service(
    (req, conn, headers) => {
      assert_true(req.meth is Get)
      headers["Last-Modified-Version"] = "7"
      match req.path {
        "/api/groups/7/items/NATE2345" =>
          tag_test_reply(
            conn,
            headers,
            "{\"key\":\"NATE2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"tags\":[],\{fields.val}}}",
          )
        "/api/groups/7/items/PRNT2345" =>
          tag_test_reply(
            conn,
            headers,
            "{\"key\":\"PRNT2345\",\"version\":7,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"\{parent_type.val}\",\"tags\":[]}}",
          )
        _ => fail("unexpected route")
      }
    },
    client => {
      let tags = client.group_library(@zotctl.GroupId::parse("7")).tags()
      let safe = "\"itemType\":\"attachment\",\"linkMode\":\"linked_url\",\"url\":\"https://example.invalid/fixture\",\"title\":\"在线\",\"parentItem\":\"PRNT2345\""
      fields.val = safe
      assert_true(
        tags.add_items("reading", [tag_test_key()]).entries[0].failure is None,
      )
      parent_type.val = "note"
      assert_true(
        tags.add_items("reading", [tag_test_key()]).entries[0].failure
        is Some({ operation: "tags.membership.unsafe_parent", .. }),
      )
      parent_type.val = "book"
      fields.val = "\"itemType\":\"annotation\",\"parentItem\":\"PRNT2345\""
      assert_true(
        tags.add_items("reading", [tag_test_key()]).entries[0].failure
        is Some({ operation: "tags.membership.unsupported_type", .. }),
      )
      for
        invalid_fields in [
          safe + ",\"path\":\"/private/SyntheticSentinel\"",
          safe.replace(old="linked_url", new="linked_file"),
          safe.replace(old="linked_url", new="imported_file"),
          safe.replace(old="linked_url", new="embedded_image"),
          "\"itemType\":\"annotation\"",
        ] {
        fields.val = invalid_fields
        let e = tags.add_items("reading", [tag_test_key()]).entries[0]
        assert_true(e.failure is Some({ reason: InputError, .. }))
        assert_eq(e.changes, {})
      }
    },
  )
}
