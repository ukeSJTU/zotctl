///|
/// Whether the requested material is complete for this input.
///
/// ```mbt check
/// test {
///   let complete = (state : @reading.ReadingStatus) => state is Success
///   ignore(complete)
/// }
/// ```
pub enum ReadingStatus {
  Success
  Partial
  Failed
  Skipped
}

///|
/// Resource stage that could not be completed.
///
/// ```mbt check
/// test {
///   let checking_parent = (stage : @reading.ReadingStage) => stage is Parent
///   ignore(checking_parent)
/// }
/// ```
pub enum ReadingStage {
  Parent
  Children
  Annotations
  Fulltext
}

///|
/// Why a requested part could not be returned.
///
/// ```mbt check
/// test {
///   let conflict = (reason : @reading.ReadingFailureReason) => {
///     reason is SourceConflict
///   }
///   ignore(conflict)
/// }
/// ```
pub enum ReadingFailureReason {
  ResourceFailure(@sdk.Failure)
  SourceConflict
  FulltextUnavailable(@sdk.FulltextUnavailable)
}

///|
/// A failed read, with the affected key and service diagnostic (not its body).
///
/// ```mbt check
/// test {
///   let status = (failure : @reading.ReadingFailure) => {
///     match failure.reason {
///       ResourceFailure(cause) => cause.http_status
///       _ => None
///     }
///   }
///   ignore(status)
/// }
/// ```
pub struct ReadingFailure {
  key : @sdk.ItemKey
  stage : ReadingStage
  reason : ReadingFailureReason
}

///|
/// Select the default materials or limit the read to one kind.
///
/// ```mbt check
/// test {
///   let selection : @reading.ReadingSelection = OnlyAbstract
///   ignore(selection)
/// }
/// ```
pub(all) enum ReadingSelection {
  Default
  WithFulltext
  OnlyAbstract
  OnlyNotes
  OnlyAttachments
  OnlyAnnotations
  OnlyFulltext
}

///|
/// One attachment and the material attributed to it. `Some([])` annotations
/// means the requested scan found no match; a missing field is either
/// unrequested or has a corresponding failure on the parent entry.
///
/// ```mbt check
/// test {
///   let source = (attachment : @reading.ReadingAttachment) => attachment.item.key
///   ignore(source)
/// }
/// ```
pub struct ReadingAttachment {
  item : @sdk.Item
  annotations : Array[@sdk.AnnotationRecord]?
  fulltext : @sdk.FulltextContent?
}

///|
/// One item's reading sources, retaining its zero-based input position.
/// Requested empty collections are `Some([])`; look at `failures` to
/// distinguish omitted unrequested material from incomplete reads.
///
/// ```mbt check
/// test {
///   let index = (item : @reading.ReadingMaterial) => item.index
///   ignore(index)
/// }
/// ```
pub struct ReadingMaterial {
  index : Int32
  key : @sdk.ItemKey
  status : ReadingStatus
  parent : @sdk.Item?
  abstract_note : String?
  notes : Array[@sdk.NoteRecord]?
  attachments : Array[ReadingAttachment]?
  failures : Array[ReadingFailure]
}

///|
/// Ordered reading material from one selected library and service instance.
///
/// ```mbt check
/// test {
///   let source = (batch : @reading.ReadingBatch) => batch.server_id
///   ignore(source)
/// }
/// ```
pub struct ReadingBatch {
  library : @sdk.LibraryId
  server_id : @sdk.ServerId
  entries : Array[ReadingMaterial]
}

///|
/// No keys were provided. This error is raised before discovering Zotero.
///
/// ```mbt check
/// test {
///   let empty = (error : Error) => error is @reading.EmptyReadingBatch
///   ignore(empty)
/// }
/// ```
pub suberror EmptyReadingBatch {
  EmptyReadingBatch
}

///|
priv struct ReadingPlan {
  abstract_note : Bool
  notes : Bool
  attachments : Bool
  annotations : Bool
  fulltext : Bool
}

