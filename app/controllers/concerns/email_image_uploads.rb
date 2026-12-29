# Takes one picture (a multipart `file`) for an email and answers with its
# permanent address, for the editors to put in the email. It becomes an
# EmailImage, which outlives whatever it was uploaded for, so pictures in sent
# emails keep working.
module EmailImageUploads
  extend ActiveSupport::Concern

  private

  def render_uploaded_image(team, max_bytes:)
    file = params[:file]
    return refuse_image("No file provided") if file.blank?
    return refuse_image("Only image files are allowed.") unless file.content_type.to_s.start_with?("image/")
    return refuse_image("Image is too large. Max #{(max_bytes / 1.megabyte.to_f).round}MB.") if file.size > max_bytes

    image = team.email_images.new(content_type: file.content_type, byte_size: file.size, original_filename: file.original_filename)
    image.file.attach(file)
    return refuse_image(image.errors.full_messages.to_sentence.presence || "Upload failed") unless image.save

    blob = image.file.blob
    render json: {
      url: image.public_url,
      name: blob.filename.to_s,
      filename: blob.filename.to_s,
      size: blob.byte_size,
      content_type: blob.content_type,
      asset_id: image.id
    }
  rescue => e
    Rails.logger.error("#{self.class.name}##{action_name} failed: #{e.class}: #{e.message}")
    refuse_image("Upload failed")
  end

  def refuse_image(message)
    render json: {error: message}, status: :unprocessable_entity
  end
end
