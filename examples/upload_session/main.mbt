///|
fn main {
  guard @env.args() is [_, base] && base.has_prefix("http://127.0.0.1:") else {
    @env.exit(2)
  }
  let client = @sdk.Client::new(base_url=base)
  guard client.server_info().server_id.0 == "upload-session-fixture" else {
    @env.exit(2)
  }
  let attachments = client.personal_library().attachments()
  // New checks the saved synced hash, not the disk. It can overwrite a
  // pre-existing local file with no synced hash. This is a synthetic fixture.
  let session = attachments.upload(
    @sdk.ItemKey::parse("ABCD2345"),
    b"abc",
    "fixture.bin",
    0L,
    New,
  )
  let result = session.run(() => client.authorize("Synthetic upload example"))
  guard result.status is Registered(version) else {
    fail("fixture registration not confirmed")
  }
  println("Registered library version \{version.0}")
}
