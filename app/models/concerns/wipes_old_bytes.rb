# Extended by models with something in them that has to be gone when it is
# removed.
#
# SQLite leaves the old bytes of a row in its file when the row is deleted,
# changed or moved, and every new backup copies them. Adding a row can move
# others. Inside #wiping it overwrites them, so what is removed is really gone
# once the backups from before have expired.
module WipesOldBytes
  def wiping
    connection.execute("PRAGMA secure_delete = ON")
    yield
  ensure
    connection.execute("PRAGMA secure_delete = OFF")
  end
end
