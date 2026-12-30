require "test_helper"
require "support/signup_forms"

class SignupJobTest < ActiveSupport::TestCase
  include SignupForms

  def signup(email = "new@list.example", **attributes)
    @form.signups.create!(team: @team, email: email, next_try_at: 10.minutes.from_now, **attributes)
  end

  test "it sends once, however often it runs" do
    row = signup
    3.times { SignupJob.perform_now(row.id) }
    assert_equal ["new@list.example"], @calls
    assert row.reload.waiting?
    assert row.ses_message_id
    assert_nil row.next_try_at
    SignupJob.perform_now(0)
  end

  test "when Amazon says to wait, the upkeep job tries again, for a day" do
    ses { |_, count| FakeSes::TOO_FAST if count == 1 }
    row = signup
    SignupJob.perform_now(row.id)
    row.reload
    assert_equal ["received", nil], [row.state, row.confirmation_sent_at]
    SignupUpkeepJob.perform_now
    assert_equal 1, @calls.size, "not before its time"

    travel 20.minutes
    SignupUpkeepJob.perform_now
    assert_equal 2, @calls.size
    assert row.reload.waiting?

    late = signup("late@list.example")
    travel 25.hours
    SignupUpkeepJob.perform_now
    assert_equal ["blocked", "not_sent"], [late.reload.state, late.block_reason]
    assert_equal 2, @calls.size
  end

  test "an email that may have gone out is never sent again" do
    ses { FakeSes::NO_ANSWER }
    row = signup
    SignupJob.perform_now(row.id)
    tries = @calls.size
    assert row.reload.waiting?
    travel 1.hour
    SignupUpkeepJob.perform_now
    assert_equal tries, @calls.size
  end

  test "an address Amazon refuses is blocked" do
    ses { ses_refusal }
    row = signup
    SignupJob.perform_now(row.id)
    assert_equal ["blocked", "refused"], [row.reload.state, row.block_reason]
  end

  test "a form that closed, or a team without Amazon, sends nothing" do
    row = signup
    @form.close!
    SignupJob.perform_now(row.id)
    assert_equal "form_closed", row.reload.block_reason

    @form.publish!
    row = signup
    @team.ses_configuration.update_columns(encrypted_access_key_id: nil)
    in_production { SignupJob.perform_now(row.id) }
    assert_equal "received", row.reload.state
    assert_empty @calls
  end

  test "a web address in the team's name holds the email back, and the admins hear once a day" do
    @team.update!(name: "Harbor.example Books")
    first = signup
    second = signup("two@list.example")
    assert_difference(-> { ActionMailer::Base.deliveries.size }, 1) { [first, second].each { SignupJob.perform_now(it.id) } }
    mail = ActionMailer::Base.deliveries.last
    [mail.html_part, mail.text_part].each { assert_match(/Your team name has a web address in it \(harbor.example\)/, it.body.to_s) }
    assert_equal ["received", nil], [first.reload.state, first.confirmation_sent_at]
    assert_empty @calls

    @team.update!(name: "Harbor Books")
    travel 61.minutes
    SignupUpkeepJob.perform_now
    assert_equal %w[new@list.example two@list.example], @calls.sort
    assert first.reload.waiting?
  end

  test "turning forms off for every team stops the emails at once, also of a job that has started" do
    waiting = signup
    Team.update_all(signup_forms_enabled: false)
    SignupJob.perform_now(waiting.id)
    assert_equal ["blocked", "form_closed"], [waiting.reload.state, waiting.block_reason]

    Team.update_all(signup_forms_enabled: true)
    started = signup("two@list.example")
    Signups::MailDomain.define_singleton_method(:receives_mail?) { |_| Team.update_all(signup_forms_enabled: false) }
    SignupJob.perform_now(started.id)
    assert_equal ["blocked", "form_closed", nil], [started.reload.state, started.block_reason, started.confirmation_sent_at]
    assert_empty @calls
  end

  test "an email goes out with the team's sender and configuration set" do
    @sender.update!(reply_to: "help@example.com")
    @team.ses_configuration.update!(configuration_set_name: "team-set")
    SignupJob.perform_now(signup.id)
    email = @emails.sole
    assert_equal @sender.formatted_from_address, email[:from_email_address]
    assert_equal ["help@example.com"], email[:reply_to_addresses]
    assert_equal "team-set", email[:configuration_set_name]
  end

  test "the first email creates a missing configuration set, and it is looked up once" do
    sets = missing_configuration_sets
    2.times { |i| SignupJob.perform_now(signup("new#{i}@list.example").id) }
    assert_equal ["lewsnetter-default"], sets
    assert_equal ["waiting"], Signup.distinct.pluck(:state)
    assert @team.ses_configuration.reload.configuration_set_checked_at?
  end

  test "a configuration set the team's keys may not create is looked up again with the next try" do
    denied = true
    sets = missing_configuration_sets { denied }
    row = signup
    SignupJob.perform_now(row.id)
    assert_equal "received", row.reload.state

    denied = false
    travel 61.minutes
    SignupUpkeepJob.perform_now
    assert_equal ["lewsnetter-default"], sets
    assert row.reload.waiting?
  end

  # Amazon knows only the configuration sets in the list this returns, and adds
  # to it unless the block says the keys may not.
  def missing_configuration_sets(&denied)
    sets = []
    not_found = Aws::SESV2::Errors::NotFoundException.new(nil, "Configuration set does not exist.")
    ses { not_found unless sets.include?(@emails.last[:configuration_set_name]) }
    Aws.config[:sesv2][:stub_responses].merge!(
      get_configuration_set: ->(context) { sets.include?(context.params[:configuration_set_name]) ? {} : not_found },
      create_configuration_set: ->(context) {
        next Aws::SESV2::Errors::AccessDeniedException.new(nil, "not authorized") if denied&.call
        sets << context.params[:configuration_set_name]
        {}
      }
    )
    sets
  end

  test "unconfirmed sign-ups go after 30 days, and the record of a consent stays" do
    keep = [signup("a@list.example", state: "confirmed"), signup("b@list.example", state: "added")]
    %w[received waiting blocked].each { |state| signup("#{state}@list.example", state: state) }
    travel 29.days
    young = signup("young@list.example", state: "waiting")
    Signup.where.not(id: young.id).update_all(next_try_at: nil)
    SignupUpkeepJob.perform_now
    assert_equal 6, Signup.count
    travel 2.days
    SignupUpkeepJob.perform_now
    assert_equal [*keep, young].map(&:id), Signup.order(:id).ids
  end
end
