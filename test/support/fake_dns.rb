# frozen_string_literal: true

require "resolv"

# Answers LinkHostProof's lookups, so no test asks a name server.
module FakeDns
  extend ActiveSupport::Concern

  included do
    setup do
      @asked = []
      @records = {}
      @resolver = Resolv::DNS.method(:open)
      Resolv::DNS.define_singleton_method(:open, &method(:answer))
    end
    teardown { Resolv::DNS.define_singleton_method(:open, @resolver) }
  end

  private

  # Values are texts, arrays of the parts of one text, or an error to raise.
  def record(host, *values) = @records["_link-host.#{host}."] = values

  def proof(team, host) = record(host, LinkHostProof.record_value(team, host))

  def answer(config = nil, &block)
    dns = Object.new
    test = self
    dns.define_singleton_method(:timeouts=) { |_| }
    dns.define_singleton_method(:getresources) { |name, type| test.send(:resources, name, type) }
    block.call(dns)
  end

  def resources(name, type)
    @asked << name
    @while_asking&.call
    raise "asked for #{type}" unless type == Resolv::DNS::Resource::IN::TXT

    @records.fetch(name, []).map { |value| value.is_a?(Class) ? raise(value, "x") : type.new(*value) }
  end
end
