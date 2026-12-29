///|
const CHECK_ATTACHMENT_CREATE = "attachments.create.check"

///|
async fn AttachmentPreview::find_attachment_candidates(
  self : AttachmentPreview,
  items : Items,
  draft : AttachmentDraft,
  grant : Authorization,
) -> AttachmentWriteCheck {
  let scan = items.scan_records(LibraryItems, None, CHECK_ATTACHMENT_CREATE, validate=item => {
    guard self.has_attachment_library_id(item) else {
      raise diagnostic(
        InvalidResponse,
        operation=CHECK_ATTACHMENT_CREATE,
        status=200,
      )
    }
  })
  let target = draft.creation_payload()
  let candidates = []
  let mut complete = true
  for item in scan.entries {
    guard is_not_write_secret(item.key.0, grant, self.submission.token) &&
      item.data is Attachment &&
      item.raw is { "data": Object(data), .. } &&
      data.get("deleted") is (None | Some(False)) &&
      data.get("parentItem") == target.get("parentItem") else {
      continue
    }
    let mut matches = true
    for name, value in target {
      if name == "title" {
        if !(data.get(name) is Some(String(title)) &&
          title.trim().to_owned() == draft.title) {
          matches = false
        }
      } else if name != "path" && data.get(name) != Some(value) {
        matches = false
      }
    }
    if matches && draft.target is Local(expected) {
      matches = items.matches_link_target(item.key, data.get("path"), expected) catch {
        ClientError(f) if f.reason == InstanceChanged => {
          complete = false
          break
        }
        e => {
          if @async.is_being_cancelled() {
            raise e
          }
          complete = false
          false
        }
      }
    }
    if matches {
      candidates.push(item.key)
    }
  }
  Candidates(ReadOnlyArray::from_array(candidates), complete)
}

///|
async fn Items::matches_link_target(
  self : Items,
  key : ItemKey,
  stored : Json?,
  expected : String,
) -> Bool {
  let invalid = diagnostic(
    InvalidResponse,
    operation=CHECK_ATTACHMENT_CREATE,
    status=200,
  )
  guard stored is Some(String(path)) else { raise invalid }
  if !path.has_prefix("attachments:") {
    return attachment_local_path(path) == expected
  }
  let location = self.library.attachments().file_url(key)
  guard location.url.strip_prefix("file://") is Some(encoded) else {
    raise invalid
  }
  let lower = encoded.to_lower()
  guard !lower.contains("%2f") && !lower.contains("%5c") else { raise invalid }
  let path = @percent.decode(encoded) catch { _ => raise invalid }
  let path = if @path.sep == '\\' {
    guard path.strip_prefix("/") is Some(drive_path) else { raise invalid }
    drive_path.to_owned()
  } else {
    path
  }
  attachment_local_path(path) == expected
}
