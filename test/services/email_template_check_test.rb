require "test_helper"

class EmailTemplateCheckTest < ActiveSupport::TestCase
  SECTION = "<mj-section><mj-column>%s</mj-column></mj-section>"

  setup { @team = create(:onboarded_user).current_team }

  def warnings(inside, after: "")
    mjml = "<mjml><mj-body>#{inside}</mj-body>#{after}</mjml>"
    EmailTemplateCheck.new(@team.email_templates.create!(name: "T", mjml_body: mjml)).warnings
  end

  test "{{body}} directly inside mj-body or a wrapper is fine, however it's written" do
    ["{{body}}", "{{ body }}", "{{- body | raw -}}", "<mj-wrapper>{{body}}</mj-wrapper>"].each do |body|
      assert_empty warnings(body + SECTION % "<mj-text>Footer</mj-text>"), body
    end
  end

  test "{{body}} where it leaves MJML tags in the email" do
    assert_equal [EmailTemplateCheck::STRAY_TAGS], warnings(SECTION % "<mj-text>{{body}}</mj-text>")
    assert_equal [EmailTemplateCheck::STRAY_TAGS], warnings("<mj-raw>{{body}}</mj-raw>")
  end

  test "{{body}} where the email can't be built" do
    assert_equal [EmailTemplateCheck::NOT_COMPILED], warnings(SECTION % "{{body}}")
    assert_equal [EmailTemplateCheck::NOT_COMPILED], warnings("<mj-section>{{body}}</mj-section>")
  end

  test "{{body}} where the text is lost" do
    assert_equal [EmailTemplateCheck::BODY_NOT_SHOWN], warnings("<!-- {{body}} -->")
    assert_equal [EmailTemplateCheck::BODY_NOT_SHOWN], warnings(SECTION % "<mj-text>Hi</mj-text>", after: "{{body}}")
  end

  test "commented-out MJML isn't a stray tag" do
    assert_empty warnings("{{body}}<!-- <mj-section></mj-section> -->")
  end

  test "no {{body}}" do
    assert_equal [EmailTemplateCheck::NO_BODY], warnings(SECTION % "<mj-text>{{ body_color }}</mj-text>")
  end

  test "a template with no MJML yet has nothing to warn about" do
    assert_empty EmailTemplateCheck.new(@team.email_templates.create!(name: "Empty")).warnings
  end
end
