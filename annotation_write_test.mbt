///|
fn annotation_parent_row(
  library~ : String = "{\"type\":\"user\",\"id\":9007199254740993}",
  version~ : String = "3",
  mode~ : String = "imported_file",
  mime~ : String = "application/pdf",
  key~ : String = "FILE2345",
  kind~ : String = "attachment",
  extra~ : String = "",
) -> String {
  "{\"key\":\"\{key}\",\"version\":\{version},\"library\":\{library},\"data\":{\"itemType\":\"\{kind}\",\"linkMode\":\"\{mode}\",\"contentType\":\"\{mime}\"\{extra}}}"
}

///|
fn annotation_key(value~ : String = "FILE2345") -> @zotctl.ItemKey {
  @zotctl.ItemKey::parse(value) catch {
    _ => abort("invalid fixture key")
  }
}

///|
fn annotation_draft(
  sort_index~ : String = "00001|000002|00003",
) -> @zotctl.AnnotationDraft raise @zotctl.ClientError {
  @zotctl.AnnotationDraft::new(
    annotation_key(),
    Highlight,
    position=" {\"pageIndex\":0} ",
    sort_index~,
    color="#ffd400",
    selected_text=" Selected ",
    comment=" \nTwo\nlines \t",
    page_label=" \t",
    author_name=" Display ",
  )
}

///|
async test "Annotations::preview_create reads the selected parent without authorization in either library" {
  for
    (route, library) in [
      ("users/0", "{\"type\":\"user\",\"id\":9007199254740993}"),
      ("groups/7", "{\"type\":\"group\",\"id\":7}"),
    ] {
    with_groups(
      (req, conn) => {
        assert_true(req.meth is Get)
        assert_eq(req.path, "/api/\{route}/items/FILE2345")
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        assert_true(req.headers.get("Zotero-API-Key") is None)
        assert_true(req.headers.get("Zotero-Write-Token") is None)
        assert_eq(conn.read_all(), b"")
        access_reply(conn, annotation_parent_row(library~), version="3")
      },
      (client, requests) => {
        let selected = if route == "users/0" {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse("7"))
        }
        let preview = selected.annotations().preview_create(annotation_draft())
        assert_eq(preview.server_id.0, "groups-fixture")
        if route == "users/0" {
          assert_true(preview.library is Personal)
        } else {
          guard preview.library is Group(id) else { fail("wrong library") }
          assert_eq(id.0, 7L)
        }
        assert_eq(preview.parent.0, "FILE2345")
        assert_eq(preview.parent_version.0, 3L)
        assert_eq(preview.mode, "imported_file")
        assert_true(preview.key is None && preview.version is None)
        assert_eq(preview.fields.iter().to_array(), [
          "annotationType", "annotationPosition", "annotationSortIndex", "annotationColor",
          "annotationText", "annotationComment", "annotationAuthorName",
        ])
        assert_eq(requests.map(r => r.path), [
          "/api/",
          "/api/\{route}/items/FILE2345",
        ])
      },
    )
  }
}

