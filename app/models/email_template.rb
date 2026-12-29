class EmailTemplate < ApplicationRecord
  # 🚅 add concerns above.

  # Audit trail — every create/update/destroy creates a `versions` row with a
  # column-level diff in `object_changes`. Templates are reused across many
  # campaigns; the history lets the team trace which edit changed the look
  # of a send. See ApplicationController#user_for_paper_trail for whodunnit.
  has_paper_trail on: [:create, :update, :destroy],
    ignore: [:updated_at]

  # Max attached asset size, kept in sync with Campaign#assets validation.
  # Recipients open emails days/weeks after we send them, so we host the
  # blobs on R2 + serve them through the rails_storage_proxy_url so the
  # URL is stable and non-expiring. 5 MB is generous for logos + hero
  # images while keeping email weight sane.
  ASSET_MAX_BYTES = 5.megabytes

  # 🚅 add attribute accessors above.

  belongs_to :team

  has_many :campaigns, dependent: :nullify

  # Image-only attachments (logos, hero images) for embedding in MJML +
  # markdown bodies. Stored via Active Storage; on production this maps
  # to the `:amazon` (Cloudflare R2) service. We validate each blob is
  # an image and under ASSET_MAX_BYTES on the model so it holds for
  # API + direct-upload paths, not just the form submit.
  has_many_attached :assets

  validates :name, presence: true
  validate :assets_must_be_images_under_max_size
  # 🚅 add belongs_to associations above.
  # 🚅 add belongs_to associations above.

  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  # 🚅 add validations above.

  # Prepended so it runs before `dependent: :nullify` clears the campaigns.
  before_destroy :release_campaigns, prepend: true
  after_update { campaigns.cancel_automatic_resumes! if saved_change_to_mjml_body? }
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # 🚅 add methods above.

  private

  # A Markdown campaign can't render without its template, so one that is
  # about to go out keeps it, and so does a step of an active or paused
  # sequence (a paused one sends again once resumed). A step of a draft
  # sequence becomes a plain-text email, the way SequenceStep stores a step
  # with no template.
  def release_campaigns
    return if destroyed_by_association

    if campaigns.going_out.exists?
      errors.add(:base, "A scheduled or sending campaign uses this template. Cancel the schedule or wait for delivery to finish before deleting it.")
      throw :abort
    elsif Sequence.where(status: %w[active paused]).joins(:steps).exists?(sequence_steps: {email_template_id: id})
      errors.add(:base, "An active or paused sequence uses this template. Choose another template for its steps before deleting it.")
      throw :abort
    end

    campaigns.where(status: "sequence").update_all(plain_text_only: true)
  end

  # Hand-rolled validator (vs. ActiveStorage::Validations gem) because we
  # only need two rules and want to avoid pulling another dep. Runs over
  # both already-persisted attachments AND any blobs newly attached in
  # the current save cycle.
  def assets_must_be_images_under_max_size
    return unless assets.attached?

    assets.each do |asset|
      blob = asset.blob
      content_type = blob.content_type.to_s
      unless content_type.start_with?("image/")
        errors.add(:assets, "must be an image (got #{content_type.presence || "unknown type"})")
      end

      if blob.byte_size > ASSET_MAX_BYTES
        size_mb = (ASSET_MAX_BYTES / 1.megabyte.to_f).round
        errors.add(:assets, "must be smaller than #{size_mb}MB")
      end
    end
  end
end
