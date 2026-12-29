# Sign-up forms: people add themselves to a team's list. `signups` holds each
# try until its confirmation email is answered, apart from `subscribers`, so no
# campaign, segment or sequence can reach somebody who hasn't confirmed.
class CreateSignupForms < ActiveRecord::Migration[8.1]
  def change
    add_column :teams, :signup_forms_enabled, :boolean, default: false, null: false
    # Null means the usual limit (Signup::PER_FORM_HOUR, Signup::PER_TEAM_DAY).
    add_column :teams, :signups_per_form_hour, :integer
    add_column :teams, :signups_per_day, :integer
    add_column :teams, :signup_limit_told_at, :datetime

    create_table :signup_forms do |t|
      t.references :team, null: false, foreign_key: true
      t.string :name, null: false
      t.string :slug, index: {unique: true}
      t.string :status, null: false, default: "draft"
      t.string :closed_reason
      t.datetime :published_at
      t.string :headline, null: false
      t.text :intro
      t.string :button_label, null: false
      t.text :consent_line, null: false
      t.boolean :ask_first_name, null: false, default: true
      t.json :extra_fields, null: false, default: []
      t.json :tags, null: false, default: []
      t.boolean :confirmation_required, null: false, default: true
      t.string :confirmation_subject, null: false
      t.text :confirmation_message, null: false
      t.string :confirmation_button, null: false
      t.string :thanks_heading, null: false
      t.text :thanks_message
      t.string :redirect_url
      t.references :sender_address, foreign_key: {on_delete: :nullify}
      t.timestamps
    end

    create_table :signups do |t|
      t.references :team, null: false, foreign_key: {on_delete: :cascade}, index: false
      t.references :signup_form, null: false, foreign_key: {on_delete: :cascade}, index: false
      t.references :subscriber, foreign_key: {on_delete: :cascade}
      t.string :email, null: false
      # The same for every spelling of one mailbox, for the limits per address.
      t.string :mailbox_digest, null: false
      t.string :first_name
      t.json :fields, null: false, default: {}
      t.string :state, null: false, default: "received"
      t.string :block_reason
      # What the person agreed to, and from where.
      t.json :wording, null: false, default: {}
      t.string :source_host
      t.string :ip
      t.string :user_agent
      t.datetime :next_try_at
      t.datetime :confirmation_sent_at
      t.datetime :confirmation_bounced_at
      t.string :ses_message_id
      t.datetime :confirmed_at
      t.string :confirmed_ip
      t.timestamps
      t.index [:signup_form_id, :created_at]
      t.index [:signup_form_id, :confirmation_sent_at]
      t.index [:team_id, :created_at]
      t.index [:team_id, :email]
      t.index [:mailbox_digest, :confirmation_sent_at]
      t.index :ses_message_id
      t.index :next_try_at, where: "next_try_at IS NOT NULL"
      t.index :created_at
    end
  end
end
