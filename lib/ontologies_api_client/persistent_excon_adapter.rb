# frozen_string_literal: true

require 'faraday/excon'

module LinkedData
  module Client
    # Excon adapter that keeps connections open between requests, so each API
    # call doesn't pay for a new TCP + TLS handshake.
    #
    # faraday-excon's own `persistent: true` caches the first request's
    # Excon::Connection and reuses it for every later request, ignoring that
    # request's host and timeouts, and Excon's thread_safe_sockets keeps
    # sockets per Thread object without ever releasing them. Instead, each
    # thread (fiber) keeps its own connections, keyed by origin and connection
    # options, in fiber-local storage that goes away with the thread.
    class PersistentExconAdapter < Faraday::Adapter::Excon
      CONNECTIONS_KEY = :ontologies_api_client_excon_connections

      def build_connection(env)
        opts = opts_from_env(env).merge(@connection_options)
        url = env[:url].dup
        url.path = ''
        url.query = nil
        origin = url.to_s

        connections = (Thread.current[CONNECTIONS_KEY] ||= {})
        connections[[origin, opts]] ||=
          ::Excon.new(origin, opts.merge(persistent: true, thread_safe_sockets: false))
      end
    end
  end
end