///|
async test "Annotations::preview_create accepts only live same-library file parents with matching MIME and index" {
  for
    (row, version) in [
      (annotation_parent_row(mode="linked_url"), "3"),
      (annotation_parent_row(kind="book"), "3"),
      (annotation_parent_row(mime="application/octet-stream"), "3"),
      (annotation_parent_row(mime="application/epub+zip"), "3"),
      (annotation_parent_row(extra=",\"deleted\":true"), "3"),
      (annotation_parent_row(extra=",\"deleted\":\"false\""), "3"),
      (annotation_parent_row(key="WRNG2345"), "3"),
      (annotation_parent_row(version="0"), "0"),
      (annotation_parent_row(version="9007199254740992"), "9007199254740992"),
      (annotation_parent_row(library="{\"type\":\"group\",\"id\":7}"), "3"),
    ] {
    with_groups(
      (req, conn) => {
        assert_true(
          req.meth is Get && req.path == "/api/users/0/items/FILE2345",
        )
        access_reply(conn, row, version~)
      },
      (client, requests) => {
        let failure = expect_failure(() => {
          ignore(
            client
            .personal_library()
            .annotations()
            .preview_create(annotation_draft()),
          )
        })
        assert_true(failure.reason is (InputError | InvalidResponse))
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
// These fixtures reuse one synthetic instance ID. Keep independent fixtures
// from contending for its submission gate; a fixture can still run concurrent writes.
let annotation_fixture_lock : @async.Mutex = @async.Mutex()

///|
async fn with_annotation_server(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  annotation_fixture_lock.acquire()
  defer annotation_fixture_lock.release()
  with_groups(respond, run)
}

///|
const ANNOTATION_EXPECTED_CREATE = "[{\"itemType\":\"annotation\",\"parentItem\":\"FILE2345\",\"annotationType\":\"highlight\",\"annotationPosition\":\" {\\\"pageIndex\\\":0} \",\"annotationSortIndex\":\"00001|000002|00003\",\"annotationColor\":\"#ffd400\",\"annotationText\":\"Selected\",\"annotationComment\":\"Two\\nlines\",\"annotationAuthorName\":\"Display\"}]"

///|
fn annotation_test_row(
  key~ : String = "MARK2345",
  version~ : String = "4",
  library~ : String = "{\"type\":\"user\",\"id\":9007199254740993}",
  data~ : String = "{\"itemType\":\"annotation\",\"parentItem\":\"FILE2345\",\"annotationType\":\"highlight\",\"annotationPosition\":\" {\\\"pageIndex\\\":0} \",\"annotationSortIndex\":\"00001|000002|00003\",\"annotationColor\":\"#ffd400\",\"annotationText\":\"Selected\",\"annotationComment\":\" Two\\nlines \",\"annotationPageLabel\":\"\",\"annotationAuthorName\":\"Display\"}",
) -> String {
  "{\"key\":\"\{key}\",\"version\":\{version},\"library\":\{library},\"data\":\{data}}"
}

///|
fn annotation_receipt(row : String, key~ : String = "MARK2345") -> String {
  "{\"successful\":{\"0\":\{row}},\"success\":{\"0\":\"\{key}\"},\"unchanged\":{},\"failed\":{}}"
}

///|
async fn annotation_fixture_grant(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
  remember~ : Bool = false,
) -> Unit {
  assert_true(req.meth is Post)
  assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
  assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
  assert_true(req.headers.get("Zotero-API-Key") is None)
  assert_eq(conn.read_all(), b"{\"appName\":\"Synthetic reader\"}")
  access_reply(conn, "{\"key\":\"FixtureGrant\",\"remember\":\{remember}}")
}

///|
async test "AnnotationPreview::submit creates one annotation in the selected library and supports C3 read-back" {
  for
    (route, library) in [
      ("users/0", "{\"type\":\"user\",\"id\":9007199254740993}"),
      ("groups/7", "{\"type\":\"group\",\"id\":7}"),
    ] {
    let base = "/api/\{route}/items"
    with_annotation_server(
      (req, conn) => {
        if req.path == "/api/local/authorize" {
          annotation_fixture_grant(req, conn)
          return
        }
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        if req.path == base {
          assert_true(req.meth is Post)
          assert_eq(req.headers.get("Zotero-API-Key"), Some("FixtureGrant"))
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          assert_eq(
            req.headers.get("Content-Length"),
            Some(ANNOTATION_EXPECTED_CREATE.length().to_string()),
          )
          guard req.headers.get("Zotero-Write-Token") is Some(token) else {
            fail("missing write token")
          }
          assert_eq(token.length(), 32)
          assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_EXPECTED_CREATE)
          access_reply(
            conn,
            annotation_receipt(annotation_test_row(library~)),
            version="4",
          )
        } else {
          assert_true(req.meth is Get)
          assert_true(req.headers.get("Zotero-API-Key") is None)
          assert_true(req.headers.get("Zotero-Write-Token") is None)
          if req.path == base + "/FILE2345" {
            access_reply(conn, annotation_parent_row(library~), version="3")
          } else {
            assert_eq(req.path, base + "/MARK2345")
            access_reply(conn, annotation_test_row(library~), version="4")
          }
        }
      },
      (client, requests) => {
        let library = if route == "users/0" {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse("7"))
        }
        let annotations = library.annotations()
        let preview = annotations.preview_create(annotation_draft())
        assert_true(preview.outcome() is None)
        let grant = client.authorize("Synthetic reader")
        guard preview.submit(grant) is Created(key, version) else {
          fail("not confirmed")
        }
        assert_eq(key.0, "MARK2345")
        assert_eq(version.0, 4L)
        let read = annotations.get(key)
        assert_eq(read.parent.0, "FILE2345")
        assert_eq(read.annotation_position, Some(" {\"pageIndex\":0} "))
        assert_eq(requests.map(r => r.path), [
          "/api/",
          base + "/FILE2345",
          "/api/local/authorize",
          "/api/",
          base + "/FILE2345",
          base,
          base + "/MARK2345",
        ])
        assert_true(preview.outcome() is Some(Created(_, _)))
      },
    )
  }
}

///|
async test "AnnotationPreview::submit stops on a changed or missing parent without spending authorization" {
  for changed in ["version", "library", "mode", "mime", "missing"] {
    let reads = Ref(0)
    with_annotation_server(
      (req, conn) => {
        if req.path == "/api/local/authorize" {
          annotation_fixture_grant(req, conn)
          return
        }
        assert_true(
          req.meth is Get && req.path == "/api/users/0/items/FILE2345",
        )
        reads.val += 1
        if reads.val == 2 {
          match changed {
            "version" =>
              access_reply(
                conn,
                annotation_parent_row(version="4"),
                version="4",
              )
            "library" =>
              access_reply(
                conn,
                annotation_parent_row(
                  library="{\"type\":\"user\",\"id\":9007199254740992}",
                ),
                version="3",
              )
            "mode" =>
              access_reply(
                conn,
                annotation_parent_row(mode="imported_url"),
                version="3",
              )
            "mime" =>
              access_reply(
                conn,
                annotation_parent_row(mime="text/html"),
                version="3",
              )
            _ =>
              conn.send_response(404, "Fixture", extra_headers={
                "Zotero-Server-ID": "groups-fixture",
              })
          }
        } else {
          access_reply(conn, annotation_parent_row(), version="3")
        }
      },
      (client, requests) => {
        let preview = client
          .personal_library()
          .annotations()
          .preview_create(annotation_draft())
        let grant = client.authorize("Synthetic reader")
        ignore(expect_failure(() => ignore(preview.submit(grant))))
        assert_true(preview.outcome() is None)
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/FILE2345", "/api/local/authorize", "/api/",
          "/api/users/0/items/FILE2345",
        ])
      },
    )
  }
}

