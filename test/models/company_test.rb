require "test_helper"

class CompanyTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
  end

  test "belongs to team and requires a name" do
    company = Company.new(team: @team)
    refute company.valid?
    assert_includes company.errors[:name], "can't be blank"

    company.name = "Destination DC"
    assert company.valid?, company.errors.full_messages.to_sentence
  end

  test "custom_attributes defaults to an empty hash" do
    company = @team.companies.create!(name: "Acme")
    assert_equal({}, company.custom_attributes)
  end

  test "team_id + intercom_id uniqueness is enforced at the DB layer" do
    @team.companies.create!(name: "Acme", intercom_id: "abc123")

    err = assert_raises(ActiveRecord::RecordNotUnique) do
      @team.companies.create!(name: "Acme 2", intercom_id: "abc123")
    end
    assert_match(/intercom_id/, err.message)
  end

  test "team_id + external_id uniqueness is enforced at the DB layer" do
    @team.companies.create!(name: "Acme", external_id: "tenant-1")

    err = assert_raises(ActiveRecord::RecordNotUnique) do
      @team.companies.create!(name: "Acme 2", external_id: "tenant-1")
    end
    assert_match(/external_id/, err.message)
  end

  test "a different team can reuse the same intercom_id" do
    other_team = create(:team)
    @team.companies.create!(name: "Acme", intercom_id: "abc123")
    assert_nothing_raised do
      other_team.companies.create!(name: "Other", intercom_id: "abc123")
    end
  end

  test "destroying a team destroys its companies" do
    @team.companies.create!(name: "Acme")
    assert_difference -> { Company.count }, -1 do
      @team.destroy!
    end
  end

  test "nullifies subscriber.company_id when company is destroyed" do
    company = @team.companies.create!(name: "Acme")
    sub = @team.subscribers.create!(email: "a@b.com", company: company)

    company.destroy!
    assert_nil sub.reload.company_id
  end

  INJECTED = %(Acme <a href="https://evil.example">Sign in</a>)

  test "strips HTML tags from the name on create" do
    company = @team.companies.create!(name: INJECTED)
    assert_equal "Acme Sign in", company.name
  end

  test "strips HTML on update, including the Avo and rake update! paths" do
    company = @team.companies.create!(name: "Acme")
    company.update!(name: INJECTED)
    assert_equal "Acme Sign in", company.reload.name
  end

  test "drops tags hidden behind entities and keeps ordinary text" do
    assert_equal "a href=xhi", @team.companies.create!(name: "&lt;a href=x&gt;hi").name
    assert_equal "AT&T Wireless", @team.companies.create!(name: "AT&T Wireless").name
    assert_equal "Acme alert(1)", @team.companies.create!(name: "Acme <script>alert(1)</script>").name
  end

  test "reduces Markdown links, images and autolinks to their text" do
    {
      "[Sign in](https://evil.example)" => "Sign in",
      "Acme ![logo](https://evil.example/p.png) Co" => "Acme logo Co",
      "![](https://evil.example/p.png)Acme" => "Acme",
      "[Sign in](https://evil.example \"title\")" => "Sign in",
      "[[nested](https://e.x)](https://evil.example)" => "nested",
      "Acme <https://evil.example/a>" => "Acme",
      "Acme [x](javascript:alert(1))" => "Acme x"
    }.each do |input, expected|
      assert_equal expected, @team.companies.create!(name: input).name, input
    end
  end

  test "keeps ordinary names with brackets and parentheses" do
    ["AT&T", "Acme (UK)", "Smith [London]", "Smith [London] (UK)", "Foo [1] & Bar (2)"].each do |name|
      assert_equal name, @team.companies.create!(name: name).name
    end
  end

  test "a name that is only markup is rejected as blank" do
    company = @team.companies.build(name: "<b></b>")
    refute company.valid?
    assert_includes company.errors[:name], "can't be blank"
  end

  test "leaves custom_attributes and identifiers untouched" do
    company = @team.companies.create!(name: "Acme", external_id: "t<1>", custom_attributes: {"blurb" => "<b>hi</b>"})
    assert_equal "t<1>", company.external_id
    assert_equal({"blurb" => "<b>hi</b>"}, company.custom_attributes)
  end

  test "companies:strip_html cleans existing rows and defaults to a dry run" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("companies:strip_html")
    dirty = @team.companies.create!(name: "Acme")
    dirty.update_columns(name: INJECTED)
    markup_only = @team.companies.create!(name: "Other", external_id: "ext-1")
    markup_only.update_columns(name: "<b></b>")

    task = Rake::Task["companies:strip_html"]
    capture_io { task.execute }
    assert_equal INJECTED, dirty.reload.name

    ENV["DRY_RUN"] = "false"
    begin
      capture_io { task.execute }
    ensure
      ENV.delete("DRY_RUN")
    end
    assert_equal "Acme Sign in", dirty.reload.name
    assert_equal "ext-1", markup_only.reload.name
  end
end
