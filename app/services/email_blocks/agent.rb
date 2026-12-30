# frozen_string_literal: true

module EmailBlocks
  # What agents do with block emails, in the worker, by the rules in
  # app/javascript/email_blocks/agent.js. Nothing here saves. Each raises
  # EmailBlocks::Error with messages for the agent when it asked for something
  # that can't be done.
  module Agent
    module_function

    # The campaign's content after the operations, for Autosave, the ids of
    # the blocks they touched, and the words that are no longer in it. `plainly`
    # takes em dashes out of what the agent wrote.
    def edit(campaign, ops, plainly: false)
      meta = {subject: campaign.subject.to_s, preheader: campaign.preheader.to_s}
      reply = ask(action: "edit", doc: campaign.body_blocks.merge(meta: meta), ops: ops, brand: EmailBlocks.brand_for(campaign.team), plainly: plainly)
      doc = reply.fetch("doc")
      check_pictures(doc.except("meta"), campaign)
      [doc.delete("meta").slice("subject", "preheader").merge("body_blocks" => doc), reply.fetch("touched"), reply.fetch("removed")]
    end

    # A whole email from a list of blocks, with a footer if it has none.
    def start(blocks) = ask(action: "start", blocks: blocks).fetch("doc").tap { |doc| check_addresses(EmailBlocks.pictures(doc)) }

    def guide(types, team) = ask(action: "guide", types: types, brand: EmailBlocks.brand_for(team)).fetch("guide")

    # A brand kit's look with some settings changed.
    def restyle(look, patch) = ask(action: "restyle", look: look, patch: patch).fetch("look")

    # A person decides which details go into a picture's address, and what they
    # stand for. Addresses that are in the email already can stay and be copied.
    def check_pictures(doc, campaign)
      pictures = EmailBlocks.pictures(doc)
      check_addresses(pictures - EmailBlocks.pictures(campaign.body_blocks))

      kit = campaign.team.brand_kit
      read = [*pictures, kit&.logo_url, kit&.logo_dark_url].compact.select { |address| MergeTags.tag?(address) }.flat_map { |address| MergeTags.names_read(address) }
      return if read.empty?
      now = values_set(doc, campaign)
      names = now.map(&:first)
      clash = read.include?(nil) ? names.first : (names & read).first
      if clash.nil? || (now - values_set(campaign.body_blocks, campaign)).empty?
        # Taking one out, or moving it, can change what an address stands for too.
        return AgentPictureRule.check_campaigns!(Campaign.new(team: campaign.team, subject: campaign.subject, body_blocks: doc), campaign)
      end
      raise Error, ["ops: the address of a picture in this email uses “#{clash}”, and the email gives that a value of its own. assign, capture and for can't be added or changed then. Use other names, or let the person do it in the editor"]
    rescue AgentPictureRule::Refused
      raise Error, ["ops: that would change which details go into the address of a picture in this email. Keep the assign, capture or for it uses where it is, or let the person do it in the editor"]
    end

    def check_addresses(addresses)
      return unless (address = addresses.find { |one| MergeTags.tag?(one) })
      raise Error, ["image props.src: can't have a merge tag, got #{address.truncate(200)}. Give the whole address, or let the person put it in in the editor"]
    end

    def values_set(doc, campaign) = MergeTags.values_set(EmailBlocks.compile_doc(doc, team: campaign.team, subject: campaign.subject).html)

    def ask(request)
      reply = Compiler.call(request, source: request[:doc] || request)
      problems = reply.fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      raise Error, problems if problems.any?
      reply
    end
  end
end
