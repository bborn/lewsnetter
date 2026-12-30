# Sends a finished CSV file that was written to a Tempfile without a name.
module SendsCsv
  private

  def send_csv(file, name)
    response.headers["Cache-Control"] = "no-store"
    response.headers["Content-Length"] = file.size.to_s
    response.headers["Content-Disposition"] = ActionDispatch::Http::ContentDisposition.format(disposition: "attachment", filename: "#{name}.csv")
    self.content_type = "text/csv; charset=utf-8"
    self.response_body = Parts.new(file)
  end

  # Closing the file also deletes it.
  Parts = Data.define(:file) do
    def each
      while (part = file.read(64.kilobytes))
        yield part
      end
    ensure
      file.close
    end
  end
end
