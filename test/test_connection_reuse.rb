# frozen_string_literal: true

require 'minitest/autorun'
require 'minitest/mock'
require 'socket'
require_relative '../lib/ontologies_api_client'

# A local HTTP server. With close_after_response it answers one request per
# connection and then closes the socket without "Connection: close", like a
# server dropping an idle kept-open connection, so the client's next request on
# that socket hits a dead connection.
class ConnectionReuseTest < Minitest::Test
  def setup
    @close_after_response = true
    @server = TCPServer.new('127.0.0.1', 0)
    @requests = Queue.new
    @accepts = 0
    @thread = Thread.new do
      loop do
        client = @server.accept
        @accepts += 1
        Thread.new(client) { |c| serve(c) }
      end
    rescue IOError, Errno::EBADF
      nil
    end
    @idle_timeout_was = LinkedData::Client.settings.idle_timeout
    @conn = LinkedData::Client.build_connection("http://127.0.0.1:#{@server.addr[1]}")
  end

  def serve(client)
    while (request_line = client.gets)
      headers = {}
      while (line = client.gets) && line != "\r\n"
        name, value = line.split(':', 2)
        headers[name.downcase] = value.strip
      end
      client.read(headers['content-length'].to_i) if headers['content-length']
      @last_headers = headers
      @requests << request_line.split.first
      break if request_line.include?('/drop') # read the request, then hang up
      sleep 2 if request_line.include?('/slow')
      sleep 0.5 if request_line.include?('/pause')
      body = '{"ok":true}'
      client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                   "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      break if @close_after_response
    end
  rescue IOError, SystemCallError
    nil
  ensure
    client.close
  end

  def teardown
    LinkedData::Client.settings.idle_timeout = @idle_timeout_was
    @server.close
    @thread.join(1)
  end

  def test_connection_is_reused
    @close_after_response = false
    @conn.get('/a')
    @conn.get('/b')
    assert_equal 2, @requests.size
    assert_equal 1, @accepts, 'both GETs should use one connection'
  end

  def test_get_retries_once_on_a_dropped_connection
    assert_equal 200, @conn.get('/a').status
    sleep 0.1
    assert_equal 200, @conn.get('/b').status
    assert_equal %w[GET GET], [@requests.pop(timeout: 1), @requests.pop(timeout: 1)]
    assert_equal 2, @accepts
  end

  def test_separate_connection_per_origin
    @close_after_response = false
    other = TCPServer.new('127.0.0.1', 0)
    hits = Queue.new
    t = Thread.new do
      c = other.accept
      hits << c.gets
      c.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
      c.close
    end
    @conn.get('/a')
    @conn.get("http://127.0.0.1:#{other.addr[1]}/b")
    assert_match %r{\AGET /b }, hits.pop(timeout: 1).to_s
    assert_equal 1, @requests.size, 'request for another origin must not go to the first server'
  ensure
    other&.close
    t&.join(1)
  end

  def test_concurrent_requests_use_separate_connections
    @close_after_response = false
    2.times.map { Thread.new { @conn.get('/pause') } }.each(&:join)
    assert_equal 2, @accepts, 'two requests in flight must not share a connection'
  end

  def test_idle_connection_is_reopened
    @close_after_response = false
    LinkedData::Client.settings.idle_timeout = 0.2
    @conn.get('/a')
    sleep 0.4
    @conn.get('/b')
    assert_equal 2, @accepts, 'a connection idle past idle_timeout must be replaced'
  end

  def test_later_request_timeout_is_honoured
    @close_after_response = false
    @conn.get('/a') { |req| req.options.timeout = 10 }
    assert_raises(Faraday::TimeoutError) do
      @conn.get('/slow') { |req| req.options.timeout = 1 }
    end
  end

  # The production failure: the server closed a kept-open connection, and the
  # next POST went out on it and failed.
  def test_post_after_server_dropped_connection_is_sent_once_and_succeeds
    @conn.get('/a')
    sleep 0.1
    assert_equal 200, @conn.post('/b', 'x=1').status
    assert_equal %w[GET POST], [@requests.pop(timeout: 1), @requests.pop(timeout: 1)]
    assert @requests.empty?, 'POST must be sent exactly once'
  end

  def test_post_dropped_after_sending_is_not_resent
    @close_after_response = false
    assert_raises(Faraday::ConnectionFailed) { @conn.post('/drop', 'x=1') }
    assert_equal 'POST', @requests.pop(timeout: 1)
    sleep 0.2
    assert @requests.empty?, 'POST must not be resent'
  end

  def test_multipart_upload
    @close_after_response = false
    file = Faraday::Multipart::FilePart.new(StringIO.new('ontology body'), 'text/plain', 'o.owl')
    response = @conn.post('/upload') do |req|
      LinkedData::Client::HTTP.custom_req({ acronym: 'X' }, file, 'file', req)
    end
    assert_equal 200, response.status
    assert_equal 'POST', @requests.pop(timeout: 1)
  end

  # With caching off nothing removes the internal invalidate_cache header, and
  # Net::HTTP rejects non-string header values.
  def test_client_get_without_cache
    @close_after_response = false
    LinkedData::Client::HTTP.stub(:conn, @conn) do
      assert LinkedData::Client::HTTP.get('/a').ok
      assert LinkedData::Client::HTTP.get('/b', invalidate_cache: true).ok
    end
  end

  # After a save, ReadWrite stores session[:last_updated] as a Float, which
  # LastUpdated sends as the NCBO-Cache header. Net::HTTP rejects non-strings.
  def test_float_header_from_session_is_sent_as_string
    @close_after_response = false
    stamp = 1_766_002_561.25
    Thread.current[:session] = { last_updated: stamp }
    LinkedData::Client::HTTP.stub(:conn, @conn) do
      assert LinkedData::Client::HTTP.get('/a').ok
    end
    assert_equal stamp.to_s, @last_headers['ncbo-cache']
  ensure
    Thread.current[:session] = nil
  end
end
