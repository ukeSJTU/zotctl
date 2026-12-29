///|
/// One attempt to submit a prepared fulltext write. Retain this handle before
/// submitting when the caller needs to query a receipt after cancellation.
///
/// ```mbt check
/// test {
///   let snapshot = (op : @zotctl.FulltextWriteOperation) => op.report()
///   ignore(snapshot)
/// }
/// ```
struct FulltextWriteOperation {
  plan : FulltextWritePreview
  mut result : FulltextWriteReport?
  mut running : Bool
}

///|
/// Prepare a queryable operation without authorizing or sending requests.
///
/// ```mbt check
/// test {
///   let pending = (preview : @zotctl.FulltextWritePreview) => {
///     preview.operation().report()
///   }
///   ignore(pending)
/// }
/// ```
pub fn FulltextWritePreview::operation(
  self : FulltextWritePreview,
) -> FulltextWriteOperation {
  { plan: self, result: None, running: false, }
}

///|
/// Return the latest safe snapshot. `None` means no write was dispatched
/// and there is no completed report. A pending response is `Unknown`.
///
/// ```mbt check
/// test {
///   let query = (op : @zotctl.FulltextWriteOperation) => op.report() is None
///   ignore(query)
/// }
/// ```
pub fn FulltextWriteOperation::report(
  self : FulltextWriteOperation,
) -> FulltextWriteReport? {
  self.result
}

///|
/// Execute the preview with a grant. Cancellation propagates and does not
/// start recovery reads. Do not resubmit after a result or possible dispatch.
///
/// ```mbt check
/// test {
///   let send : async (@zotctl.FulltextWriteOperation, @zotctl.Authorization) -> @zotctl.FulltextWriteReport = (
///     op,
///     grant,
///   ) => op.submit(grant)
///   ignore(send)
/// }
/// ```
pub async fn FulltextWriteOperation::submit(
  self : FulltextWriteOperation,
  grant : Authorization,
) -> FulltextWriteReport {
  self.submit_fulltext_write(self.plan.fulltext, grant)
}
