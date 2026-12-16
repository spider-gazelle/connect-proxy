require "spec"
require "http/server"
require "../src/connect-proxy"

# Regression spec for a segfault in the keepalive setup of TLS websockets.
# `OpenSSL::SSL::Socket` stores its BIO inline (`ReferenceStorage(BIO)`) on
# some Crystal versions, copying that storage out of the socket and calling
# `to_reference` on the copy reads clobbered stack memory.
describe ConnectProxy::WebSocket do
  it "configures keepalive on a direct TLS websocket" do
    server_context = OpenSSL::SSL::Context::Server.new
    server_context.certificate_chain = "#{__DIR__}/fixtures/localhost.crt"
    server_context.private_key = "#{__DIR__}/fixtures/localhost.key"

    handler = HTTP::WebSocketHandler.new do |socket, _context|
      socket.on_message { |message| socket.send message }
    end
    server = HTTP::Server.new([handler])
    address = server.bind_tls("127.0.0.1", 0, server_context)
    spawn { server.listen }
    Fiber.yield

    client_context = OpenSSL::SSL::Context::Client.new
    client_context.verify_mode = OpenSSL::SSL::VerifyMode::NONE

    begin
      # repeat as the failure depended on what was left on the stack
      5.times do |i|
        ws = ConnectProxy::WebSocket.new("127.0.0.1", "/", address.port, client_context, ignore_env: true)

        tls_socket = ws.@ws.@io.as(OpenSSL::SSL::Socket::Client)
        tcp_socket = tls_socket.connect_proxy_io.as(TCPSocket)
        tcp_socket.remote_address.port.should eq(address.port)
        tcp_socket.keepalive?.should be_true
        tcp_socket.tcp_keepalive_idle.should eq(60)
        tcp_socket.tcp_keepalive_interval.should eq(30)
        tcp_socket.tcp_keepalive_count.should eq(3)
        tcp_socket.write_timeout.should eq(10.seconds)

        received = nil
        ws.on_message do |message|
          received = message
          ws.close
        end
        ws.send "test #{i}"
        ws.run
        received.should eq("test #{i}")
      end
    ensure
      server.close
    end
  end
end
