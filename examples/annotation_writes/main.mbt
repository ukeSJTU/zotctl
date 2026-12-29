///|
// The caller supplies the serialized reader position and its sort index.
// No Zotero installation, actual file or system credential store is used.
async fn annotate(
  client : @sdk.Client,
  position : String,
  sort_index : String,
) -> Unit {
  let annotations = client.personal_library().annotations()
  let parent = @sdk.ItemKey::parse("FILE2345")
  let draft = @sdk.AnnotationDraft::new(
    parent,
    Highlight,
    position~,
    sort_index~,
    color="#ffd400",
    selected_text="Synthetic reader selection",
  )
  let creation = annotations.preview_create(draft)
  let grant = client.authorize("Offline annotation example")
  guard creation.submit(grant) is Created(key, _) else {
    fail("creation not confirmed; do not replay")
  }
  let record = annotations.get(key)
  guard record.parent.0 == parent.0 &&
    record.annotation_position == Some(position) else {
    fail("unexpected read-back")
  }
  let edit = @sdk.AnnotationEdit::new(comment="Review this passage")
  let update = annotations.preview_update(record.item.key, edit)
  if !update.fields.is_empty() {
    let grant = client.authorize("Offline annotation example")
    guard update.submit(grant) is Updated(key, version) else {
      fail("update not confirmed; do not replay")
    }
    let updated = annotations.get(key)
    guard updated.annotation_comment == Some("Review this passage") else {
      fail("unexpected updated comment")
    }
    println("Annotation \{key.0} at version \{version.0}")
  }
}

///|
const EXAMPLE_INSTANCE = "annotation-example"

///|
const EXAMPLE_KEY = "MARK2345"

///|
async fn reply(
  conn : @http.ServerConnection,
  body : Json,
  version : Int32,
) -> Unit {
  conn.send_response(200, "Synthetic", extra_headers={
    "Zotero-Server-ID": EXAMPLE_INSTANCE,
    "Last-Modified-Version": version.to_string(),
  })
  conn.text.write(body.stringify())
}

///|
fn item(key : String, version : Int32, data : Json) -> Json {
  {
    "key": key,
    "version": version,
    "library": { "type": "user", "id": 0 },
    "data": data,
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
  let mut stored = None
  let mut version = 3
  @async.with_task_group() <| tasks => {
    tasks.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((request, conn) => {
        match request.path {
          "/api/" if request.meth is Get =>
            conn.send_response(200, "Synthetic", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "Zotero-Server-ID": EXAMPLE_INSTANCE,
            })
          "/api/local/authorize" if request.meth is Post => {
            ignore(conn.read_all())
            reply(conn, { "key": "SyntheticGrant", "remember": false }, version)
          }
          "/api/users/0/items/FILE2345" if request.meth is Get =>
            reply(
              conn,
              item("FILE2345", 3, {
                "itemType": "attachment",
                "linkMode": "imported_file",
                "contentType": "application/pdf",
              }),
              3,
            )
          "/api/users/0/items/MARK2345" if request.meth is Get => {
            guard stored is Some(data) else {
              fail("no synthetic annotation saved")
            }
            reply(conn, item(EXAMPLE_KEY, version, data), version)
          }
          "/api/users/0/items" if request.meth is Post => {
            guard request.headers.get("Zotero-API-Key") ==
              Some("SyntheticGrant") else {
              fail("wrong fixture credential")
            }
            let body = @json.parse(@utf8.decode(conn.read_all()))
            if stored is Some(Object(data)) {
              guard body
                is [
                  {
                    "key": String(EXAMPLE_KEY),
                    "version": Number(old, ..),
                    "annotationComment": String(comment),
                    ..
                  },
                ] &&
                old == version.to_double() else {
                fail("unexpected synthetic update")
              }
              data["annotationComment"] = Json::string(comment)
            } else {
              guard body is [{ "itemType": String("annotation"), .. } as data] else {
                fail("unexpected synthetic creation")
              }
              stored = Some(data)
            }
            version += 1
            reply(
              conn,
              {
                "success": { "0": EXAMPLE_KEY },
                "successful": {
                  "0": item(EXAMPLE_KEY, version, stored.unwrap()),
                },
                "unchanged": {},
                "failed": {},
              },
              version,
            )
          }
          _ => fail("unexpected synthetic request")
        }
      })
    }
    annotate(
      client, "{\"pageIndex\":0,\"rects\":[[12,24,60,36]]}", "00000|000000|00024",
    )
  }
}
