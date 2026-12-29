///|
fn main {
  guard @env.args() is [_, base] && base.has_prefix("http://127.0.0.1:") else {
    @env.exit(2)
  }
  let client = @sdk.Client::new(base_url=base)
  // This example never writes to an ordinary Zotero profile.
  guard client.server_info().server_id.0 == "attachment-records-fixture" else {
    @env.exit(2)
  }
  let attachments = client.personal_library().attachments()
  let draft = @sdk.AttachmentDraft::linked_url(
    "Fixture attachment", "https://example.invalid/reference",
  )
  let plan = attachments.preview_create(draft)
  let grant = client.authorize("Synthetic attachment consumer")
  guard plan.submit(grant) is Created(key, version) else {
    fail("fixture creation not confirmed")
  }
  let stored = attachments.get(key)
  assert_eq(stored.version.0, version.0)
  let edit = @sdk.AttachmentEdit::new(title="Updated fixture attachment")
  let update = attachments.preview_update(key, edit)
  guard update.submit(grant) is Updated(_, new_version) else {
    fail("fixture update not confirmed")
  }
  println("\{key.0} \{version.0} -> \{new_version.0}")
}
