require "test_helper"
require "support/billing_test_helper"
require "support/fake_ses"

# Where billing is on, a team's emails go out while it has a subscription, and
# for 14 days after a declined card.
class SendingNeedsSubscriptionTest < ActionDispatch::IntegrationTest
  include BillingTestHelper
  include FakeSes
  include ActiveJob::TestHelper

  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  setup do
    ses
    @user.verify_email!
    @user.update!(time_zone: "Central Time (US & Canada)")
    @exempt = ENV["BILLING_EXEMPT_EMAILS"]
    ENV["BILLING_EXEMPT_EMAILS"] = ""
  end

  teardown { ENV["BILLING_EXEMPT_EMAILS"] = @exempt }

  def subscribe(status) = create_stripe_subscription(@team, status:, stripe_subscription_id: "sub_1").generic_subscription

  # What the hourly job sends now, when Stripe says the same as we do.
  def mails(stripe: "past_due")
    stub_stripe(stripe_subscription("sub_1", status: stripe))
    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs { CardDeclinedJob.perform_now }
    ActionMailer::Base.deliveries
  end

  {"trialing" => true, "active" => true, "canceling" => true, "overdue" => true,
   "canceled" => false, "initiated" => false, "pending" => false, nil => false}.each do |status, sends|
    test "a subscription that is #{status.inspect} #{sends ? "sends" : "doesn't send"}" do
      subscribe(status)
      assert_equal sends, @team.sending_paid_for?
      SendCampaignJob.perform_now(campaign.id)
      assert_equal sends, @calls.any?
    end
  end

  test "every team sends without billing, and an exempt one with it" do
    assert_not @team.sending_paid_for?
    ENV["BILLING_EXEMPT_EMAILS"] = @user.email
    assert @team.sending_paid_for?
    ENV["BILLING_EXEMPT_EMAILS"] = ""
    ENV.delete("STRIPE_SECRET_KEY")
    assert @team.sending_paid_for?
  end

  test "a due campaign goes back to draft and says why" do
    due = campaign(status: "scheduled", scheduled_for: 1.minute.ago)
    perform_enqueued_jobs(except: ActionMailer::MailDeliveryJob) { ScheduledCampaignDispatchJob.perform_now }
    assert_equal ["draft", CampaignSendCheck::NOT_PAID], [due.reload.status, due.unscheduled_reason]
    assert_empty @calls
  end

  test "a sequence waits, and carries on once it's paid" do
    subscribe("active")
    sequence = sequence_with("Welcome")
    @team.billing_subscriptions.sole.update!(status: "canceled")
    enrollment = sequence.enroll!(@a)
    SequenceStepSendJob.perform_now(enrollment.id, 0)
    assert_empty @calls
    assert_includes sequence.reload.sending_blocked_reason, CampaignSendCheck::NOT_PAID

    subscribe("active")
    travel(2.hours) { SequenceStepSendJob.perform_now(enrollment.id, 0) }
    assert_equal 1, @calls.size
  end

  test "a declined card gives 14 days, with an email at once and one 3 days before the end" do
    freeze_time
    subscription = subscribe("active")
    subscription.update!(status: "overdue")
    subscription.update!(status: "overdue", cycle_ends_at: 1.month.from_now)
    assert_equal 14.days.from_now, @team.sending_stops_at

    first = mails.sole
    assert_equal [[@user.email], "Your card was declined"], [first.to, first.subject]
    stops_at = I18n.l(14.days.from_now.in_time_zone("Central Time (US & Canada)"), format: "%A, %B %-d at %-I:%M %p %Z")
    assert_empty mails
    [first.html_part, first.text_part].each do |part|
      assert_includes Nokogiri::HTML(part.decoded).text.squish, "keep going out as normal until #{stops_at}"
    end

    travel 11.days
    assert_match(/\ASending stops on /, mails.sole.subject)
    assert_empty mails

    travel 3.days - 1.minute
    assert @team.sending_paid_for?
    travel 2.minutes
    assert_not @team.sending_paid_for?
    assert_nil @team.sending_stops_at
  end

  test "no second email once the card works, and a later one starts over" do
    subscription = subscribe("active")
    subscription.update!(status: "overdue")
    mails
    subscription.update!(status: "active")
    assert_nil @team.sending_stops_at
    travel 10.days
    subscription.update!(status: "overdue")
    assert_equal ["Your card was declined"], mails.map(&:subject)
    travel 2.days
    assert_empty mails
    travel 9.days
    assert_equal 1, mails.size
    travel 4.days
    assert_empty mails
  end

  # What Stripe tells us about sub_1.
  def stripe_says(status, cancel_at_period_end: false)
    current = stripe_subscription("sub_1", status:, cancel_at_period_end:)
    stub_stripe(current)
    create(:webhooks_incoming_stripe_webhook, data: {"type" => "customer.subscription.updated", "data" => {"object" => JSON.parse(current.to_json)}}).process
  end

  test "ending a subscription with a declined card neither keeps sending nor gets a new 14 days" do
    freeze_time
    subscribe("active")
    stripe_says("past_due")
    travel 10.days
    [true, false, true].each do |ending|
      stripe_says("past_due", cancel_at_period_end: ending)
      assert_equal 4.days.from_now, @team.sending_stops_at
    end
    travel 5.days
    assert_not @team.sending_paid_for?
  end

  test "Stripe giving up on the card doesn't shorten the 14 days" do
    freeze_time
    subscription = subscribe("active")
    stripe_says("past_due")
    assert_equal ["Your card was declined"], mails.map(&:subject)
    travel 5.days
    stripe_says("canceled")
    assert_equal ["canceled", 9.days.from_now], [subscription.reload.status, @team.sending_stops_at]
    assert_empty mails(stripe: "canceled")
    travel 6.days
    mail = mails(stripe: "canceled").sole
    assert_match(/\ASending stops on /, mail.subject)
    [mail.html_part, mail.text_part].each do |part|
      text = Nokogiri::HTML(part.decoded).text.squish
      assert_includes text, "didn't work, so the subscription has ended"
      assert_includes text, "Subscribe again"
      assert_not_includes text, "Update your card"
    end
    create_stripe_subscription(@team, status: "initiated") # a new checkout, not paid yet
    get account_team_campaigns_path(@team)
    assert_select "a[href='#{account_team_billing_subscriptions_path(@team)}']", text: "Subscribe again"
    assert_empty mails(stripe: "canceled")

    travel 1.day
    paid = subscribe("active")
    assert_nil @team.sending_stops_at
    paid.update!(status: "canceled")
    travel 3.days
    assert_not @team.sending_paid_for?
  end

  test "a payment that comes in while Stripe is asked wins" do
    subscription = subscribe("overdue")
    old = stripe_subscription("sub_1", status: "past_due")
    replace_singleton_method(Stripe::Subscription, :retrieve) do |_id|
      Billing::Subscription.find(subscription.id).update!(status: "active")
      old
    end
    perform_enqueued_jobs { CardDeclinedJob.perform_now }
    assert_equal "active", subscription.reload.status
    assert_empty ActionMailer::Base.deliveries
  end

  test "a card declined on a subscription that is already ending gets 14 days, and paying keeps it to the end" do
    freeze_time
    subscription = subscribe("canceling")
    stripe_says("past_due", cancel_at_period_end: true)
    assert_equal 14.days.from_now, @team.sending_stops_at
    assert_equal ["Your card was declined"], mails.map(&:subject)
    stripe_says("active", cancel_at_period_end: true)
    assert_equal ["canceling", nil], [subscription.reload.status, @team.sending_stops_at]
    travel 20.days
    assert @team.sending_paid_for?
  end

  test "no email to an unverified admin, or when the team doesn't have to pay" do
    @user.update_columns(email_verified_at: nil)
    subscription = subscribe("overdue")
    assert_empty mails
    @user.verify_email!
    ENV["BILLING_EXEMPT_EMAILS"] = @user.email
    subscription.update!(status: "active")
    subscription.update!(status: "overdue")
    assert_empty mails
  end

  test "the hourly job notices a payment whose event got lost" do
    subscription = subscribe("overdue")
    travel 15.days
    assert_not @team.sending_paid_for?
    assert_empty mails(stripe: "active")
    assert_equal "active", subscription.reload.status
    assert @team.sending_paid_for?
  end

  test "an admin who verifies later still gets the email, and one team's trouble doesn't hold up another" do
    broken = create_stripe_subscription(create(:onboarded_user).current_team, status: "overdue", stripe_subscription_id: "sub_unknown")
    @user.update_columns(email_verified_at: nil)
    subscribe("overdue")
    assert_empty mails
    @user.verify_email!
    assert_equal [@user.email], mails.flat_map(&:to)
    assert_equal 0, broken.generic_subscription.reload.overdue_notices
  end

  test "an old date doesn't stop a team that has paid" do
    subscribe("active").update_columns(overdue_since: 1.month.ago)
    assert @team.sending_paid_for?
    assert_nil @team.sending_stops_at
  end

  test "every page says that the card was declined, or that sending has stopped" do
    sign_in @user
    text = ->(path = account_team_campaigns_path(@team)) { get(path) && Nokogiri::HTML(response.body).text.squish }
    subscription = subscribe("active")
    assert_not_includes text.call, "Sending has stopped"
    subscription.update!(status: "overdue")
    assert_includes text.call, "Your emails go out as normal until"
    travel 15.days
    assert_includes text.call, "Sending has stopped"
    assert_select "a[href='#{account_team_billing_subscriptions_path(@team)}']", text: "Go to Billing"
    assert_equal 1, text.call(account_team_email_sending_path(@team)).scan(/Sending has stopped|Subscription required/).size
    @team.ses_configuration.destroy!
    assert_not_includes text.call, "Sending has stopped"
  end
end
