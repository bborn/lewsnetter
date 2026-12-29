# Says yes to every picture in an email, the way a person does in the editor.
module AcceptedPictures
  def accept_pictures(campaign, user: nil)
    EmailBlocks.pictures(campaign.body_blocks).each { |address| AcceptedPicture.accept(campaign, address, user: user) }
  end
end
