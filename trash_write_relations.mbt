///|
fn native_trash_self_relation(item : Item, before : Json, after : Json) -> Bool {
  let id = keyed_item_library(item)
  let path = match item.library {
    Group(_) => "groups/\{id}"
    Personal if id > 0L => "users/\{id}"
    Personal => return false // The Local API's Zero ID does not prove a Zotero local-user URI.
  }
  let uri = Json::string("http://zotero.org/\{path}/items/\{item.key.0}")
  guard before is Object(old) &&
    after is Object(now) &&
    old.get("dc:replaces") is Some(replaces) else {
    return false
  }
  let rest = match replaces {
    String(_) if replaces == uri => []
    Array(values) if values.contains(uri) =>
      values.filter(value => value != uri)
    _ => return false
  }
  let cleaned = old.copy()
  match rest {
    [] => cleaned.remove("dc:replaces")
    [only] => cleaned["dc:replaces"] = only
    _ => cleaned["dc:replaces"] = Json::array(rest)
  }
  same_update_json(Json::object(cleaned), Json::object(now))
}
