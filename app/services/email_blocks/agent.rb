# frozen_string_literal: true

module EmailBlocks
  # What agents do with block emails, in the worker, by the rules in
  # app/javascript/email_blocks/agent.js. Nothing here saves. Each raises
  # EmailBlocks::Error with messages for the agent when it asked for something
  # that can't be done.
  module Agent
    module_function

    # The campaign's content after the operations, for Autosave, the ids of
    # the blocks they touched, and the words that are no longer in it.
    def edit(campaign, ops)
      meta = {subject: campaign.subject.to_s, preheader: campaign.preheader.to_s}
      reply = ask(action: "edit", doc: campaign.body_blocks.merge(meta: meta), ops: ops, brand: EmailBlocks.brand_for(campaign.team))
      doc = reply.fetch("doc")
      [doc.delete("meta").slice("subject", "preheader").merge("body_blocks" => doc), reply.fetch("touched"), reply.fetch("removed")]
    end

    # A whole email from a list of blocks, with a footer if it has none.
    def start(blocks) = ask(action: "start", blocks: blocks).fetch("doc")

    def guide(types, team) = ask(action: "guide", types: types, brand: EmailBlocks.brand_for(team)).fetch("guide")

    # A brand kit's look with some settings changed.
    def restyle(look, patch) = ask(action: "restyle", look: look, patch: patch).fetch("look")

    def ask(request)
      reply = Compiler.call(request, source: request[:doc] || request)
      problems = reply.fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      raise Error, problems if problems.any?
      reply
    end
  end
end
