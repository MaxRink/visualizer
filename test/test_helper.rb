ENV["RAILS_ENV"] ||= "test"
ENV["VISUALIZER_INFERENCE_BASE_URL"] = "http://10.255.255.254:30681/v1/chat/completions"
ENV["VISUALIZER_INFERENCE_MODEL"] = "coffee-bag-vision"
ENV["VISUALIZER_INFERENCE_API_KEY"] = "test-only-visualizer-key"
require_relative "../config/environment"

require "rails/test_help"
require "webmock/minitest"

ActiveModel::SecurePassword.min_cost = true

module ActiveSupport
  class TestCase
    include ActiveJob::TestHelper
    include FactoryBot::Syntax::Methods

    parallelize(workers: :number_of_processors)

    setup do
      Rails.cache.clear
      WebMock.disable_net_connect!
    end

    teardown { WebMock.reset! }
  end
end

class ActiveSupport::TestCase
  def with_credentials(**entries)
    credentials = Rails.application.credentials
    entries.each { |name, value| credentials.define_singleton_method(name) { ActiveSupport::OrderedOptions.new.merge!(value) } }
    yield
  ensure
    entries.each_key { |name| credentials.singleton_class.remove_method(name) }
  end

  def capture_appsignal_messages
    messages = []
    original = Appsignal.method(:set_message)
    Appsignal.define_singleton_method(:set_message) { |message| messages << message }
    yield
    messages
  ensure
    Appsignal.define_singleton_method(:set_message, original)
  end

  def assert_transition_graph(record, attribute, graph)
    assert_equal record.class.defined_enums.fetch(attribute.to_s).keys.sort, graph.keys.sort, "every #{attribute} needs a row in the graph"
    graph.keys.product(graph.keys).each do |from, to|
      next if from == to

      record.update_column(attribute, from) # rubocop:disable Rails/SkipsModelValidations
      record.public_send(:"#{attribute}=", to)
      record.validate
      assert_equal graph[from].include?(to), record.errors[attribute].none?, "#{attribute}: #{from} → #{to}"
    end
  end
end

class ActionDispatch::IntegrationTest
  setup { Rails.cache.clear }

  def sign_in(user)
    post session_url, params: {email: user.email, password: "password"}
  end
end

module SystemOneTestSupport
  ENDPOINT = "http://10.255.255.254:30681/v1/chat/completions"

  def stub_system_one(answers)
    content = {answers:}.to_json
    stub_request(:post, ENDPOINT).with do |request|
      request.headers["Authorization"] == "Bearer test-only-visualizer-key" &&
        request.headers["Content-Type"] == "application/json"
    end.to_return(status: 200, body: {choices: [{message: {content:}}]}.to_json)
  end
end

ActiveSupport.on_load(:active_support_test_case) { include SystemOneTestSupport }
ActiveSupport.on_load(:action_dispatch_integration_test) { include SystemOneTestSupport }
