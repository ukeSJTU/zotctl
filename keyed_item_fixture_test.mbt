///|
suberror KeyedFixtureDisconnected

///|
// These fixtures reuse one synthetic instance ID and therefore share a write gate.
let keyed_fixture_slot : @async.Semaphore = @async.Semaphore(1)

///|
async fn with_keyed_fixture(
  respond : async (@http.RequestHeader, @http.ServerConnection, @http.Headers) -> Unit,
  test_case : async (@zotctl.Client, Array[(@http.RequestMethod, String)]) -> Unit,
  leading_zero_port~ : Bool = false,
  observe_url? : (String) -> Unit,
  root_retry_after? : () -> String?,
) -> Unit {
  keyed_fixture_slot.acquire()
  defer keyed_fixture_slot.release()
  let server = listen_loopback_http()
  let requests = []
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        requests.push((req.meth, req.path))
        let headers : @http.Headers = {
          "Zotero-Server-ID": "keyed-fixture",
          "Zotero-Schema-Version": "44",
        }
        match (req.meth, req.path) {
          (Get, "/api/") if root_retry_after is Some(delay) &&
            delay() is Some(value) => {
            headers["Retry-After"] = value
            conn.send_response(429, "Rate limited", extra_headers=headers)
          }
          (Get, "/api/") => {
            headers["X-Zotero-Version"] = "10.0.11"
            headers["Zotero-API-Version"] = "3"
            conn.send_response(200, "Fixture", extra_headers=headers)
          }
          (Get, "/api/schema") => {
            conn.send_response(200, "Schema", extra_headers=headers)
            let schema =
              #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"}],"creatorTypes":[{"creatorType":"author","primary":true}]}]}
            conn.text.write(schema)
          }
          _ =>
            respond(req, conn, headers) catch {
              KeyedFixtureDisconnected => return
              e => raise e
            }
        }
        conn.end_response()
      })
    })
    let address = server.local_addr().to_string()
    let address = if leading_zero_port {
      guard address[:].split_once(":") is Some((host, port)) else {
        fail("expected IPv4 fixture address")
      }
      "\{host}:0\{port}"
    } else {
      address
    }
    let base_url = "http://\{address}/api/"
    if observe_url is Some(observe) {
      observe(base_url)
    }
    test_case(@zotctl.Client::new(base_url~), requests)
  })
}

///|
async fn keyed_record(
  conn : @http.ServerConnection,
  headers : @http.Headers,
  id : Int32,
  version : Int32,
  data : Json,
  group~ : Bool = false,
  key~ : String = "ABCD2345",
) -> Unit {
  headers["Last-Modified-Version"] = version.to_string()
  conn.send_response(200, "Item", extra_headers=headers)
  let record : Json = {
    "key": key,
    "version": version,
    "library": { "type": if group { "group" } else { "user" }, "id": id },
    "data": data,
  }
  conn.text.write(record.stringify())
}

///|
async fn keyed_grant(
  conn : @http.ServerConnection,
  headers : @http.Headers,
  key~ : String = "SyntheticKeyedGrant",
) -> Unit {
  ignore(conn.read_all())
  conn.send_response(200, "Grant", extra_headers=headers)
  let body : Json = { "key": key, "remember": false }
  conn.text.write(body.stringify())
}

///|
async fn keyed_versions(
  conn : @http.ServerConnection,
  headers : @http.Headers,
  version : Int32,
  entries : Map[String, Json],
) -> Unit {
  headers["Last-Modified-Version"] = version.to_string()
  headers["Total-Results"] = entries.length().to_string()
  conn.send_response(200, "Versions", extra_headers=headers)
  conn.text.write(Json::object(entries).stringify())
}

///|
async fn with_anonymous_keyed_patch(
  respond : async (@http.ServerConnection, @http.Headers, Ref[Int32]) -> Unit,
  test_case : async (
    @zotctl.KeyedItemOperation,
    @zotctl.Authorization,
    Array[(@http.RequestMethod, String)],
  ) -> Unit,
  inspect_plan? : (@zotctl.KeyedItemPreview) -> Unit raise,
  leading_zero_port~ : Bool = false,
) -> Unit {
  let stored = Ref(17)
  with_keyed_fixture(
    leading_zero_port~,
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/users/0/items/ABCD2345") =>
          keyed_record(conn, headers, 0, stored.val, {
            "itemType": "journalArticle",
            "title": if stored.val > 17 {
              "New"
            } else {
              "Old"
            },
            "DOI": "10.1000/retained",
          })
        (Get, "/api/users/0/items?includeTrashed=1&format=versions") =>
          keyed_versions(conn, headers, stored.val, { "ABCD2345": stored.val })
        (Post, "/api/local/authorize") => keyed_grant(conn, headers)
        (Patch, "/api/users/0/items/ABCD2345") => {
          assert_eq(@json.parse(conn.text.read_all()), {
            "title": "New",
            "version": 17,
          })
          respond(conn, headers, stored)
        }
        _ =>
          conn.send_response(500, "Unexpected request", extra_headers=headers)
      }
    },
    (client, requests) => {
      let items = client.personal_library().items()
      let plan = items.patch_or_create(
        @zotctl.ItemKey::parse("ABCD2345"),
        @zotctl.AllowItemCreation,
        @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
      )
      if inspect_plan is Some(inspect) {
        inspect(plan)
      }
      let grant = client.authorize("Fixture")
      test_case(plan.operation(), grant, requests)
    },
  )
}
