# frozen_string_literal: true

require 'minitest/autorun'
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
      @requests << request_line.split.first
      sleep 2 if request_line.include?('/slow')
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

  def test_connections_are_per_thread
    @close_after_response = false
    Thread.new { @conn.get('/a') }.join
    @conn.get('/b')
    assert_equal 2, @accepts, 'a thread must not reuse another thread\'s connection'
  end

  def test_later_request_timeout_is_honoured
    @close_after_response = false
    @conn.get('/a') { |req| req.options.timeout = 10 }
    assert_raises(Faraday::TimeoutError) do
      @conn.get('/slow') { |req| req.options.timeout = 1 }
    end
  end

  def test_post_is_not_retried
    @conn.get('/a')
    sleep 0.1
    assert_raises(Faraday::ConnectionFailed) { @conn.post('/b', 'x=1') }
    assert_equal 1, @requests.size, 'POST must not be resent'
  end
end