///|
async test "Annotations::preview_update detects a no-op by trimmed text and missing optional text" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_true(req.headers.get("Zotero-API-Key") is None)
      if req.path == "/api/users/0/items/MARK2345" {
        access_reply(conn, annotation_test_row(), version="4")
      } else {
        assert_eq(req.path, "/api/users/0/items/FILE2345")
        access_reply(conn, annotation_parent_row(), version="3")
      }
    },
    (client, requests) => {
      let preview = client
        .personal_library()
        .annotations()
        .preview_update(
          annotation_key(value="MARK2345"),
          @zotctl.AnnotationEdit::new(
            comment=" Two\nlines\t ",
            page_label=" ",
            position=" {\"pageIndex\":0} ",
          ),
        )
      assert_true(preview.fields.is_empty())
      assert_true(preview.outcome() is Some(Unchanged))
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/MARK2345", "/api/users/0/items/FILE2345",
      ])
    },
  )
}

///|
async test "AnnotationPreview::submit updates by original key and version with changed fields only" {
  let library = "{\"type\":\"group\",\"id\":9007199254740993}"
  let base = "/api/groups/9007199254740993/items"
  let updated = "{\"itemType\":\"annotation\",\"parentItem\":\"FILE2345\",\"annotationType\":\"underline\",\"annotationPosition\":\"{\\\"pageIndex\\\":0}\",\"annotationSortIndex\":\"00001|000002|00003\",\"annotationColor\":\"#ffd400\",\"annotationText\":\"Selected\",\"annotationAuthorName\":\"Display\"}"
  let saved = Ref(false)
  with_annotation_server(
    (req, conn) => {
      if req.path == "/api/local/authorize" {
        annotation_fixture_grant(req, conn)
        return
      }
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(req.headers.get("Zotero-Write-Token") is None)
      if req.path == base {
        assert_true(req.meth is Post)
        assert_eq(req.headers.get("Zotero-API-Key"), Some("FixtureGrant"))
        assert_eq(req.headers.get("Content-Type"), Some("application/json"))
        let body = "[{\"key\":\"MARK2345\",\"version\":4,\"annotationType\":\"underline\",\"annotationPosition\":\"{\\\"pageIndex\\\":0}\",\"annotationComment\":\"\"}]"
        assert_eq(
          req.headers.get("Content-Length"),
          Some(body.length().to_string()),
        )
        assert_eq(@utf8.decode(conn.read_all()), body)
        saved.val = true
        access_reply(
          conn,
          annotation_receipt(
            annotation_test_row(version="5", library~, data=updated),
          ),
          version="5",
        )
      } else {
        assert_true(
          req.meth is Get && req.headers.get("Zotero-API-Key") is None,
        )
        if req.path == base + "/FILE2345" {
          access_reply(conn, annotation_parent_row(library~), version="3")
        } else {
          assert_eq(req.path, base + "/MARK2345")
          if saved.val {
            access_reply(
              conn,
              annotation_test_row(version="5", library~, data=updated),
              version="5",
            )
          } else {
            access_reply(conn, annotation_test_row(library~), version="4")
          }
        }
      }
    },
    (client, requests) => {
      let annotations = client
        .group_library(@zotctl.GroupId::parse("9007199254740993"))
        .annotations()
      let key = annotation_key(value="MARK2345")
      let preview = annotations.preview_update(
        key,
        @zotctl.AnnotationEdit::new(
          kind=Underline,
          position="{\"pageIndex\":0}",
          sort_index="00001|000002|00003",
          selected_text=" Selected ",
          comment=" \n ",
        ),
      )
      assert_eq(preview.fields.iter().to_array(), [
        "annotationType", "annotationPosition", "annotationComment",
      ])
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Updated(updated_key, version) else {
        fail("update not confirmed")
      }
      assert_eq(updated_key.0, key.0)
      assert_eq(version.0, 5L)
      let record = annotations.get(updated_key)
      assert_eq(record.annotation_type, "underline")
      assert_true(record.annotation_comment is None)
      assert_eq(requests.map(r => r.path), [
        "/api/",
        base + "/MARK2345",
        base + "/FILE2345",
        "/api/local/authorize",
        "/api/",
        base + "/MARK2345",
        base + "/FILE2345",
        base,
        base + "/MARK2345",
      ])
    },
  )
}

