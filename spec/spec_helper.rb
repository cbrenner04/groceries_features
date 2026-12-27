# frozen_string_literal: true

require "rspec"
require "capybara"
require "capybara/rspec"
require "capybara-screenshot/rspec"
require "selenium-webdriver"
require "site_prism"
require "sequel"
require "envyable"
require "byebug"
require "rspec/retry"

require_relative "support/pages/test_selectors"

Dir["#{File.expand_path(__dir__)}/support/**/*.rb"].each { |f| require f }

environment = ENV["ENV"] || "development"
Envyable.load("config/env.yml", environment)

staging = AwsStaging.session(shared_only: ENV.key?("PARALLELS")) if environment == "staging"
if staging
  ENV["HOST"] = AwsStaging::FRONTEND
  ENV["DATABASE_URL"] = staging.url
end

class DriverJSError < StandardError; end

# RSpec configuration options
RSpec.configure do |config|
  config.full_backtrace = false
  config.expect_with :rspec do |c|
    c.syntax = %i[should expect]
  end
  config.example_status_persistence_file_path = "spec/tmp/examples.txt"
  config.run_all_when_everything_filtered = true
  config.profile_examples = 10
  config.include Helpers::AuthenticationHelper
  config.include Helpers::DataHelper
  config.include Helpers::WaitHelper
  # rubocop:disable-next Lint/ConstantDefinitionInBlock
  config.before(:suite) do
    DB = staging ? staging.connect : Sequel.connect(ENV.fetch("DATABASE_URL", nil))
    TEST_RUN = Time.now.to_i
    RESULTS_HELPER = (Helpers::ResultsHelper.new if Helpers::ResultsHelper.reporting_configured?)
    RESULTS_HELPER&.sign_in unless ENV["PARALLELS"]
  end
  config.default_retry_count = 1
  config.after(type: :feature) do
    # TODO: CSP is throwing on something but doesn't effect the tests
    # This only matters in staging
    unless staging
      errors = page.driver.browser.logs.get(:browser).select do |e|
        e.level == "SEVERE" && !e.message.empty? && !e.message.include?("Unauthorized") &&
          !e.message.include?("Not Found") && !e.message.include?("Forbidden")
      end.map(&:message)

      raise DriverJSError, errors.join("\n\n") if errors.any?
    end
  end
  config.append_after do |spec|
    RESULTS_HELPER&.create_results(spec, TEST_RUN)
  end
  config.after(:suite) do
    unless ENV["PARALLELS"]
      Helpers::DataCleanUpHelper.new(DB).remove_test_data if defined?(DB)
      RESULTS_HELPER&.sign_out if defined?(RESULTS_HELPER)
    end
  end
end

CONSTANT_WINDOW_SIZE = [1728, 960].freeze

def chrome_options
  options = Selenium::WebDriver::Chrome::Options.new
  if ENV["HEADLESS"] == "true"
    options.add_argument("--headless=new")
    options.add_argument("--disable-gpu")
    options.add_argument("--no-sandbox")
    options.add_argument("--disable-dev-shm-usage")
    options.add_argument("--window-size=#{CONSTANT_WINDOW_SIZE.join(',')}")
  end
  options
end

module ChromeResetCompatibility
  def reset!
    super
  rescue Selenium::WebDriver::Error::InvalidArgumentError => e
    raise unless e.message.lines.first&.strip == "invalid argument: * is not a valid URL"

    # Chrome 158+ rejects Capybara 3.40's wildcard storage origin.
    # A new browser session clears state for every origin.
    quit
    # The cached HTTP client still points to the old ChromeDriver port.
    options.delete(:http_client)
  end
end

# Capybara configuration options
# set `HEADLESS=true` to run headless Chrome
Capybara.register_driver :selenium do |app|
  driver = Capybara::Selenium::Driver.new(app, browser: :chrome, options: chrome_options)
  driver.singleton_class.prepend(ChromeResetCompatibility)
  driver
end
Capybara.default_driver = :selenium
Capybara.javascript_driver = :selenium
Capybara.save_path = "spec/screenshots/"
Capybara.app_host = ENV.fetch("HOST", nil)
Capybara.default_max_wait_time = 3

RSpec.configure do |config|
  config.before(:each, :js) do
    Capybara.page.driver.browser.manage.window.resize_to(*CONSTANT_WINDOW_SIZE)
    Capybara.page.driver.browser.manage.timeouts.page_load = 10
  end
end

# capybara-screenshot configuration options
Capybara::Screenshot.register_filename_prefix_formatter(:rspec) do |example|
  example.description.tr(" ", "-").gsub(%r{^.*/spec/}, "")
end
Capybara::Screenshot.autosave_on_failure = true
Capybara::Screenshot.prune_strategy = :keep_last_run
