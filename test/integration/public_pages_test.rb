require "test_helper"

class PublicPagesTest < ActionDispatch::IntegrationTest
  test "visitors can reach the signup, integration catalogue and Google data policy from the homepage" do
    get root_path
    assert_response :success
    assert_select "h1", "See how customers find your business"
    assert_select "main a[href=?]", signup_path, text: "Create an account"
    assert_select "main a[href=?]", public_catalogue_path, text: "Browse integrations"
    assert_select "footer a[href=?]", privacy_policy_path, text: "Privacy policy"

    get privacy_policy_path
    assert_response :success
    assert_select "h1", "Searchdesk privacy policy"
    assert_select "#google-data", "Google data we access"
    assert_select "main a[href=?]", "https://developers.google.com/terms/api-services-user-data-policy"
  end

  test "workspace and Google authorisation still require sign-in" do
    get dashboard_path
    assert_redirected_to login_path

    post authorize_search_console_path
    assert_redirected_to login_path

    post authorize_analytics_path
    assert_redirected_to login_path
  end
end