///|
fn ReadingSelection::plan(self : ReadingSelection) -> ReadingPlan {
  let defaults : ReadingPlan = {
    abstract_note: true,
    notes: true,
    attachments: true,
    annotations: true,
    fulltext: false,
  }
  let none : ReadingPlan = {
    abstract_note: false,
    notes: false,
    attachments: false,
    annotations: false,
    fulltext: false,
  }
  match self {
    Default => defaults
    WithFulltext => { ..defaults, fulltext: true, }
    OnlyAbstract => { ..none, abstract_note: true, }
    OnlyNotes => { ..none, notes: true, }
    OnlyAttachments => { ..none, attachments: true, }
    OnlyAnnotations => { ..none, annotations: true, }
    OnlyFulltext => { ..none, fulltext: true, }
  }
}

///|
/// Read the requested bibliographic materials from a selected library.
/// Only the first occurrence of a key is read. Default reads abstracts,
/// notes, attachments and annotations, but not indexed text. One failed
/// part does not discard other verified material. Reads are not a snapshot.
///
/// ```mbt check
/// test {
///   let key = @sdk.ItemKey::parse("PPPP2345")
///   let library = @sdk.Client::new().personal_library()
///   let read : async () -> @reading.ReadingBatch = () => {
///     @reading.read(library, [key], selection=OnlyAnnotations)
///   }
///   ignore(read)
/// }
/// ```
pub async fn read(
  library : @sdk.Library,
  keys : Array[@sdk.ItemKey],
  selection~ : ReadingSelection = Default,
) -> ReadingBatch {
  guard !keys.is_empty() else { raise EmptyReadingBatch }
  let plan = selection.plan()
  let attachment_sources = plan.attachments || plan.annotations || plan.fulltext
  let resources = library.reading_resources()
  let entries = []
  let seen : Set[String] = Set([])
  let verified_parent_keys : Set[String] = Set([])
  let children_by_parent : Map[String, Array[@sdk.Item]] = Map([])
  let owners : Map[String, String] = Map([])
  let conflicts : Set[String] = Set([])
  let mut stopped = None
  for index, key in keys {
    if seen.contains(key.0) {
      continue
    }
    seen.insert(key.0)
    if stopped is Some(cause) {
      entries.push({
        index,
        key,
        status: Skipped,
        parent: None,
        abstract_note: None,
        notes: None,
        attachments: None,
        failures: [{ key, stage: Parent, reason: ResourceFailure(cause), }],
      })
      continue
    }
    let parent = resources.parent(key) catch {
      @sdk.ClientError(cause) => {
        if cause.reason is InstanceChanged {
          stopped = Some(cause)
        }
        entries.push({
          index,
          key,
          status: Failed,
          parent: None,
          abstract_note: None,
          notes: None,
          attachments: None,
          failures: [{ key, stage: Parent, reason: ResourceFailure(cause), }],
        })
        continue
      }
      e => raise e
    }
    guard parent.data is Bibliography(b) else { abort("verified bibliography") }
    verified_parent_keys.insert(key.0)
    let abstract_note = if plan.abstract_note {
      Some(b.abstract_note)
    } else {
      None
    }
    let mut status = Success
    let failures = []
    if plan.notes || attachment_sources {
      let children = Some(resources.children(parent)) catch {
        @sdk.ClientError(cause) => {
          if cause.reason is InstanceChanged {
            stopped = Some(cause)
          }
          status = Partial
          failures.push({
            key,
            stage: Children,
            reason: ResourceFailure(cause),
          })
          None
        }
        e => raise e
      }
      if children is Some(children) {
        children_by_parent[key.0] = children
        for item in children {
          match owners.get(item.key.0) {
            Some(owner) => if owner != key.0 { conflicts.insert(item.key.0) }
            None => owners[item.key.0] = key.0
          }
        }
      }
    }
    entries.push({
      index,
      key,
      status,
      parent: Some(parent),
      abstract_note,
      notes: None,
      attachments: None,
      failures,
    })
  }
  for i, entry in entries {
    guard children_by_parent.get(entry.key.0) is Some(children) else {
      continue
    }
    let children = children.filter(item => {
      if conflicts.contains(item.key.0) ||
        verified_parent_keys.contains(item.key.0) {
        entry.failures.push({
          key: item.key,
          stage: Children,
          reason: SourceConflict,
        })
        false
      } else {
        true
      }
    })
    let notes = if plan.notes {
      Some(
        children.filter_map(item => {
          if item.data is Note {
            Some(item.to_note_record()) catch {
              @sdk.ClientError(cause) => {
                entry.failures.push({
                  key: item.key,
                  stage: Children,
                  reason: ResourceFailure(cause),
                })
                None
              }
            }
          } else {
            None
          }
        }),
      )
    } else {
      None
    }
    let attachments = if attachment_sources {
      Some(
        children.filter_map(item => {
          if item.data is Attachment {
            Some({ item, annotations: None, fulltext: None, })
          } else {
            None
          }
        }),
      )
    } else {
      None
    }
    entries[i] = {
      ..entry,
      status: if entry.failures.is_empty() {
        Success
      } else {
        Partial
      },
      notes,
      attachments,
    }
  }
  if plan.annotations {
    stopped = add_annotations(resources, entries, stopped)
  }
  if plan.fulltext {
    add_fulltext(resources, entries, stopped)
  }
  { library: resources.library_id, server_id: resources.server_id, entries, }
}

