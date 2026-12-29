///|
fn show(label : String, result : @sdk.SchemaCatalogResult) -> Unit {
  println(
    "\{label} (\{result.server_id.0}, schema \{result.zotero_schema_version})",
  )
  for entry in result.entries {
    println("  \{entry.name}\t\{entry.localized}")
  }
}

///|
fn main {
  // This example owns its loopback service; it never opens desktop Zotero.
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((request, conn) => {
        guard request.meth is Get else { fail("expected a read-only request") }
        let body : Json? = match request.path {
          "/api/" => None
          "/api/itemTypes" =>
            Some([{ "itemType": "book", "localized": "书籍" }])
          "/api/itemFields" =>
            Some([
              { "field": "title", "localized": "标题" },
              { "field": "ISBN", "localized": "ISBN" },
            ])
          "/api/itemTypeFields?itemType=book" =>
            Some([{ "field": "ISBN", "localized": "ISBN" }])
          "/api/itemTypeCreatorTypes?itemType=book" =>
            Some([{ "creatorType": "author", "localized": "作者" }])
          "/api/creatorFields" =>
            Some([
              { "field": "firstName", "localized": "First" },
              { "field": "lastName", "localized": "Last" },
              { "field": "name", "localized": "Name" },
            ])
          _ => fail("unexpected directory request")
        }
        conn.send_response(200, "Synthetic", extra_headers={
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": "44",
          "Zotero-Server-ID": "catalog-example",
        })
        if body is Some(rows) {
          conn.text.write(rows.stringify())
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let catalog = client.schema_catalog()
    let types = catalog.item_types()
    show("Item types", types)
    show("All item fields", catalog.item_fields())
    if types.entries.get(0) is Some(item_type) {
      let name = item_type.name // Pass the protocol name, not 书籍.
      show("Fields for \{name}", catalog.fields_for_type(name))
      show("Creator roles for \{name}", catalog.creator_types_for_type(name))
    } else {
      println("No item types; skipping type-specific directories.")
    }
    show("Creator name fields", catalog.creator_fields())
  }
}