///|
async fn with_annotation_submission(
  write : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, @zotctl.Annotations, Array[@http.RequestHeader]) -> Unit,
  read_annotation~ : async (@http.ServerConnection) -> Unit = conn => {
    access_reply(conn, annotation_test_row(), version="4")
  },
  scan~ : async (@http.RequestHeader, @http.ServerConnection) -> Unit = (_, _) => {
    fail("unexpected scan")
  },
  group_library~ : Bool = false,
) -> Unit {
  let base = if group_library {
    "/api/groups/7/items"
  } else {
    "/api/users/0/items"
  }
  with_annotation_server(
    (req, conn) => {
      match req.path {
        "/api/local/authorize" => annotation_fixture_grant(req, conn)
        path if path == base && req.meth is Post => write(req, conn)
        path if path == base + "/FILE2345" && req.meth is Get =>
          if group_library {
            access_reply(
              conn,
              annotation_parent_row(library="{\"type\":\"group\",\"id\":7}"),
              version="3",
            )
          } else {
            access_reply(conn, annotation_parent_row(), version="3")
          }
        path if path == base + "/MARK2345" && req.meth is Get =>
          read_annotation(conn)
        path if path.has_prefix(base + "?") && req.meth is Get =>
          scan(req, conn)
        _ => fail("unexpected annotation fixture request")
      }
    },
    (client, requests) => {
      let library = if group_library {
        client.group_library(@zotctl.GroupId::parse("7"))
      } else {
        client.personal_library()
      }
      run(client, library.annotations(), requests)
    },
  )
}

