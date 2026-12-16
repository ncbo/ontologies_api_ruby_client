# frozen_string_literal: true

require 'ostruct'
require 'faraday'
require 'faraday/excon'
require 'faraday/multipart'
require 'faraday/retry'
require 'excon'
require 'logger'
require_relative 'persistent_excon_adapter'

module LinkedData
  module Client
    extend self
    attr_reader :settings

    @settings = OpenStruct.new
    @settings_run = false
    @settings_run_connection = false

    def config(&block)
      return if @settings_run

      @settings_run = true

      yield @settings if block_given?

      # Set defaults
      @settings.rest_url                ||= 'http://stagedata.bioontology.org'
      @settings.apikey                  ||= '4ea81d74-8960-4525-810b-fa1baab576ff'
      @settings.links_attr              ||= 'links'
      @settings.cache                   ||= false
      @settings.enable_long_request_log ||= false
      @settings.timeout                 ||= 60 # seconds, per request
      @settings.purl_prefix             ||= 'http://purl.example.org'
      @settings.purl_host               ||= 'purl.example.org'

      # Remove trailing slash
      @settings.rest_url    = @settings.rest_url.chomp('/')
      @settings.purl_prefix = @settings.purl_prefix.chomp('/')

      @settings_run = true
    end

    def config_connection(options = {})
      return if @settings_run_connection

      @settings.conn = build_connection(@settings.rest_url, options[:cache_store])
      @settings_run_connection = true
    end

    # Builds the Faraday connection used for all API requests.
    def build_connection(url, store = nil)
      Faraday.new(url) do |faraday|
        if @settings.enable_long_request_log
          require_relative 'middleware/faraday-long-requests'
          faraday.use :long_requests
        end

        require_relative 'middleware/faraday-user-apikey'
        faraday.use :user_apikey

        require_relative 'middleware/faraday-slices'
        faraday.use :ncbo_slices

        require_relative 'middleware/faraday-last-updated'
        faraday.use :last_updated

        if @settings.cache
          begin
            require_relative 'middleware/faraday-object-cache'
            faraday.use :object_cache, store: store
            puts '=> faraday caching enabled'
            puts "=> faraday cache store: #{store.class}"
          rescue LoadError
            puts '=> WARNING: faraday http cache gem is not available, caching disabled'
          end
        end

        faraday.request :multipart
        faraday.request :url_encoded
        # Reused connections can be closed by the server while idle; retry
        # GET/HEAD once on a fresh socket. Other methods are never retried.
        faraday.request :retry, max: 1, interval: 0, methods: %i[get head],
                                exceptions: [Faraday::ConnectionFailed, Excon::Error::Socket]
        # Keep connections open between requests (see PersistentExconAdapter).
        faraday.adapter LinkedData::Client::PersistentExconAdapter
        faraday.headers = {
          'Accept' => 'application/json',
          'Authorization' => "apikey token=#{@settings.apikey}",
          'User-Agent' => "NCBO API Ruby Client v#{LinkedData::Client::VERSION}"
        }
      end
    end

    def connection_configured?
      @settings_run_connection
    end
  end
end
