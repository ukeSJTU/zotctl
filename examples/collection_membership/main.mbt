///|
async fn serve_membership_example(
  saved : Ref[Bool],
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = { "Zotero-Server-ID": "membership-example" }
  let collection =
    #|{"key":"ABCD2345","version":4,"library":{"type":"group","id":7},"data":{"name":"Reading","parentCollection":false}}
  fn item() -> Json {
    {
      "key": "NATE2345",
      "version": if saved.val {
        8
      } else {
        7
      },
      "library": { "type": "group", "id": 7 },
      "data": {
        "itemType": "note",
        "note": "<p>Example note</p>",
        "collections": if saved.val {
          ["EFGH5678", "ABCD2345"]
        } else {
          ["EFGH5678"]
        },
      },
    }
  }
  let body = match (req.meth, req.path) {
    (Get, "/api/") => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      ""
    }
    (Get, "/api/groups/7/collections/ABCD2345") => {
      headers["Last-Modified-Version"] = "4"
      collection
    }
    (Get, "/api/groups/7/items/NATE2345") => {
      headers["Last-Modified-Version"] = if saved.val { "8" } else { "7" }
      assert_true(req.headers.get("Zotero-API-Key") is None)
      item().stringify()
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      (
        #|{"key":"SyntheticMembershipGrant","remember":false}
      )
    }
    (Post, "/api/groups/7/items") => {
      assert_false(saved.val)
      assert_true(req.headers.get("Zotero-Write-Token") is None)
      assert_eq(
        req.headers.get("Zotero-API-Key"),
        Some("SyntheticMembershipGrant"),
      )
      assert_eq(
        conn.read_all(),
        b"[{\"collections\":[\"EFGH5678\",\"ABCD2345\"],\"key\":\"NATE2345\",\"version\":7}]",
      )
      saved.val = true
      headers["Last-Modified-Version"] = "8"
      let receipt : Json = {
        "successful": { "0": item() },
        "success": { "0": "NATE2345" },
        "unchanged": {},
        "failed": {},
      }
      receipt.stringify()
    }
    _ => fail("unexpected example request")
  }
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let saved = Ref(false)
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          serve_membership_example(saved, req, conn)
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let key = @sdk.ItemKey::parse("NATE2345")
      let collection = @sdk.CollectionKey::parse("ABCD2345")
      let plan = library.collections().add_items(Key(collection), [key])
      assert_true(
        plan.entries[0].changes
        is {
          "collections": {
            "before": ["EFGH5678"],
            "after": ["EFGH5678", "ABCD2345"],
            ..
          },
          ..
        },
      )
      let result = plan
        .operation()
        .submit(authorize=() => client.authorize("Membership example"))
      guard result.entries[0].outcome is Updated(version) else {
        fail("membership unconfirmed")
      }
      let readback = library.items().get(key)
      assert_eq(readback.version.0, version.0)
      assert_true(
        readback.raw
        is {
          "data": {
            "note": "<p>Example note</p>",
            "collections": ["EFGH5678", "ABCD2345"],
            ..
          },
          ..
        },
      )
      println("\{key.0} added to \{plan.collection_name} (\{collection.0})")
    }
  })
}