///|
async fn add_annotations(
  resources : @sdk.ReadingResources,
  entries : Array[ReadingMaterial],
  stopped : @sdk.Failure?,
) -> @sdk.Failure? {
  let attachments = []
  for entry in entries {
    if entry.attachments is Some(items) {
      for attachment in items {
        attachments.push(attachment.item)
      }
    }
  }
  guard !attachments.is_empty() else { return stopped }
  let records = match stopped {
    Some(cause) => Err(cause)
    None =>
      Ok(resources.annotation_records(attachments)) catch {
        @sdk.ClientError(cause) => Err(cause)
        e => raise e
      }
  }
  let grouped : Map[String, Array[@sdk.AnnotationRecord]] = Map([])
  if records is Ok(records) {
    for record in records {
      let group = grouped.get_or_init(record.parent.0, () => [])
      group.push(record)
    }
  }
  for i, entry in entries {
    guard entry.attachments is Some(items) && !items.is_empty() else {
      continue
    }
    match records {
      Ok(_) =>
        entries[i] = {
          ..entry,
          attachments: Some(
            items.map(attachment => {
              ..attachment,
              annotations: Some(
                grouped.get(attachment.item.key.0).unwrap_or([]),
              ),
            }),
          ),
        }
      Err(cause) => {
        entry.failures.push({
          key: entry.key,
          stage: Annotations,
          reason: ResourceFailure(cause),
        })
        entries[i] = { ..entry, status: Partial, }
      }
    }
  }
  match records {
    Err(cause) if cause.reason is InstanceChanged => Some(cause)
    _ => stopped
  }
}

///|
async fn add_fulltext(
  resources : @sdk.ReadingResources,
  entries : Array[ReadingMaterial],
  stopped : @sdk.Failure?,
) -> Unit {
  let mut stopped = stopped
  for i, entry in entries {
    guard entry.attachments is Some(items) else { continue }
    let attachments = []
    for attachment in items {
      let result = match stopped {
        Some(cause) => Err(ResourceFailure(cause))
        None => {
          let text = Ok(resources.attachment_fulltext(attachment.item)) catch {
            @sdk.ClientError(cause) => {
              if cause.reason is InstanceChanged {
                stopped = Some(cause)
              }
              Err(ResourceFailure(cause))
            }
            e => raise e
          }
          match text {
            Ok(Read(text)) => Ok(text)
            Ok(Unavailable(missing)) => Err(FulltextUnavailable(missing))
            Err(reason) => Err(reason)
          }
        }
      }
      match result {
        Ok(text) => attachments.push({ ..attachment, fulltext: Some(text), })
        Err(reason) => {
          attachments.push(attachment)
          entry.failures.push({
            key: attachment.item.key,
            stage: Fulltext,
            reason,
          })
        }
      }
    }
    entries[i] = {
      ..entry,
      status: if entry.failures.is_empty() {
        Success
      } else {
        Partial
      },
      attachments: Some(attachments),
    }
  }
}
