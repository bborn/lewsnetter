require "csv"

module Signups
  # The people a form put on the list, with what each of them agreed to: the
  # owner's record of consent. Somebody who hasn't confirmed isn't in it, because
  # a file of addresses is easily imported as a list.
  class Download
    COLUMNS = {
      email: :email, first_name: :first_name,
      status: ->(signup) do
        if signup.block_reason == Refusal::REASON then "said they didn't ask for it"
        else signup.confirmed? ? "confirmed" : "added without a confirmation email"
        end
      end,
      subscribed_now: ->(signup) { signup.subscriber&.subscribed ? "yes" : "no" },
      signed_up_at: :created_at, confirmed_at: :confirmed_at,
      site: :source_host, ip_address: :ip, confirmed_ip_address: :confirmed_ip, browser: :user_agent,
      headline: ->(signup) { signup.wording["headline"] }, intro: ->(signup) { signup.wording["intro"] },
      button: ->(signup) { signup.wording["button"] }, consent_line: ->(signup) { signup.wording["consent"] },
      questions: ->(signup) { signup.wording["questions"]&.join("\n") },
      answers: ->(signup) { JSON.generate(signup.fields) if signup.fields.present? }
    }.freeze

    attr_reader :rows

    def initialize(form)
      @form = form
    end

    # The finished file, gone once it is closed.
    def to_file
      file = Tempfile.create("signups", anonymous: true)
      # Without this mark Excel shows accents and emoji as gibberish.
      file.write("\uFEFF")
      csv = CSV.new(file)
      csv << COLUMNS.keys
      @rows = 0
      @form.signups.on_list.includes(:subscriber).find_each do |signup|
        csv << COLUMNS.values.map { cell(it.is_a?(Proc) ? it.call(signup) : signup.public_send(it)) }
        @rows += 1
      end
      file.flush
      file.rewind
      file
    rescue
      file&.close
      raise
    end

    private

    # Strangers typed most of this, and a spreadsheet runs what starts with "=".
    def cell(value) = value.respond_to?(:iso8601) ? value.utc.iso8601 : Subscribers::DownloadColumns.guard(value)
  end
end
