///|
// Only packages in this module can construct a credential writer.
struct Writer {
  write : (String, Bytes) -> Bool
}

///|
pub fn writer(write : (String, Bytes) -> Bool) -> Writer {
  { write, }
}

///|
pub fn Writer::store(self : Writer, id : String, key : Bytes) -> Bool {
  (self.write)(id, key)
}