///|
fn annotation_post_count(requests : Array[@http.RequestHeader]) -> Int32 {
  requests
  .iter()
  .filter(req => req.meth is Post && req.path != "/api/local/authorize")
  .count()
}

///|
async test "AnnotationPreview::submit accepts a sparse unchanged receipt for the original update key" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(
        conn,
        "{\"successful\":{},\"success\":{},\"unchanged\":{\"0\":\"MARK2345\"},\"failed\":{}}",
        version="4",
      )
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        @zotctl.AnnotationEdit::new(comment="proposed"),
      )
      let grant = client.authorize("Synthetic reader")
      assert_true(preview.submit(grant) is Unchanged)
      assert_eq(annotation_post_count(requests), 1)
      assert_eq(
        requests.filter(req => req.path.has_suffix("/MARK2345")).length(),
        2,
      )
    },
  )
}

///|
fn annotation_failed_receipt(
  code : Int32,
  key~ : String = "MARK2345",
) -> String {
  "{\"successful\":{},\"success\":{},\"unchanged\":{},\"failed\":{\"0\":{\"key\":\"\{key}\",\"code\":\{code},\"message\":\"sensitive fixture message\"}}}"
}

///|
async test "AnnotationPreview::submit reports sparse item 404 as missing without reread or replay" {
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(conn, annotation_failed_receipt(404), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        @zotctl.AnnotationEdit::new(comment="proposed"),
      )
      let grant = client.authorize("Synthetic reader")
      assert_true(preview.submit(grant) is Missing)
      assert_eq(annotation_post_count(requests), 1)
      assert_eq(
        requests.filter(req => req.path.has_suffix("/MARK2345")).length(),
        2,
      )
    },
  )
}

///|
async test "AnnotationPreview::submit keeps saved-then-item-400 Unknown with strict paginated candidate evidence" {
  with_annotation_submission(
    (_, conn) => {
      assert_eq(@utf8.decode(conn.read_all()), ANNOTATION_EXPECTED_CREATE)
      access_reply(conn, annotation_failed_receipt(400, key=""), version="4")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_create(annotation_draft())
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant) is Unknown(info) else {
        fail("400 does not prove rollback")
      }
      assert_eq(info.item_code, Some(400))
      assert_eq(info.failure.http_status, Some(200))
      assert_true(info.failure.reason is HttpError)
      assert_eq(info.parent.0, "FILE2345")
      assert_true(info.key is None && info.library is Personal)
      guard info.check is Candidates(keys) else {
        fail("candidate check missing")
      }
      assert_eq(keys.iter().map(k => k.0).to_array(), ["MARK2345"])
      assert_eq(annotation_post_count(requests), 1)
      assert_eq(
        requests
        .filter(req => req.path.contains("itemType=annotation"))
        .length(),
        2,
      )
      assert_true(preview.outcome() is Some(Unknown(_)))
    },
    scan=(req, conn) => {
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(
        req.headers.get("Zotero-API-Key") is None &&
        req.headers.get("Zotero-Write-Token") is None,
      )
      let row = if req.path ==
        "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc&itemType=annotation" {
        annotation_test_row(
          key="DIFF2345",
          data="{\"itemType\":\"annotation\",\"parentItem\":\"ELSE2345\",\"annotationType\":\"highlight\",\"annotationPosition\":\"{}\",\"annotationSortIndex\":\"00001|000002|00003\",\"annotationColor\":\"#ffd400\"}",
        )
      } else {
        assert_eq(
          req.path,
          "/api/users/0/items?start=1&limit=1&sort=dateModified&direction=desc&itemType=annotation",
        )
        annotation_test_row()
      }
      access_reply(conn, "[\{row}]", version="4", total="2")
    },
  )
}

