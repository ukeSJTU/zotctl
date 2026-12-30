///|
// Zotero parses library IDs as JavaScript Numbers, not signed 64-bit integers.
const MAX_SAFE_TAG_DELETE_LIBRARY_ID = 9007199254740991L

///|
async fn Library::read_tag_delete_catalog(
  self : Library,
  expected_user? : Int64,
  grant? : Authorization,
) -> (RecordScan, Int64?, Array[Tag]) {
  let target = self.target_id()
  if target is Group(group) && group.0 > MAX_SAFE_TAG_DELETE_LIBRARY_ID {
    raise diagnostic(InputError, operation=TAG_DELETE)
  }
  let client = self.client
  let (id, headers) = client.bound_headers(strict_instance=true)
  async fn read(path : String, numeric_personal : Bool) -> Reply {
    let url = client.url + path
    if grant is Some(grant) &&
      (url.contains(grant.key) || id.0.contains(grant.key)) {
      raise diagnostic(InputError, operation=TAG_DELETE)
    }
    let reply = client.read(
      {
        url,
        headers,
        operation: TAG_DELETE,
        require_instance_on_success: true,
      },
      strict_instance=true,
      hide_delay=seconds => {
        grant is Some(auth) && seconds.to_string().contains(auth.key)
      },
    )
    let status = reply.status
    guard reply.headers.get("Zotero-Server-ID") == Some(id.0) else {
      raise diagnostic(InvalidResponse, operation=TAG_DELETE, status~)
    }
    match status {
      400 if numeric_personal =>
        raise diagnostic(LibraryMismatch, operation=TAG_DELETE, status~)
      404 => raise diagnostic(NotFound, operation=TAG_DELETE, status~)
      _ => reply.require_collection_success(TAG_DELETE)
    }
    reply
  }
  async fn personal_proof(user : Int64?) -> (Int64, Int64?) {
    let path = self.target_id().collection_api_path(user)
    let numeric_personal = user is Some(_)
    let reply = read(
      path + "/items?includeTrashed=1&format=versions",
      numeric_personal,
    )
    reply.require_complete_tag_delete_evidence()
    let version = collection_version(reply, TAG_DELETE)
    let invalid = diagnostic(InvalidResponse, operation=TAG_DELETE, status=200)
    guard collection_json(reply, TAG_DELETE) is Object(versions) &&
      reply.headers.get("Total-Results") is Some(total) &&
      decimal(total) == Some(versions.length()) else {
      raise invalid
    }
    let mut witness = None
    for name, value in versions {
      let key = ItemKey::parse(name) catch { _ => raise invalid }
      let item_version = nonnegative(value) catch { _ => raise invalid }
      guard item_version > 0L && item_version <= version else { raise invalid }
      if witness is None {
        witness = Some((key, item_version))
      }
    }
    guard witness is Some((key, item_version)) else {
      guard user is None else {
        raise diagnostic(LibraryMismatch, operation=TAG_DELETE)
      }
      return (version, None)
    }
    let detail = read(path + "/items/" + key.0, numeric_personal) catch {
      ClientError({ reason: NotFound, .. }) =>
        raise diagnostic(VersionConflict, operation=TAG_DELETE)
      e => raise e
    }
    let item = decode_item(collection_json(detail, TAG_DELETE), id) catch {
      _ => raise invalid
    }
    guard item.key.0 == key.0 &&
      item.version.0 == item_version &&
      collection_version(detail, TAG_DELETE) == item_version else {
      raise diagnostic(VersionConflict, operation=TAG_DELETE)
    }
    guard item.raw is { "library": { "id": raw, .. }, .. } else {
      raise invalid
    }
    let actual = nonnegative(raw) catch { _ => raise invalid }
    guard actual <= MAX_SAFE_TAG_DELETE_LIBRARY_ID else { raise invalid }
    guard user is None || user == Some(actual) else {
      raise diagnostic(LibraryMismatch, operation=TAG_DELETE)
    }
    (version, Some(actual))
  }
  let before = if target is Personal {
    Some(personal_proof(expected_user))
  } else {
    None
  }
  // After proving a signed-in account, the catalogue and the closing
  // witness must come from that numeric route, never from users/0.
  let user = before.bind(proof => proof.1)
  let route_user = user.filter(value => value > 0L)
  let reply = read(
    target.collection_api_path(route_user) + "/tags",
    route_user is Some(_),
  )
  reply.require_complete_tag_delete_evidence()
  let (scan, rows) = self.decode_tag_catalog(id, reply, TAG_DELETE)
  guard scan.version.0 > 0L || rows.is_empty() else {
    raise diagnostic(InvalidResponse, operation=TAG_DELETE, status=200)
  }
  if before is Some((version, actual)) {
    let (after_version, after_user) = personal_proof(route_user)
    guard after_user == actual else {
      raise diagnostic(LibraryMismatch, operation=TAG_DELETE)
    }
    guard version == scan.version.0 && after_version == version else {
      raise diagnostic(VersionConflict, operation=TAG_DELETE)
    }
    guard !(scan.personal_users is PersonalUser(id) && actual != Some(id)) else {
      raise diagnostic(LibraryMismatch, operation=TAG_DELETE)
    }
    guard user is Some(_) || rows.is_empty() else {
      raise diagnostic(InvalidResponse, operation=TAG_DELETE, status=200)
    }
  }
  (scan, user, rows)
}

///|
fn Reply::require_complete_tag_delete_evidence(
  self : Reply,
) -> Unit raise ClientError {
  if self.headers.get("Link") is Some(link) && tag_delete_has_next_link(link) {
    raise diagnostic(InvalidResponse, operation=TAG_DELETE, status=self.status)
  }
}

///|
fn tag_delete_has_next_link(link : String) -> Bool {
  // Only inspect relation parameters; URLs and quoted attributes can contain
  // commas, semicolons, or literal text such as `rel=next`.
  let parameter = StringBuilder()
  let mut in_parameter = false
  let mut in_target = false
  let mut quoted = false
  let mut escaped = false
  for c in link {
    if in_target {
      if c == '>' {
        in_target = false
      }
    } else if quoted {
      if escaped {
        parameter.write_char(c)
        escaped = false
      } else if c == '\\' {
        escaped = true
      } else {
        parameter.write_char(c)
        if c == '"' {
          quoted = false
        }
      }
    } else if c == ';' || c == ',' {
      if in_parameter && tag_delete_is_next_relation(parameter.to_string()) {
        return true
      }
      parameter.reset()
      in_parameter = c == ';'
    } else if in_parameter {
      parameter.write_char(c)
      if c == '"' {
        quoted = true
      }
    } else if c == '<' {
      in_target = true
    }
  }
  in_parameter && tag_delete_is_next_relation(parameter.to_string())
}

///|
fn tag_delete_is_next_relation(parameter : String) -> Bool {
  guard parameter[:].split_once("=") is Some((name, value)) &&
    name.trim(chars=" \t").to_owned().to_lower() == "rel" else {
    return false
  }
  let value = value.trim(chars=" \t")
  let relations = match
    value.strip_prefix("\"").bind(s => s.strip_suffix("\"")) {
    Some(inner) => inner
    None => value
  }
  relations.split(" ").any(word => word.to_owned().to_lower() == "next")
}
