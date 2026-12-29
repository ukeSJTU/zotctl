///|
/// A read-only summary of whether an attachment needs a write. Identical means
/// the exact content and every supplied statistic already match.
///
/// ```mbt check
/// test {
///   let skip = (status : @zotctl.FulltextWriteDisposition) => status is Identical
///   ignore(skip)
/// }
/// ```
pub enum FulltextWriteDisposition {
  NeedsWrite
  Identical
  Blocked(Failure)
}

///|
/// One safe preview entry, without content or server response data.
///
/// ```mbt check
/// test {
///   let key = (row : @zotctl.FulltextWriteEntry) => row.key.0
///   ignore(key)
/// }
/// ```
pub struct FulltextWriteEntry {
  key : ItemKey
  disposition : FulltextWriteDisposition
}

///|
/// A prepared replacement bound to its originating client and library.
///
/// ```mbt check
/// test {
///   let count = (plan : @zotctl.FulltextWritePreview) => plan.entries.length()
///   ignore(count)
/// }
/// ```
pub struct FulltextWritePreview {
  library : LibraryId
  server_id : ServerId
  condition : LibraryVersion?
  entries : ReadOnlyArray[FulltextWriteEntry]
  priv fulltext : Fulltext
  priv rows : Array[FulltextWriteRow]
}

///|
priv struct FulltextWriteRow {
  update : FulltextUpdate
  library_id : String?
  observed : (Item, FulltextResult)?
  disposition : FulltextWriteDisposition
}

///|
/// Read the attachment detail and complete cache without requesting a grant.
/// The result is not an atomic snapshot.
///
/// ```mbt check
/// test {
///   let fulltext = @zotctl.Client::new().personal_library().fulltext()
///   let update = @zotctl.FulltextUpdate::new(
///     @zotctl.ItemKey::parse("ABCD2345"),
///     "",
///   )
///   let preview : async () -> @zotctl.FulltextWritePreview = () => {
///     fulltext.preview_put(update)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Fulltext::preview_put(
  self : Fulltext,
  update : FulltextUpdate,
) -> FulltextWritePreview {
  self.fulltext_write_preview([update], None)
}

///|
/// Preview exactly one physical batch (1–10 distinct attachments). Use a
/// library version obtained from the same library. A bare `LibraryVersion`
/// cannot itself prove its provenance.
///
/// ```mbt check
/// test {
///   let library = @zotctl.Client::new().personal_library()
///   let preview : async () -> @zotctl.FulltextWritePreview = () => {
///     let version = library.items().list(limit=1).version
///     let update = @zotctl.FulltextUpdate::new(
///       @zotctl.ItemKey::parse("ABCD2345"),
///       "",
///     )
///     library.fulltext().preview_write_many([update], version)
///   }
///   ignore(preview)
/// }
/// ```
pub async fn Fulltext::preview_write_many(
  self : Fulltext,
  updates : Array[FulltextUpdate],
  condition : LibraryVersion,
) -> FulltextWritePreview {
  let keys = Set([])
  guard condition.0 >= 0L &&
    condition.0 <= MAX_SAFE_FULLTEXT_INTEGER &&
    updates.length() >= 1 &&
    updates.length() <= 10 &&
    updates
    .iter()
    .all(update => {
      if keys.contains(update.key.0) {
        false
      } else {
        keys.insert(update.key.0)
        true
      }
    }) else {
    raise diagnostic(InputError, operation=FULLTEXT_WRITE)
  }
  self.fulltext_write_preview(updates.copy(), Some(condition))
}

///|
async fn Fulltext::fulltext_write_preview(
  self : Fulltext,
  updates : Array[FulltextUpdate],
  condition : LibraryVersion?,
) -> FulltextWritePreview {
  let server_id = self.library.client.attachment_write_server().server_id
  let library = self.library.target_id()
  let rows = []
  let mut anchor = None
  for update in updates {
    let row = self.fulltext_write_read(update, accept_target=item => {
      anchor is None || anchor == Some(item.record_library_id())
    })
    if library is Personal && row.library_id is Some(_) {
      guard anchor is None || anchor == row.library_id else {
        raise diagnostic(LibraryMismatch, operation=FULLTEXT_WRITE)
      }
      anchor = row.library_id
    }
    rows.push(row)
  }
  {
    library,
    server_id,
    condition,
    entries: ReadOnlyArray::from_array(
      rows.map(row => { key: row.update.key, disposition: row.disposition, }),
    ),
    fulltext: self,
    rows,
  }
}

///|
fn fulltext_library_ids_disagree(ids : Iter[String?]) -> Bool {
  let mut expected = None
  for id in ids {
    guard id is Some(_) else { continue }
    if expected is Some(_) && id != expected {
      return true
    }
    expected = id
  }
  false
}

///|
async fn Fulltext::fulltext_write_read(
  self : Fulltext,
  update : FulltextUpdate,
  accept_target~ : (Item) -> Bool = _ => true,
) -> FulltextWriteRow {
  let mut library_id = None
  try {
    let item = self.library.items().read_record(update.key, FULLTEXT_ATTACHMENT)
    library_id = Some(item.record_library_id())
    guard accept_target(item) &&
      item.data is Attachment &&
      item.raw is { "data": Object(fields), .. } &&
      fields.get("deleted") is (None | Some(False)) &&
      unavailable_fulltext_reason(item) is CacheMiss else {
      raise diagnostic(
        InputError,
        operation=FULLTEXT_WRITE,
        status=200,
        item_key=update.key,
      )
    }
    let cache = self.library.read_attachment_fulltext(item, 0, None)
    let disposition = match cache {
      Read(text) if update.matches_fulltext(text) => Identical
      Read(_) | Unavailable({ reason: CacheMiss, .. }) => NeedsWrite
      Unavailable(_) =>
        raise diagnostic(
          InputError,
          operation=FULLTEXT_WRITE,
          status=404,
          item_key=update.key,
        )
    }
    { update, library_id, observed: Some((item, cache)), disposition, }
  } catch {
    ClientError(f) if f.reason != InstanceChanged =>
      { update, library_id, observed: None, disposition: Blocked(f), }
    e => raise e
  }
}

///|
fn FulltextUpdate::matches_fulltext(
  self : FulltextUpdate,
  text : FulltextContent,
) -> Bool {
  self.content == text.content &&
  fulltext_stat_matches(self.indexed_chars, text.indexed_chars) &&
  fulltext_stat_matches(self.total_chars, text.total_chars) &&
  fulltext_stat_matches(self.indexed_pages, text.indexed_pages) &&
  fulltext_stat_matches(self.total_pages, text.total_pages)
}

///|
fn fulltext_stat_matches(expected : Int64?, actual : Int64?) -> Bool {
  expected is None || expected == actual
}
