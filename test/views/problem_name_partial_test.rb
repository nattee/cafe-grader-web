require "test_helper"

# The problem-name partial is on the student main list, the submission
# pages and the problem stat page. Both names are text typed by staff and
# must reach the page escaped; the only markup the partial adds itself is
# the zero-width space after each underscore.
class ProblemNamePartialTest < ActiveSupport::TestCase
  test "full name and name are escaped, underscores still get a break point" do
    prob = problems(:prob_add)
    prob.full_name = "sum_of <b>two</b> & more"
    prob.name = "a_<i>b"   # cannot be saved (format validation); belt and braces

    html = ApplicationController.render(partial: "problems/problem_name", locals: { problem: prob })

    assert_includes html, "sum_&ZeroWidthSpace;of &lt;b&gt;two&lt;/b&gt; &amp; more"
    assert_includes html, "a_&ZeroWidthSpace;&lt;i&gt;b"
    assert_not_includes html, "<b>two</b>"
    assert_not_includes html, "<i>b"
  end
end