///|
async test "AnnotationPreview::submit handles item 412 by read-only version and field comparison" {
  let reads = Ref(0)
  with_annotation_submission(
    (_, conn) => {
      ignore(conn.read_all())
      access_reply(conn, annotation_failed_receipt(412), version="5")
    },
    (client, annotations, requests) => {
      let preview = annotations.preview_update(
        annotation_key(value="MARK2345"),
        @zotctl.AnnotationEdit::new(comment="New text"),
      )
      let grant = client.authorize("Synthetic reader")
      guard preview.submit(grant)
        is VersionConflict(Current(version, false, true)) else {
        fail("missing conflict evidence")
      }
      assert_eq(version.0, 5L)
      assert_eq(annotation_post_count(requests), 1)
      assert_eq(
        requests.filter(req => req.path.has_suffix("/MARK2345")).length(),
        3,
      )
      assert_false(
        requests.iter().any(req => req.path.contains("itemType=annotation")),
      )
    },
    read_annotation=conn => {
      reads.val += 1
      if reads.val < 3 {
        access_reply(conn, annotation_test_row(), version="4")
      } else {
        let row = annotation_test_row(version="5").replace_all(
          old="Two\\nlines",
          new="New text",
        )
        access_reply(conn, row, version="5")
      }
    },
  )
}

///|
async test "Annotations writes all six reader types across PDF EPUB and HTML index formats" {
  let cases : Array[(@zotctl.AnnotationType, String, String, String, String)] = [
    (
      Highlight,
      "highlight",
      "application/pdf",
      "12345|123456|12345",
      "imported_file",
    ),
    (
      Underline,
      "underline",
      "application/epub+zip",
      "12345|12345678",
      "imported_url",
    ),
    (StickyNote, "note", "text/html", "1234567", "imported_url"),
    (FreeText, "text", "text/html", "12345678", "linked_file"),
    (Image, "image", "application/pdf", "12345|123456|12345", "linked_file"),
    (Ink, "ink", "application/pdf", "12345|123456|12345", "imported_file"),
  ]
  for (kind, wire, mime, sort_index, mode) in cases {
    let data = "{\"itemType\":\"annotation\",\"parentItem\":\"FILE2345\",\"annotationType\":\"\{wire}\",\"annotationPosition\":\"{\\\"location\\\":1}\",\"annotationSortIndex\":\"\{sort_index}\",\"annotationColor\":\"#abcdef\"}"
    with_annotation_server(
      (req, conn) => {
        if req.path == "/api/local/authorize" {
          annotation_fixture_grant(req, conn)
          return
        }
        if req.path == "/api/users/0/items/FILE2345" {
          assert_true(req.meth is Get)
          access_reply(conn, annotation_parent_row(mime~, mode~), version="3")
        } else {
          assert_true(req.meth is Post && req.path == "/api/users/0/items")
          assert_eq(@utf8.decode(conn.read_all()), "[\{data}]")
          access_reply(
            conn,
            annotation_receipt(annotation_test_row(data~)),
            version="4",
          )
        }
      },
      (client, requests) => {
        let annotations = client.personal_library().annotations()
        let preview = annotations.preview_create(
          @zotctl.AnnotationDraft::new(
            annotation_key(),
            kind,
            position="{\"location\":1}",
            sort_index~,
            color="#abcdef",
          ),
        )
        assert_eq(preview.mode, mode)
        assert_eq(preview.content_type, mime)
        assert_true(
          preview.submit(client.authorize("Synthetic reader")) is Created(_, _),
        )
        assert_eq(annotation_post_count(requests), 1)
      },
    )
  }
}

