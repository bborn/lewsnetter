# frozen_string_literal: true

require "test_helper"

class ActsAsSubscriberTest < LewsnetterTest
  class Record < Struct.new(:id)
    def self.after_commit(*, **)
    end

    include LewsnetterRails::ActsAsSubscriber
  end

  class User < Record
    acts_as_lewsnetter_subscriber mapper: "UserMapper", only_if: -> { id.positive? }
  end

  class Member < User
  end

  class Guest < User
    acts_as_lewsnetter_subscriber mapper: "GuestMapper"
  end

  def test_subclasses_enqueue_with_their_own_or_inherited_mapper
    {User => "UserMapper", Member => "UserMapper", Guest => "GuestMapper"}.each do |model, mapper|
      assert_enqueued_with(job: LewsnetterRails::SyncJob, args: [{model_class: model.name, id: 1, mapper: mapper}]) do
        model.new(1).enqueue_lewsnetter_sync
      end
    end
  end

  def test_clearing_a_subclass_predicate_preserves_the_inherited_predicate_on_its_sibling
    assert_no_enqueued_jobs do
      User.new(0).enqueue_lewsnetter_sync
      Member.new(0).enqueue_lewsnetter_sync
    end
    assert_enqueued_with(job: LewsnetterRails::SyncJob, args: [{model_class: Guest.name, id: 0, mapper: "GuestMapper"}]) do
      Guest.new(0).enqueue_lewsnetter_sync
    end
  end

  def test_instance_writers_still_configure_the_model
    model = Class.new(Record) { acts_as_lewsnetter_subscriber mapper: "InitialMapper" }
    predicate = -> { id.even? }
    record = model.new(1)
    record.lewsnetter_mapper = "OtherMapper"
    record.lewsnetter_only_if = predicate

    assert_equal "OtherMapper", model.new(2).lewsnetter_mapper
    assert_same predicate, model.new(2).lewsnetter_only_if
  end
end
