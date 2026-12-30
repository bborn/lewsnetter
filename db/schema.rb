# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_30_190000) do
  create_table "account_onboarding_invitation_lists", force: :cascade do |t|
    t.integer "team_id", null: false
    t.json "invitations"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_account_onboarding_invitation_lists_on_team_id"
  end

  create_table "action_mailbox_inbound_emails", force: :cascade do |t|
    t.integer "status", default: 0, null: false
    t.string "message_id", null: false
    t.string "message_checksum", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["message_id", "message_checksum"], name: "index_action_mailbox_inbound_emails_uniqueness", unique: true
  end

  create_table "action_text_rich_texts", force: :cascade do |t|
    t.string "name", null: false
    t.text "body"
    t.string "record_type", null: false
    t.integer "record_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["record_type", "record_id", "name"], name: "index_action_text_rich_texts_uniqueness", unique: true
  end

  create_table "active_storage_attachments", force: :cascade do |t|
    t.string "name", null: false
    t.string "record_type", null: false
    t.integer "record_id", null: false
    t.integer "blob_id", null: false
    t.datetime "created_at", precision: nil, null: false
    t.index ["blob_id"], name: "index_active_storage_attachments_on_blob_id"
    t.index ["record_type", "record_id", "name", "blob_id"], name: "index_active_storage_attachments_uniqueness", unique: true
  end

  create_table "active_storage_blobs", force: :cascade do |t|
    t.string "key", null: false
    t.string "filename", null: false
    t.string "content_type"
    t.text "metadata"
    t.bigint "byte_size", null: false
    t.string "checksum"
    t.datetime "created_at", precision: nil, null: false
    t.string "service_name", null: false
    t.index ["key"], name: "index_active_storage_blobs_on_key", unique: true
  end

  create_table "active_storage_variant_records", force: :cascade do |t|
    t.integer "blob_id", null: false
    t.string "variation_digest", null: false
    t.index ["blob_id", "variation_digest"], name: "index_active_storage_variant_records_uniqueness", unique: true
  end

  create_table "addresses", force: :cascade do |t|
    t.string "addressable_type", null: false
    t.integer "addressable_id", null: false
    t.string "address_one"
    t.string "address_two"
    t.string "city"
    t.integer "region_id"
    t.string "region_name"
    t.integer "country_id"
    t.string "postal_code"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["addressable_type", "addressable_id"], name: "index_addresses_on_addressable"
  end

  create_table "ai_credits", force: :cascade do |t|
    t.integer "team_id"
    t.bigint "amount_micros", null: false
    t.bigint "used_micros", default: 0, null: false
    t.bigint "refunded_micros", default: 0, null: false
    t.bigint "taken_back_micros", default: 0, null: false
    t.string "reference", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["reference"], name: "index_ai_credits_on_reference", unique: true
    t.index ["team_id"], name: "index_ai_credits_on_team_id"
    t.check_constraint "amount_micros >= 0 AND used_micros >= 0 AND taken_back_micros >= 0 AND used_micros + taken_back_micros <= amount_micros"
  end

  create_table "ai_keys", force: :cascade do |t|
    t.integer "team_id", null: false
    t.text "api_key", null: false
    t.datetime "saved_at", null: false
    t.string "problem"
    t.datetime "problem_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_ai_keys_on_team_id", unique: true
  end

  create_table "ai_purchases", force: :cascade do |t|
    t.integer "team_id"
    t.integer "price_cents", null: false
    t.string "currency", null: false
    t.bigint "ai_micros", null: false
    t.string "checkout_session_id"
    t.string "payment_intent_id"
    t.datetime "paid_at"
    t.integer "refunded_cents", default: 0, null: false
    t.boolean "disputed", default: false, null: false
    t.datetime "check_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["check_at"], name: "index_ai_purchases_on_check_at"
    t.index ["checkout_session_id"], name: "index_ai_purchases_on_checkout_session_id", unique: true
    t.index ["payment_intent_id"], name: "index_ai_purchases_on_payment_intent_id", unique: true
    t.index ["team_id"], name: "index_ai_purchases_on_team_id"
    t.index ["team_id"], name: "index_ai_purchases_one_unpaid_per_team", unique: true, where: "paid_at IS NULL"
  end

  create_table "ai_spends", force: :cascade do |t|
    t.integer "team_id"
    t.bigint "usage_id", null: false
    t.string "request"
    t.date "month", null: false
    t.bigint "monthly_micros", default: 0, null: false
    t.bigint "bought_micros", default: 0, null: false
    t.bigint "over_micros", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["month"], name: "index_ai_spends_on_month"
    t.index ["team_id", "month"], name: "index_ai_spends_on_team_id_and_month"
    t.index ["usage_id"], name: "index_ai_spends_on_usage_id", unique: true
    t.check_constraint "monthly_micros >= 0 AND bought_micros >= 0 AND over_micros >= 0"
  end

  create_table "billing_external_subscriptions", force: :cascade do |t|
    t.integer "team_id", null: false
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_billing_external_subscriptions_on_team_id"
  end

  create_table "billing_stripe_subscriptions", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "stripe_subscription_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "checkout_session_ids", default: [], null: false
    t.index ["team_id"], name: "index_billing_stripe_subscriptions_on_team_id"
  end

  create_table "billing_subscriptions", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "provider_subscription_type", null: false
    t.integer "provider_subscription_id", null: false
    t.datetime "cycle_ends_at", precision: nil
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "status", default: "initiated"
    t.datetime "overdue_since"
    t.integer "overdue_notices", default: 0, null: false
    t.index ["provider_subscription_type", "provider_subscription_id"], name: "index_billing_subscriptions_on_provider_subscription"
    t.index ["team_id"], name: "index_billing_subscriptions_on_team_id"
  end

  create_table "billing_subscriptions_included_prices", force: :cascade do |t|
    t.integer "subscription_id", null: false
    t.string "price_id"
    t.integer "quantity"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["subscription_id"], name: "index_billing_subscriptions_included_prices_on_subscription_id"
  end

  create_table "brand_kits", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name"
    t.string "logo_url"
    t.string "logo_dark_url"
    t.integer "logo_width"
    t.string "logo_tone"
    t.json "look", default: {}, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_brand_kits_on_team_id", unique: true
  end

  create_table "brand_readings", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "website", null: false
    t.string "status", default: "waiting", null: false
    t.json "result"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_brand_readings_on_team_id"
  end

  create_table "campaigns", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "email_template_id"
    t.integer "segment_id"
    t.integer "sender_address_id"
    t.string "subject"
    t.string "preheader"
    t.text "body_mjml"
    t.text "body_html"
    t.string "status", default: "draft", null: false
    t.datetime "scheduled_for"
    t.datetime "sent_at"
    t.json "stats", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "body_markdown"
    t.boolean "plain_text_only", default: false, null: false
    t.boolean "all_subscribers_confirmed", default: false, null: false
    t.text "unscheduled_reason"
    t.json "body_blocks"
    t.datetime "resume_at"
    t.string "sending_job_id"
    t.string "sending_version"
    t.boolean "spread_over_days", default: false, null: false
    t.index ["email_template_id"], name: "index_campaigns_on_email_template_id"
    t.index ["segment_id"], name: "index_campaigns_on_segment_id"
    t.index ["sender_address_id"], name: "index_campaigns_on_sender_address_id"
    t.index ["team_id", "scheduled_for"], name: "index_campaigns_on_team_id_and_scheduled_for"
    t.index ["team_id", "status"], name: "index_campaigns_on_team_id_and_status"
    t.index ["team_id"], name: "index_campaigns_on_team_id"
  end

  create_table "chat_replies", force: :cascade do |t|
    t.integer "chat_id", null: false
    t.integer "user_id", null: false
    t.integer "team_id", null: false
    t.integer "message_id"
    t.string "run_token"
    t.integer "runs", default: 0, null: false
    t.boolean "stopped", default: false, null: false
    t.datetime "started_at"
    t.datetime "claimed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_id"], name: "index_chat_replies_on_chat_id", unique: true
    t.index ["message_id"], name: "index_chat_replies_on_message_id"
    t.index ["team_id"], name: "index_chat_replies_on_team_id"
    t.index ["user_id"], name: "index_chat_replies_on_user_id"
  end

  create_table "chats", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "user_id", null: false
    t.string "title"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "ruby_llm_model_id"
    t.boolean "cancelled", default: false, null: false
    t.string "claim_token"
    t.datetime "claimed_until"
    t.integer "campaign_id"
    t.index ["campaign_id"], name: "index_chats_on_campaign_id"
    t.index ["claimed_until"], name: "index_chats_on_claimed_until", where: "claim_token IS NOT NULL"
    t.index ["ruby_llm_model_id"], name: "index_chats_on_ruby_llm_model_id"
    t.index ["team_id", "user_id"], name: "index_chats_on_team_id_and_user_id"
    t.index ["team_id"], name: "index_chats_on_team_id"
    t.index ["user_id"], name: "index_chats_on_user_id"
  end

  create_table "click_events", force: :cascade do |t|
    t.integer "delivery_id", null: false
    t.text "url"
    t.datetime "clicked_at", null: false
    t.string "user_agent"
    t.string "ip_prefix"
    t.string "http_method"
    t.boolean "honeypot", default: false, null: false
    t.boolean "automated", default: false, null: false
    t.string "automated_reason"
    t.boolean "backfilled", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["delivery_id", "automated"], name: "index_click_events_on_delivery_id_and_automated"
    t.index ["delivery_id", "clicked_at"], name: "index_click_events_on_delivery_id_and_clicked_at"
    t.index ["delivery_id"], name: "index_click_events_on_delivery_id"
  end

  create_table "companies", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name", null: false
    t.string "external_id"
    t.string "intercom_id"
    t.json "custom_attributes", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id", "external_id"], name: "index_companies_on_team_id_and_external_id", unique: true, where: "external_id IS NOT NULL"
    t.index ["team_id", "intercom_id"], name: "index_companies_on_team_id_and_intercom_id", unique: true, where: "intercom_id IS NOT NULL"
    t.index ["team_id"], name: "index_companies_on_team_id"
  end

  create_table "deliveries", force: :cascade do |t|
    t.integer "campaign_id", null: false
    t.integer "subscriber_id", null: false
    t.string "ses_message_id"
    t.string "status", default: "sent", null: false
    t.datetime "sent_at"
    t.datetime "delivered_at"
    t.datetime "bounced_at"
    t.datetime "complained_at"
    t.datetime "opened_at"
    t.datetime "clicked_at"
    t.datetime "unsubscribed_at"
    t.integer "click_count", default: 0, null: false
    t.string "bounce_subtype"
    t.text "error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "last_clicked_url"
    t.string "bounce_type"
    t.integer "sequence_step_id"
    t.string "failure_kind"
    t.index ["campaign_id", "status"], name: "index_deliveries_on_campaign_id_and_status"
    t.index ["campaign_id", "subscriber_id"], name: "index_deliveries_one_per_broadcast_subscriber", unique: true, where: "sequence_step_id IS NULL"
    t.index ["campaign_id"], name: "index_deliveries_on_campaign_id"
    t.index ["sequence_step_id"], name: "index_deliveries_on_sequence_step_id"
    t.index ["ses_message_id"], name: "index_deliveries_on_ses_message_id", unique: true
    t.index ["subscriber_id"], name: "index_deliveries_on_subscriber_id"
  end

  create_table "email_images", force: :cascade do |t|
    t.integer "team_id"
    t.string "content_type"
    t.bigint "byte_size"
    t.string "original_filename"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "made_from"
    t.index ["team_id", "made_from"], name: "index_email_images_on_team_id_and_made_from", unique: true
    t.index ["team_id"], name: "index_email_images_on_team_id"
  end

  create_table "email_templates", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name", null: false
    t.text "mjml_body"
    t.text "rendered_html"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id", "name"], name: "index_email_templates_on_team_id_and_name"
    t.index ["team_id"], name: "index_email_templates_on_team_id"
  end

  create_table "events", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "subscriber_id", null: false
    t.string "name", null: false
    t.datetime "occurred_at", null: false
    t.json "properties", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["subscriber_id", "name"], name: "index_events_on_subscriber_id_and_name"
    t.index ["subscriber_id"], name: "index_events_on_subscriber_id"
    t.index ["team_id", "name"], name: "index_events_on_team_id_and_name"
    t.index ["team_id", "occurred_at"], name: "index_events_on_team_id_and_occurred_at"
    t.index ["team_id"], name: "index_events_on_team_id"
  end

  create_table "integrations_stripe_installations", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "oauth_stripe_account_id", null: false
    t.string "name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["oauth_stripe_account_id"], name: "index_stripe_installations_on_stripe_account_id"
    t.index ["team_id"], name: "index_integrations_stripe_installations_on_team_id"
  end

  create_table "invitations", force: :cascade do |t|
    t.string "email"
    t.string "uuid"
    t.integer "from_membership_id"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.integer "team_id"
    t.integer "invitation_list_id"
    t.index ["invitation_list_id"], name: "index_invitations_on_invitation_list_id"
    t.index ["team_id"], name: "index_invitations_on_team_id"
  end

  create_table "job_watches", force: :cascade do |t|
    t.datetime "reported_at"
    t.string "problem"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "link_hosts", force: :cascade do |t|
    t.string "host", null: false
    t.integer "team_id"
    t.string "customer_domain"
    t.datetime "created_at", null: false
    t.boolean "duplicate", default: false, null: false
    t.index ["host"], name: "index_link_hosts_on_host"
    t.index ["host"], name: "index_link_hosts_on_owned_host", unique: true, where: "NOT duplicate"
    t.index ["team_id", "customer_domain"], name: "index_link_hosts_on_team_id_and_customer_domain", unique: true, where: "customer_domain IS NOT NULL"
    t.index ["team_id", "host"], name: "index_link_hosts_on_team_id_and_host", unique: true
  end

  create_table "mailkick_subscriptions", force: :cascade do |t|
    t.string "subscriber_type"
    t.integer "subscriber_id"
    t.string "list"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["subscriber_type", "subscriber_id", "list"], name: "index_mailkick_subscriptions_on_subscriber_and_list", unique: true
  end

  create_table "memberships", force: :cascade do |t|
    t.integer "user_id"
    t.integer "team_id"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.integer "invitation_id"
    t.string "user_first_name"
    t.string "user_last_name"
    t.string "user_profile_photo_id"
    t.string "user_email"
    t.integer "added_by_id"
    t.integer "platform_agent_of_id"
    t.json "role_ids", default: []
    t.boolean "platform_agent", default: false
    t.index ["added_by_id"], name: "index_memberships_on_added_by_id"
    t.index ["invitation_id"], name: "index_memberships_on_invitation_id"
    t.index ["platform_agent_of_id"], name: "index_memberships_on_platform_agent_of_id"
    t.index ["team_id"], name: "index_memberships_on_team_id"
    t.index ["user_id"], name: "index_memberships_on_user_id"
  end

  create_table "messages", force: :cascade do |t|
    t.string "role", null: false
    t.text "content"
    t.text "thinking_text"
    t.text "thinking_signature"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "chat_id", null: false
    t.boolean "cache_until_here", default: false, null: false
    t.string "finish_reason"
    t.json "citations"
    t.json "server_tool_calls"
    t.json "raw_content"
    t.json "raw_reasoning"
    t.string "cache_ttl"
    t.string "phase"
    t.text "continuation"
    t.index ["chat_id"], name: "index_messages_on_chat_id"
  end

  create_table "oauth_access_grants", force: :cascade do |t|
    t.integer "resource_owner_id", null: false
    t.integer "application_id", null: false
    t.string "token", null: false
    t.integer "expires_in", null: false
    t.text "redirect_uri", null: false
    t.datetime "created_at", precision: nil, null: false
    t.datetime "revoked_at", precision: nil
    t.string "scopes", default: "", null: false
    t.string "code_challenge"
    t.string "code_challenge_method"
    t.index ["application_id"], name: "index_oauth_access_grants_on_application_id"
    t.index ["resource_owner_id"], name: "index_oauth_access_grants_on_resource_owner_id"
    t.index ["token"], name: "index_oauth_access_grants_on_token", unique: true
  end

  create_table "oauth_access_tokens", force: :cascade do |t|
    t.integer "resource_owner_id"
    t.integer "application_id", null: false
    t.string "token", null: false
    t.string "refresh_token"
    t.integer "expires_in"
    t.datetime "revoked_at", precision: nil
    t.datetime "created_at", precision: nil, null: false
    t.string "scopes"
    t.string "previous_refresh_token", default: "", null: false
    t.string "description"
    t.datetime "last_used_at"
    t.boolean "provisioned", default: false
    t.string "connection_id"
    t.index ["application_id"], name: "index_oauth_access_tokens_on_application_id"
    t.index ["connection_id"], name: "index_oauth_access_tokens_on_connection_id"
    t.index ["refresh_token"], name: "index_oauth_access_tokens_on_refresh_token", unique: true
    t.index ["resource_owner_id"], name: "index_oauth_access_tokens_on_resource_owner_id"
    t.index ["token"], name: "index_oauth_access_tokens_on_token", unique: true
  end

  create_table "oauth_applications", force: :cascade do |t|
    t.string "name", null: false
    t.string "uid", null: false
    t.string "secret", null: false
    t.text "redirect_uri"
    t.string "scopes", default: "", null: false
    t.boolean "confidential", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "team_id"
    t.index ["team_id"], name: "index_oauth_applications_on_team_id"
    t.index ["uid"], name: "index_oauth_applications_on_uid", unique: true
  end

  create_table "oauth_stripe_accounts", force: :cascade do |t|
    t.string "uid"
    t.json "data"
    t.integer "user_id"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.index ["uid"], name: "index_oauth_stripe_accounts_on_uid", unique: true
    t.index ["user_id"], name: "index_oauth_stripe_accounts_on_user_id"
  end

  create_table "open_events", force: :cascade do |t|
    t.integer "delivery_id", null: false
    t.datetime "opened_at", null: false
    t.string "user_agent"
    t.string "ip_prefix"
    t.string "http_method"
    t.boolean "automated", default: false, null: false
    t.string "automated_reason"
    t.boolean "backfilled", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["delivery_id", "automated"], name: "index_open_events_on_delivery_id_and_automated"
    t.index ["delivery_id"], name: "index_open_events_on_delivery_id"
  end

  create_table "ruby_llm_batches", force: :cascade do |t|
    t.string "provider_batch_id", null: false
    t.string "provider", null: false
    t.string "status", null: false
    t.string "raw_status"
    t.boolean "completed", default: false, null: false
    t.string "chat_type"
    t.string "batch_protocol"
    t.json "chat_ids", default: []
    t.json "request_counts"
    t.json "reported_cost"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["provider", "provider_batch_id"], name: "index_ruby_llm_batches_on_provider_and_provider_batch_id", unique: true
    t.index ["status"], name: "index_ruby_llm_batches_on_status"
  end

  create_table "ruby_llm_chat_files", force: :cascade do |t|
    t.string "chat_type", null: false
    t.bigint "chat_id", null: false
    t.string "owner_type"
    t.bigint "owner_id"
    t.string "path", null: false
    t.string "content_type"
    t.bigint "byte_size"
    t.string "digest"
    t.text "text"
    t.string "read_digest"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_type", "chat_id", "path"], name: "index_ruby_llm_chat_files_on_chat_type_and_chat_id_and_path"
    t.index ["owner_type", "owner_id"], name: "index_ruby_llm_chat_files_on_owner_type_and_owner_id"
  end

  create_table "ruby_llm_mcp_credentials", force: :cascade do |t|
    t.string "owner_type"
    t.bigint "owner_id"
    t.string "key", null: false
    t.text "data"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_ruby_llm_mcp_credentials_on_key", unique: true
    t.index ["owner_type", "owner_id"], name: "index_ruby_llm_mcp_credentials_on_owner"
  end

  create_table "ruby_llm_models", force: :cascade do |t|
    t.string "model_id", null: false
    t.string "name", null: false
    t.string "provider", null: false
    t.string "family"
    t.datetime "model_created_at"
    t.integer "context_window"
    t.integer "max_output_tokens"
    t.date "knowledge_cutoff"
    t.json "modalities", default: {}
    t.json "capabilities", default: []
    t.json "pricing", default: {}
    t.json "metadata", default: {}
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "unlisted_at"
    t.index ["family"], name: "index_ruby_llm_models_on_family"
    t.index ["provider", "model_id"], name: "index_ruby_llm_models_on_provider_and_model_id", unique: true
    t.index ["provider"], name: "index_ruby_llm_models_on_provider"
  end

  create_table "ruby_llm_provider_files", force: :cascade do |t|
    t.string "blob_key", null: false
    t.string "provider", null: false
    t.string "account", null: false
    t.text "file_id", null: false
    t.datetime "expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["blob_key", "provider", "account"], name: "index_ruby_llm_provider_files_uniqueness", unique: true
  end

  create_table "ruby_llm_queued_messages", force: :cascade do |t|
    t.string "chat_type", null: false
    t.bigint "chat_id", null: false
    t.string "sender_type"
    t.bigint "sender_id"
    t.text "content"
    t.boolean "steer", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_type", "chat_id"], name: "index_ruby_llm_queued_messages_on_chat_type_and_chat_id"
    t.index ["sender_type", "sender_id"], name: "index_ruby_llm_queued_messages_on_sender_type_and_sender_id"
  end

  create_table "ruby_llm_tool_calls", force: :cascade do |t|
    t.string "tool_call_id", null: false
    t.string "name", null: false
    t.text "thought_signature"
    t.json "arguments", default: {}
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "message_id", null: false
    t.string "message_type", null: false
    t.string "result_type"
    t.integer "result_id"
    t.string "approval"
    t.boolean "remote", default: false, null: false
    t.json "mcp_state"
    t.json "mcp_result"
    t.string "provider_call_id"
    t.string "namespace"
    t.datetime "claimed_until"
    t.index ["message_type", "message_id"], name: "index_ruby_llm_tool_calls_on_message_type_and_message_id"
    t.index ["name"], name: "index_ruby_llm_tool_calls_on_name"
    t.index ["result_type", "result_id"], name: "index_ruby_llm_tool_calls_on_result_type_and_result_id"
    t.index ["tool_call_id"], name: "index_ruby_llm_tool_calls_on_tool_call_id", unique: true
  end

  create_table "ruby_llm_usages", force: :cascade do |t|
    t.string "chat_type"
    t.integer "chat_id"
    t.string "message_type"
    t.integer "message_id"
    t.string "operation", null: false
    t.string "provider", null: false
    t.string "model", null: false
    t.string "status", null: false
    t.integer "input_tokens"
    t.integer "output_tokens"
    t.integer "cache_read_tokens"
    t.integer "cache_write_tokens"
    t.integer "thinking_tokens"
    t.decimal "input_cost", precision: 16, scale: 10
    t.decimal "output_cost", precision: 16, scale: 10
    t.decimal "cache_read_cost", precision: 16, scale: 10
    t.decimal "cache_write_cost", precision: 16, scale: 10
    t.decimal "thinking_cost", precision: 16, scale: 10
    t.decimal "total_cost", precision: 16, scale: 10
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "server_tool_use"
    t.string "owner_type"
    t.bigint "owner_id"
    t.string "workflow_id"
    t.string "workflow_name"
    t.string "workflow_step_id"
    t.string "workflow_step_name"
    t.integer "characters"
    t.decimal "audio_seconds", precision: 16, scale: 6
    t.integer "search_units"
    t.decimal "characters_cost", precision: 16, scale: 10
    t.decimal "audio_seconds_cost", precision: 16, scale: 10
    t.decimal "search_units_cost", precision: 16, scale: 10
    t.index ["chat_type", "chat_id"], name: "index_ruby_llm_usages_on_chat_type_and_chat_id"
    t.index ["message_type", "message_id"], name: "index_ruby_llm_usages_on_message_type_and_message_id"
    t.index ["owner_type", "owner_id"], name: "index_ruby_llm_usages_on_owner"
    t.index ["status"], name: "index_ruby_llm_usages_on_status"
    t.index ["workflow_id"], name: "index_ruby_llm_usages_on_workflow_id"
    t.check_constraint "operation IN ('chat', 'embedding', 'moderation', 'image', 'speech', 'transcription', 'ocr', 'rerank', 'judgment', 'video', 'research', 'code_execution')"
    t.check_constraint "status IN ('pending', 'succeeded', 'failed', 'cancelled')"
  end

  create_table "scaffolding_absolutely_abstract_creative_concepts", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name"
    t.text "description"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id"], name: "index_absolutely_abstract_creative_concepts_on_team_id"
  end

  create_table "scaffolding_completely_concrete_tangible_things", force: :cascade do |t|
    t.integer "absolutely_abstract_creative_concept_id", null: false
    t.string "text_field_value"
    t.string "button_value"
    t.string "cloudinary_image_value"
    t.date "date_field_value"
    t.string "email_field_value"
    t.string "password_field_value"
    t.string "phone_field_value"
    t.string "super_select_value"
    t.text "text_area_value"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "sort_order"
    t.datetime "date_and_time_field_value", precision: nil
    t.json "multiple_button_values", default: []
    t.json "multiple_super_select_values", default: []
    t.string "color_picker_value"
    t.boolean "boolean_button_value"
    t.string "option_value"
    t.json "multiple_option_values", default: []
    t.boolean "boolean_checkbox_value"
    t.index ["absolutely_abstract_creative_concept_id"], name: "index_tangible_things_on_creative_concept_id"
  end

  create_table "scaffolding_completely_concrete_tangible_things_assignments", force: :cascade do |t|
    t.integer "tangible_thing_id"
    t.integer "membership_id"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.index ["membership_id"], name: "index_tangible_things_assignments_on_membership_id"
    t.index ["tangible_thing_id"], name: "index_tangible_things_assignments_on_tangible_thing_id"
  end

  create_table "segments", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name", null: false
    t.json "definition", default: {}, null: false
    t.text "natural_language_source"
    t.integer "computed_count"
    t.datetime "last_computed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id", "name"], name: "index_segments_on_team_id_and_name"
    t.index ["team_id"], name: "index_segments_on_team_id"
  end

  create_table "sender_addresses", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "email"
    t.string "name"
    t.boolean "verified", default: false
    t.string "ses_status"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "reply_to"
    t.index ["team_id"], name: "index_sender_addresses_on_team_id"
  end

  create_table "sequence_enrollments", force: :cascade do |t|
    t.integer "sequence_id", null: false
    t.integer "subscriber_id", null: false
    t.integer "current_step", default: 0, null: false
    t.datetime "next_send_at"
    t.string "state", default: "active", null: false
    t.string "exit_reason"
    t.integer "attempts", default: 0, null: false
    t.datetime "enrolled_at", null: false
    t.datetime "completed_at"
    t.datetime "exited_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "pending_action_step"
    t.datetime "pending_action_since"
    t.index ["sequence_id", "subscriber_id"], name: "index_sequence_enrollments_one_active", unique: true, where: "state = 'active'"
    t.index ["sequence_id"], name: "index_sequence_enrollments_on_sequence_id"
    t.index ["state", "next_send_at"], name: "index_sequence_enrollments_on_state_and_next_send_at"
    t.index ["subscriber_id"], name: "index_sequence_enrollments_on_subscriber_id"
  end

  create_table "sequence_steps", force: :cascade do |t|
    t.integer "sequence_id", null: false
    t.integer "position", default: 0, null: false
    t.integer "delay_minutes", default: 0, null: false
    t.string "subject"
    t.string "preheader"
    t.text "body_markdown"
    t.integer "email_template_id"
    t.integer "skip_segment_id"
    t.integer "campaign_id"
    t.integer "skipped_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "action_trigger"
    t.string "action_tag"
    t.boolean "action_exit", default: false, null: false
    t.string "sent_tag"
    t.text "sending_blocked_reason"
    t.index ["campaign_id"], name: "index_sequence_steps_on_campaign_id"
    t.index ["email_template_id"], name: "index_sequence_steps_on_email_template_id"
    t.index ["sequence_id", "position"], name: "index_sequence_steps_on_sequence_id_and_position"
    t.index ["sequence_id"], name: "index_sequence_steps_on_sequence_id"
    t.index ["skip_segment_id"], name: "index_sequence_steps_on_skip_segment_id"
  end

  create_table "sequences", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name", null: false
    t.string "status", default: "draft", null: false
    t.string "trigger_type", default: "event", null: false
    t.string "trigger_event_name"
    t.integer "trigger_segment_id"
    t.integer "exit_segment_id"
    t.integer "reentry_days"
    t.integer "sender_address_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "goal_segment_id"
    t.string "goal_event_name"
    t.json "excluded_sequence_ids", default: [], null: false
    t.integer "finish_after_minutes", default: 0, null: false
    t.string "completed_tag"
    t.boolean "transactional", default: false, null: false
    t.index ["exit_segment_id"], name: "index_sequences_on_exit_segment_id"
    t.index ["goal_segment_id"], name: "index_sequences_on_goal_segment_id"
    t.index ["sender_address_id"], name: "index_sequences_on_sender_address_id"
    t.index ["team_id", "status", "trigger_type"], name: "index_sequences_on_team_id_and_status_and_trigger_type"
    t.index ["team_id"], name: "index_sequences_on_team_id"
    t.index ["trigger_segment_id"], name: "index_sequences_on_trigger_segment_id"
  end

  create_table "ses_paces", force: :cascade do |t|
    t.string "account_key", null: false
    t.float "max_per_second"
    t.float "next_slot_at", default: 0.0, null: false
    t.float "slowed_to"
    t.float "slowed_at"
    t.integer "unanswered_in_a_row", default: 0, null: false
    t.datetime "held_until"
    t.string "hold_reason"
    t.datetime "checked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_key"], name: "index_ses_paces_on_account_key", unique: true
  end

  create_table "signup_form_days", force: :cascade do |t|
    t.integer "signup_form_id", null: false
    t.date "day", null: false
    t.integer "views", default: 0, null: false
    t.index ["signup_form_id", "day"], name: "index_signup_form_days_on_signup_form_id_and_day", unique: true
  end

  create_table "signup_forms", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "name", null: false
    t.string "slug"
    t.string "status", default: "draft", null: false
    t.string "closed_reason"
    t.datetime "published_at"
    t.string "headline", null: false
    t.text "intro"
    t.string "button_label", null: false
    t.text "consent_line", null: false
    t.boolean "ask_first_name", default: true, null: false
    t.json "extra_fields", default: [], null: false
    t.json "tags", default: [], null: false
    t.boolean "confirmation_required", default: true, null: false
    t.string "confirmation_subject", null: false
    t.text "confirmation_message", null: false
    t.string "confirmation_button", null: false
    t.string "thanks_heading", null: false
    t.text "thanks_message"
    t.string "redirect_url"
    t.integer "sender_address_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "not_sending_told_at"
    t.datetime "refusals_told_at"
    t.string "public_name"
    t.boolean "first_name_required", default: false, null: false
    t.integer "sequence_id"
    t.index ["sender_address_id"], name: "index_signup_forms_on_sender_address_id"
    t.index ["sequence_id"], name: "index_signup_forms_on_sequence_id"
    t.index ["slug"], name: "index_signup_forms_on_slug", unique: true
    t.index ["team_id"], name: "index_signup_forms_on_team_id"
  end

  create_table "signups", force: :cascade do |t|
    t.integer "team_id", null: false
    t.integer "signup_form_id", null: false
    t.integer "subscriber_id"
    t.string "email", null: false
    t.string "mailbox_digest", null: false
    t.string "first_name"
    t.json "fields", default: {}, null: false
    t.string "state", default: "received", null: false
    t.string "block_reason"
    t.json "wording", default: {}, null: false
    t.string "source_host"
    t.string "ip"
    t.string "user_agent"
    t.datetime "next_try_at"
    t.datetime "confirmation_sent_at"
    t.datetime "confirmation_bounced_at"
    t.string "ses_message_id"
    t.datetime "confirmed_at"
    t.string "confirmed_ip"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "complained_at"
    t.datetime "checked_at"
    t.string "domain_digest"
    t.index ["created_at"], name: "index_signups_on_created_at"
    t.index ["domain_digest", "created_at"], name: "index_signups_on_domain_digest_and_created_at", where: "state = 'added'"
    t.index ["mailbox_digest", "confirmation_sent_at"], name: "index_signups_on_mailbox_digest_and_confirmation_sent_at"
    t.index ["next_try_at"], name: "index_signups_on_next_try_at", where: "next_try_at IS NOT NULL"
    t.index ["ses_message_id"], name: "index_signups_on_ses_message_id"
    t.index ["signup_form_id", "confirmation_sent_at"], name: "index_signups_on_signup_form_id_and_confirmation_sent_at"
    t.index ["signup_form_id", "created_at"], name: "index_signups_on_signup_form_id_and_created_at"
    t.index ["subscriber_id"], name: "index_signups_on_subscriber_id"
    t.index ["team_id", "created_at"], name: "index_signups_on_team_id_and_created_at"
    t.index ["team_id", "email"], name: "index_signups_on_team_id_and_email"
  end

  create_table "subscribers", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "external_id"
    t.string "email", null: false
    t.string "name"
    t.json "custom_attributes", default: {}, null: false
    t.boolean "subscribed", default: true, null: false
    t.datetime "unsubscribed_at"
    t.datetime "complained_at"
    t.datetime "bounced_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "company_id"
    t.datetime "last_contacted_at"
    t.integer "times_contacted", default: 0, null: false
    t.string "email_domain"
    t.json "tags", default: [], null: false
    t.datetime "last_marketing_sent_at"
    t.bigint "last_marketing_campaign_id"
    t.index ["company_id"], name: "index_subscribers_on_company_id"
    t.index ["last_contacted_at"], name: "index_subscribers_on_last_contacted_at"
    t.index ["team_id", "email"], name: "index_subscribers_on_team_id_and_email"
    t.index ["team_id", "email_domain"], name: "index_subscribers_on_team_id_and_email_domain"
    t.index ["team_id", "external_id"], name: "index_subscribers_on_team_id_and_external_id", unique: true, where: "external_id IS NOT NULL"
    t.index ["team_id", "subscribed"], name: "index_subscribers_on_team_id_and_subscribed"
    t.index ["team_id"], name: "index_subscribers_on_team_id"
  end

  create_table "subscribers_imports", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "status", default: "pending", null: false
    t.integer "total_rows"
    t.integer "processed", default: 0, null: false
    t.integer "created_count", default: 0, null: false
    t.integer "updated_count", default: 0, null: false
    t.integer "error_count", default: 0, null: false
    t.json "errors_log", default: [], null: false
    t.text "notes"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "not_subscribed_count", default: 0, null: false
    t.json "unknown_statuses", default: {}, null: false
    t.index ["team_id", "created_at"], name: "index_subscribers_imports_on_team_id_and_created_at"
    t.index ["team_id"], name: "index_subscribers_imports_on_team_id"
  end

  create_table "suppressions", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "email", null: false
    t.string "reason", null: false
    t.string "source"
    t.text "note"
    t.datetime "suppressed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["suppressed_at"], name: "index_suppressions_on_suppressed_at"
    t.index ["team_id", "email"], name: "index_suppressions_on_team_id_and_email", unique: true
    t.index ["team_id"], name: "index_suppressions_on_team_id"
  end

  create_table "team_ses_configurations", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "encrypted_access_key_id"
    t.string "encrypted_secret_access_key"
    t.string "region", default: "us-east-1", null: false
    t.string "sns_bounce_topic_arn"
    t.string "sns_complaint_topic_arn"
    t.string "status", default: "unconfigured", null: false
    t.integer "quota_max_send_24h"
    t.integer "quota_sent_last_24h"
    t.boolean "sandbox", default: true, null: false
    t.datetime "last_verified_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "configuration_set_name", default: "lewsnetter-default"
    t.string "unsubscribe_host"
    t.datetime "last_test_sent_at"
    t.text "physical_postal_address"
    t.string "sns_delivery_topic_arn"
    t.string "aws_account_id"
    t.datetime "quota_checked_at"
    t.string "pending_unsubscribe_host"
    t.datetime "configuration_set_checked_at"
    t.index ["sns_bounce_topic_arn"], name: "index_team_ses_configurations_on_sns_bounce_topic_arn", where: "sns_bounce_topic_arn IS NOT NULL"
    t.index ["sns_complaint_topic_arn"], name: "index_team_ses_configurations_on_sns_complaint_topic_arn", where: "sns_complaint_topic_arn IS NOT NULL"
    t.index ["sns_delivery_topic_arn"], name: "index_team_ses_configurations_on_sns_delivery_topic_arn", where: "sns_delivery_topic_arn IS NOT NULL"
    t.index ["team_id"], name: "index_team_ses_configurations_on_team_id", unique: true
  end

  create_table "team_ses_domains", force: :cascade do |t|
    t.integer "team_id", null: false
    t.string "domain", null: false
    t.string "status", default: "unverified", null: false
    t.string "verification_status"
    t.string "dkim_status"
    t.text "dkim_tokens"
    t.datetime "last_checked_at"
    t.datetime "last_verification_requested_at"
    t.datetime "verified_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["team_id", "domain"], name: "index_team_ses_domains_on_team_id_and_domain", unique: true
    t.index ["team_id"], name: "index_team_ses_domains_on_team_id"
  end

  create_table "teams", force: :cascade do |t|
    t.string "name"
    t.string "slug"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.boolean "being_destroyed"
    t.string "time_zone"
    t.string "locale"
    t.string "stripe_customer_id"
    t.boolean "sequences_enabled", default: false, null: false
    t.integer "marketing_send_gap_hours"
    t.boolean "send_window_enabled", default: false, null: false
    t.json "send_window_days", default: [1, 2, 3, 4, 5], null: false
    t.integer "send_window_start_hour", default: 8, null: false
    t.integer "send_window_end_hour", default: 18, null: false
    t.string "send_window_time_zone"
    t.datetime "deletion_requested_at"
    t.string "deletion_error"
    t.boolean "signup_forms_enabled", default: true, null: false
    t.integer "signups_per_form_hour"
    t.integer "signups_per_day"
    t.datetime "signup_limit_told_at"
    t.boolean "email_builder_enabled", default: false, null: false
    t.decimal "ai_monthly_limit", precision: 10, scale: 2
  end

  create_table "users", force: :cascade do |t|
    t.string "email", default: "", null: false
    t.string "encrypted_password", default: "", null: false
    t.string "reset_password_token"
    t.datetime "reset_password_sent_at", precision: nil
    t.datetime "remember_created_at", precision: nil
    t.integer "sign_in_count", default: 0, null: false
    t.datetime "current_sign_in_at", precision: nil
    t.datetime "last_sign_in_at", precision: nil
    t.string "current_sign_in_ip"
    t.string "last_sign_in_ip"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.integer "current_team_id"
    t.string "first_name"
    t.string "last_name"
    t.string "time_zone"
    t.datetime "last_seen_at", precision: nil
    t.string "profile_photo_id"
    t.json "ability_cache"
    t.datetime "last_notification_email_sent_at", precision: nil
    t.boolean "former_user", default: false, null: false
    t.string "encrypted_otp_secret"
    t.string "encrypted_otp_secret_iv"
    t.string "encrypted_otp_secret_salt"
    t.integer "consumed_timestep"
    t.boolean "otp_required_for_login"
    t.json "otp_backup_codes"
    t.string "locale"
    t.integer "platform_agent_of_id"
    t.string "otp_secret"
    t.integer "failed_attempts", default: 0, null: false
    t.string "unlock_token"
    t.datetime "locked_at"
    t.datetime "email_verified_at"
    t.index ["email"], name: "index_users_on_email", unique: true
    t.index ["platform_agent_of_id"], name: "index_users_on_platform_agent_of_id"
    t.index ["reset_password_token"], name: "index_users_on_reset_password_token", unique: true
    t.index ["unlock_token"], name: "index_users_on_unlock_token", unique: true
  end

  create_table "versions", force: :cascade do |t|
    t.string "whodunnit"
    t.datetime "created_at"
    t.bigint "item_id", null: false
    t.string "item_type", null: false
    t.string "event", null: false
    t.text "object", limit: 1073741823
    t.text "object_changes", limit: 1073741823
    t.index ["item_type", "item_id"], name: "index_versions_on_item_type_and_item_id"
  end

  create_table "webhooks_incoming_bullet_train_webhooks", force: :cascade do |t|
    t.json "data"
    t.datetime "processed_at", precision: nil
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.datetime "verified_at", precision: nil
  end

  create_table "webhooks_incoming_oauth_stripe_account_webhooks", force: :cascade do |t|
    t.json "data"
    t.datetime "processed_at", precision: nil
    t.datetime "verified_at", precision: nil
    t.integer "oauth_stripe_account_id"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.index ["oauth_stripe_account_id"], name: "index_stripe_webhooks_on_stripe_account_id"
  end

  create_table "webhooks_incoming_stripe_webhooks", force: :cascade do |t|
    t.json "data"
    t.datetime "processed_at", precision: nil
    t.datetime "verified_at", precision: nil
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
  end

  create_table "webhooks_outgoing_deliveries", force: :cascade do |t|
    t.integer "endpoint_id"
    t.integer "event_id"
    t.text "endpoint_url"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.datetime "delivered_at", precision: nil
    t.index ["endpoint_id", "event_id"], name: "index_webhooks_outgoing_deliveries_on_endpoint_id_and_event_id"
  end

  create_table "webhooks_outgoing_delivery_attempts", force: :cascade do |t|
    t.integer "delivery_id"
    t.integer "response_code"
    t.text "response_body"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.text "response_message"
    t.text "error_message"
    t.integer "attempt_number"
    t.index ["delivery_id"], name: "index_webhooks_outgoing_delivery_attempts_on_delivery_id"
  end

  create_table "webhooks_outgoing_endpoints", force: :cascade do |t|
    t.integer "team_id"
    t.text "url"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.string "name"
    t.json "event_type_ids", default: []
    t.integer "scaffolding_absolutely_abstract_creative_concept_id"
    t.integer "api_version", null: false
    t.datetime "deactivation_limit_reached_at"
    t.datetime "deactivated_at"
    t.integer "consecutive_failed_deliveries", default: 0, null: false
    t.string "webhook_secret", null: false
    t.index ["scaffolding_absolutely_abstract_creative_concept_id"], name: "index_endpoints_on_abstract_creative_concept_id"
    t.index ["team_id", "deactivated_at"], name: "idx_on_team_id_deactivated_at_d8a33babf2"
    t.index ["team_id"], name: "index_webhooks_outgoing_endpoints_on_team_id"
  end

  create_table "webhooks_outgoing_events", force: :cascade do |t|
    t.integer "subject_id"
    t.string "subject_type"
    t.json "data"
    t.datetime "created_at", precision: nil, null: false
    t.datetime "updated_at", precision: nil, null: false
    t.integer "team_id"
    t.string "uuid"
    t.json "payload"
    t.string "event_type_id"
    t.integer "api_version", null: false
    t.index ["team_id"], name: "index_webhooks_outgoing_events_on_team_id"
  end

  add_foreign_key "account_onboarding_invitation_lists", "teams"
  add_foreign_key "active_storage_attachments", "active_storage_blobs", column: "blob_id"
  add_foreign_key "active_storage_variant_records", "active_storage_blobs", column: "blob_id"
  add_foreign_key "ai_credits", "teams", on_delete: :nullify
  add_foreign_key "ai_keys", "teams", on_delete: :cascade
  add_foreign_key "ai_purchases", "teams", on_delete: :nullify
  add_foreign_key "ai_spends", "teams", on_delete: :nullify
  add_foreign_key "billing_external_subscriptions", "teams"
  add_foreign_key "billing_stripe_subscriptions", "teams"
  add_foreign_key "billing_subscriptions", "teams"
  add_foreign_key "billing_subscriptions_included_prices", "billing_subscriptions", column: "subscription_id"
  add_foreign_key "brand_kits", "teams"
  add_foreign_key "brand_readings", "teams"
  add_foreign_key "campaigns", "email_templates"
  add_foreign_key "campaigns", "segments"
  add_foreign_key "campaigns", "sender_addresses"
  add_foreign_key "campaigns", "teams"
  add_foreign_key "chat_replies", "chats", on_delete: :cascade
  add_foreign_key "chat_replies", "messages", on_delete: :cascade
  add_foreign_key "chat_replies", "teams", on_delete: :cascade
  add_foreign_key "chat_replies", "users", on_delete: :cascade
  add_foreign_key "chats", "ruby_llm_models"
  add_foreign_key "chats", "teams"
  add_foreign_key "chats", "users"
  add_foreign_key "click_events", "deliveries"
  add_foreign_key "companies", "teams"
  add_foreign_key "deliveries", "campaigns"
  add_foreign_key "deliveries", "sequence_steps", on_delete: :nullify
  add_foreign_key "deliveries", "subscribers"
  add_foreign_key "email_images", "teams", on_delete: :nullify
  add_foreign_key "email_templates", "teams"
  add_foreign_key "events", "subscribers"
  add_foreign_key "events", "teams"
  add_foreign_key "integrations_stripe_installations", "oauth_stripe_accounts"
  add_foreign_key "integrations_stripe_installations", "teams"
  add_foreign_key "invitations", "account_onboarding_invitation_lists", column: "invitation_list_id"
  add_foreign_key "invitations", "teams"
  add_foreign_key "link_hosts", "teams", on_delete: :nullify
  add_foreign_key "memberships", "invitations"
  add_foreign_key "memberships", "memberships", column: "added_by_id"
  add_foreign_key "memberships", "oauth_applications", column: "platform_agent_of_id"
  add_foreign_key "memberships", "teams"
  add_foreign_key "memberships", "users"
  add_foreign_key "messages", "chats"
  add_foreign_key "oauth_access_grants", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_access_tokens", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_applications", "teams"
  add_foreign_key "oauth_stripe_accounts", "users"
  add_foreign_key "open_events", "deliveries"
  add_foreign_key "scaffolding_absolutely_abstract_creative_concepts", "teams"
  add_foreign_key "scaffolding_completely_concrete_tangible_things", "scaffolding_absolutely_abstract_creative_concepts", column: "absolutely_abstract_creative_concept_id"
  add_foreign_key "scaffolding_completely_concrete_tangible_things_assignments", "memberships"
  add_foreign_key "scaffolding_completely_concrete_tangible_things_assignments", "scaffolding_completely_concrete_tangible_things", column: "tangible_thing_id"
  add_foreign_key "segments", "teams"
  add_foreign_key "sender_addresses", "teams"
  add_foreign_key "sequence_enrollments", "sequences"
  add_foreign_key "sequence_enrollments", "subscribers"
  add_foreign_key "sequence_steps", "campaigns", on_delete: :nullify
  add_foreign_key "sequence_steps", "email_templates", on_delete: :nullify
  add_foreign_key "sequence_steps", "segments", column: "skip_segment_id", on_delete: :nullify
  add_foreign_key "sequence_steps", "sequences"
  add_foreign_key "sequences", "segments", column: "exit_segment_id", on_delete: :nullify
  add_foreign_key "sequences", "segments", column: "goal_segment_id", on_delete: :nullify
  add_foreign_key "sequences", "segments", column: "trigger_segment_id", on_delete: :nullify
  add_foreign_key "sequences", "sender_addresses", on_delete: :nullify
  add_foreign_key "sequences", "teams"
  add_foreign_key "signup_form_days", "signup_forms", on_delete: :cascade
  add_foreign_key "signup_forms", "sender_addresses", on_delete: :nullify
  add_foreign_key "signup_forms", "sequences", on_delete: :nullify
  add_foreign_key "signup_forms", "teams"
  add_foreign_key "signups", "signup_forms", on_delete: :cascade
  add_foreign_key "signups", "subscribers", on_delete: :cascade
  add_foreign_key "signups", "teams", on_delete: :cascade
  add_foreign_key "subscribers", "companies"
  add_foreign_key "subscribers", "teams"
  add_foreign_key "subscribers_imports", "teams"
  add_foreign_key "suppressions", "teams"
  add_foreign_key "team_ses_configurations", "teams"
  add_foreign_key "team_ses_domains", "teams"
  add_foreign_key "users", "oauth_applications", column: "platform_agent_of_id"
  add_foreign_key "webhooks_outgoing_endpoints", "scaffolding_absolutely_abstract_creative_concepts"
  add_foreign_key "webhooks_outgoing_endpoints", "teams"
  add_foreign_key "webhooks_outgoing_events", "teams"
end