///|
async test "Annotations::preview_update rejects unsupported changes after reading the original annotation and parent" {
  for
    edit in [
      @zotctl.AnnotationEdit::new(kind=Ink),
      @zotctl.AnnotationEdit::new(position="{\"pageIndex\":1}"),
      @zotctl.AnnotationEdit::new(sort_index="1234567"),
    ] {
    with_annotation_submission((_, _) => fail("unexpected annotation write"), (
      _,
      annotations,
      requests,
    ) => {
      let failure = expect_failure(() => {
        ignore(
          annotations.preview_update(annotation_key(value="MARK2345"), edit),
        )
      })
      assert_true(failure.reason is InputError)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/users/0/items/MARK2345", "/api/users/0/items/FILE2345",
      ])
    })
  }
}

///|
async test "Annotations::preview_update refuses malformed original annotation data and mismatched original personal library IDs" {
  let row = annotation_test_row()
  for
    invalid in [
      row.replace_all(old="\"#ffd400\"", new="\"#FFD400\""),
      row.replace_all(
        old="\"annotationAuthorName\":\"Display\"",
        new="\"annotationAuthorName\":123",
      ),
      row.replace_all(old="FILE2345", new="MARK2345"),
      row.replace_all(old="00001|000002|00003", new="1234567"),
      row.replace_all(old="9007199254740993", new="9007199254740992"),
    ] {
    with_annotation_submission(
      (_, _) => fail("unexpected write"),
      (_client, annotations, requests) => {
        let failure = expect_failure(() => {
          ignore(
            annotations.preview_update(
              annotation_key(value="MARK2345"),
              @zotctl.AnnotationEdit::new(comment="New text"),
            ),
          )
        })
        assert_true(failure.reason is (InvalidResponse | LibraryMismatch))
        assert_true(requests.iter().all(req => req.meth is Get))
      },
      read_annotation=conn => access_reply(conn, invalid, version="4"),
    )
  }
}

///|
async test "Annotations::preview_create rejects linked files in a group without falling back" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get && req.path == "/api/groups/7/items/FILE2345")
      let library = "{\"type\":\"group\",\"id\":7}"
      access_reply(
        conn,
        annotation_parent_row(library~, mode="linked_file"),
        version="3",
      )
    },
    (client, requests) => {
      let group = client.group_library(@zotctl.GroupId::parse("7"))
      let failure = expect_failure(() => {
        ignore(group.annotations().preview_create(annotation_draft()))
      })
      assert_true(failure.reason is InputError)
      assert_eq(requests.map(r => r.path), [
        "/api/", "/api/groups/7/items/FILE2345",
      ])
    },
  )
}

///|
async test "Annotations rejects locally invalid draft and edit combinations before any discovery" {
  with_groups((_, _) => fail("invalid values reached the wire"), (
    client,
    requests,
  ) => {
    let annotations = client.personal_library().annotations()
    let draft = expect_failure(() => {
      ignore(
        annotations.preview_create(
          @zotctl.AnnotationDraft::new(
            annotation_key(),
            Image,
            position="{\"pageIndex\":0}",
            sort_index="00001|000002|00003",
            color="#ffd400",
            selected_text="not allowed",
          ),
        ),
      )
    })
    let edit = expect_failure(() => {
      ignore(
        annotations.preview_update(
          annotation_key(value="MARK2345"),
          @zotctl.AnnotationEdit::new(kind=Image, selected_text="not allowed"),
        ),
      )
    })
    assert_true(draft.reason is InputError && edit.reason is InputError)
    assert_true(requests.is_empty())
  })
}

///|
async test "Annotations::preview_create does not attribute an unidentified 404 to the selected instance" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get && req.path == "/api/users/0/items/FILE2345")
      conn.send_response(404, "Fixture")
    },
    (client, requests) => {
      let failure = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .annotations()
          .preview_create(annotation_draft()),
        )
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.http_status, Some(404))
      assert_eq(requests.length(), 2)
    },
  )
}
