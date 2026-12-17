# frozen_string_literal: true

module Faraday
  # Net::HTTP accepts only String header values and raises on anything else,
  # e.g. the Float that LastUpdated sends as NCBO-Cache. Convert them here, as
  # the Excon adapter used to, and drop nil values.
  class StringHeaders < Faraday::Middleware
    def call(env)
      headers = env[:request_headers]
      headers.each_key.to_a.each do |name|
        value = headers[name]
        if value.nil?
          headers.delete(name)
        elsif !value.is_a?(String)
          headers[name] = value.to_s
        end
      end
      @app.call(env)
    end
  end
end

Faraday::Middleware.register_middleware string_headers: Faraday::StringHeaders
