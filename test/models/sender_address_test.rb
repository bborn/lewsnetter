require "test_helper"

class SenderAddressTest < ActiveSupport::TestCase
  setup do
    @team = FactoryBot.create(:onboarded_user).current_team
  end

  test "requires an email" do
    sender = SenderAddress.new(team: @team, email: nil)
    refute sender.valid?
    assert_includes sender.errors[:email], "can't be blank"
  end

  # Regression for B10 (deep QA 2026-05-13): the model used to accept any
  # non-blank string as an email, so "not-an-email" round-tripped from the
  # form and showed up in the sender index. A bad sender address poisons SES
  # verification and breaks every campaign send.
  test "rejects values that aren't valid email addresses" do
    sender = SenderAddress.new(team: @team, email: "not-an-email")
    refute sender.valid?
    assert_includes sender.errors[:email], "must be a valid email address"
  end

  test "rejects values with whitespace" do
    sender = SenderAddress.new(team: @team, email: "foo @example.com")
    refute sender.valid?
    assert_includes sender.errors[:email], "must be a valid email address"
  end

  test "formats an ordinary display name without changing the saved address" do
    sender = SenderAddress.new(team: @team, email: "news@example.com", name: "Daily News")
    assert_equal '"Daily News" <news@example.com>', sender.formatted_from_address
    assert_equal "Daily News", sender.name
  end

  test "sends a name with other characters as encoded words, outside quotes" do
    sender = SenderAddress.new(team: @team, email: "news@example.com", name: "Zoë \"Z\"\r\nNews")
    assert_equal "=?UTF-8?B?Wm/DqyAiWiIgTmV3cw==?= <news@example.com>", sender.formatted_from_address
  end

  test "splits a long name into encoded words that mail clients join again" do
    name = "ニュースレター編集部からのお知らせ" * 3
    from = SenderAddress.new(team: @team, email: "news@example.com", name: name).formatted_from_address

    assert_equal name, Mail::Encodings.value_decode(Mail::Address.new(from).display_name)
    # RFC 2047 allows at most 75 characters in one encoded word.
    assert_operator from.scan(/=\?\S+\?=/).map(&:size).max, :<=, 75
  end

  test "reply_to is optional" do
    assert SenderAddress.new(team: @team, email: "a@example.com").valid?
    assert SenderAddress.new(team: @team, email: "a@example.com", reply_to: "").valid?
  end

  test "accepts a valid reply_to" do
    sender = SenderAddress.new(team: @team, email: "a@example.com", reply_to: "help@example.com")
    assert sender.valid?
    assert_equal ["help@example.com"], sender.reply_to_addresses
  end

  test "rejects an invalid reply_to" do
    ["not-an-email", "foo @example.com"].each do |bad|
      sender = SenderAddress.new(team: @team, email: "a@example.com", reply_to: bad)
      refute sender.valid?, "expected #{bad.inspect} to be rejected"
      assert_includes sender.errors[:reply_to], "must be a valid email address"
    end
  end

  test "a whitespace-only reply_to is stored as nil" do
    sender = @team.sender_addresses.create!(email: "a@example.com", reply_to: "   ")
    assert_nil sender.reload.reply_to
    assert_equal [], sender.reply_to_addresses
  end

  test "accepts a properly-formed email" do
    sender = SenderAddress.new(team: @team, email: "ok@example.com", name: "OK")
    assert sender.valid?, sender.errors.full_messages.inspect
  end

  test "destroying a sender address nullifies campaigns and sequences that reference it" do
    sender = FactoryBot.create(:sender_address, team: @team)
    campaign = FactoryBot.create(:campaign, team: @team, sender_address: sender)
    sequence = FactoryBot.create(:sequence, team: @team, sender_address: sender)
    step = FactoryBot.create(:sequence_step, sequence: sequence)

    assert_difference -> { SenderAddress.count }, -1 do
      sender.destroy!
    end

    assert_nil campaign.reload.sender_address_id
    assert_nil sequence.reload.sender_address_id
    assert_nil step.campaign.reload.sender_address_id
  end

  test "cannot delete the sender while a campaign is sending" do
    sender = create(:sender_address, team: @team)
    campaign = create(:campaign, team: @team, sender_address: sender, status: "sending")

    refute sender.destroy
    assert_match(/campaign/i, sender.errors.full_messages.to_sentence)
    assert_equal sender.id, campaign.reload.sender_address_id
  end
end
