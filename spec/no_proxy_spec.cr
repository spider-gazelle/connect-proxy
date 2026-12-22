require "spec"
require "../src/connect-proxy"
require "./proxy_server"

private def with_no_proxy(list : String?, &)
  original_list = ConnectProxy.no_proxy
  original_uri = ConnectProxy.proxy_uri
  ConnectProxy.no_proxy = list
  ConnectProxy.proxy_uri = "http://localhost:22222"
  yield
ensure
  ConnectProxy.no_proxy = original_list
  ConnectProxy.proxy_uri = original_uri
end

describe ConnectProxy do
  describe ".no_proxy?" do
    it "proxies everything when no_proxy is not set" do
      with_no_proxy(nil) do
        ConnectProxy.no_proxy?("intranet", 3000).should be_false
        ConnectProxy.behind_proxy?("intranet", 3000).should be_true
        ConnectProxy.behind_proxy?.should be_true
      end
    end

    it "never proxies when no proxy is configured" do
      with_no_proxy(nil) do
        ConnectProxy.proxy_uri = nil
        ConnectProxy.behind_proxy?("example.com", 443).should be_false
      end
    end

    it "bypasses the proxy for every host with *" do
      with_no_proxy("*") do
        ConnectProxy.behind_proxy?("example.com", 443).should be_false
      end
    end

    it "matches hostnames and their subdomains" do
      with_no_proxy("intranet, .svc,*.cluster.local example.org") do
        ConnectProxy.no_proxy?("intranet", 3000).should be_true
        ConnectProxy.no_proxy?("INTRANET.", 3000).should be_true
        ConnectProxy.no_proxy?("api.default.svc", 9000).should be_true
        ConnectProxy.no_proxy?("api.default.svc.cluster.local", 9000).should be_true
        ConnectProxy.no_proxy?("example.org", 443).should be_true
        ConnectProxy.no_proxy?("www.example.org", 443).should be_true

        ConnectProxy.no_proxy?("intranets", 3000).should be_false
        ConnectProxy.no_proxy?("notexample.org", 443).should be_false
        ConnectProxy.no_proxy?("example.org.au", 443).should be_false
        ConnectProxy.no_proxy?("intranet.example.net", 443).should be_false
      end
    end

    it "matches ports when specified" do
      with_no_proxy("intranet:3000,[::1]:8080") do
        ConnectProxy.no_proxy?("intranet", 3000).should be_true
        ConnectProxy.no_proxy?("intranet", 443).should be_false
        ConnectProxy.no_proxy?("intranet").should be_false
        ConnectProxy.no_proxy?("[::1]", 8080).should be_true
        ConnectProxy.no_proxy?("::1", 80).should be_false
      end
    end

    it "matches IP addresses" do
      with_no_proxy("127.0.0.1,::1,fd00:0:0:0::5") do
        ConnectProxy.no_proxy?("127.0.0.1", 80).should be_true
        ConnectProxy.no_proxy?("127.0.0.2", 80).should be_false
        ConnectProxy.no_proxy?("0:0:0:0:0:0:0:1", 80).should be_true
        ConnectProxy.no_proxy?("[::1]", 80).should be_true
        ConnectProxy.no_proxy?("fd00::5", 80).should be_true
        ConnectProxy.no_proxy?("fd00::6", 80).should be_false
      end
    end

    it "matches IP address ranges" do
      with_no_proxy("10.0.0.0/8,172.30.0.0/16,192.168.1.128/25,fd00::/8,::ffff:0:0/96") do
        ConnectProxy.no_proxy?("10.1.2.3", 80).should be_true
        ConnectProxy.no_proxy?("11.1.2.3", 80).should be_false
        ConnectProxy.no_proxy?("172.30.99.1", 80).should be_true
        ConnectProxy.no_proxy?("172.31.0.1", 80).should be_false
        ConnectProxy.no_proxy?("192.168.1.200", 80).should be_true
        ConnectProxy.no_proxy?("192.168.1.100", 80).should be_false
        ConnectProxy.no_proxy?("fd12:3456::1", 80).should be_true
        ConnectProxy.no_proxy?("fe80::1", 80).should be_false
        ConnectProxy.no_proxy?("::ffff:10.0.0.1", 80).should be_true

        # hostnames are not resolved
        ConnectProxy.no_proxy?("localhost", 80).should be_false
      end
    end

    it "treats IPv4 addresses with leading zeros as hostnames" do
      # the system resolver reads 010.0.0.1 as octal, i.e. 8.0.0.1
      with_no_proxy("10.0.0.0/8,10.0.0.1") do
        ConnectProxy.no_proxy?("010.0.0.1", 80).should be_false
        ConnectProxy.no_proxy?("010.000.000.001", 80).should be_false
        ConnectProxy.no_proxy?("10.0.0.1", 80).should be_true
      end
    end

    it "does not match IP hosts against domain entries" do
      with_no_proxy("1,0.1") do
        ConnectProxy.no_proxy?("10.0.0.1", 80).should be_false
      end
    end

    it "ignores entries with invalid ports" do
      with_no_proxy("intranet:99999999999999999,intranet:0,intranet:+80,[::1]:abc,[::1") do
        ConnectProxy.no_proxy?("intranet", 80).should be_false
        ConnectProxy.no_proxy?("::1", 80).should be_false
      end
    end

    it "ignores malformed entries" do
      with_no_proxy(",, 10.0.0.0/abc, 10.0.0.0/+8, 300.1.1.1, :80, ., *.") do
        ConnectProxy.no_proxy?("10.0.0.1", 80).should be_false
        ConnectProxy.no_proxy?("example.com", 80).should be_false
      end
    end
  end

  it "connects directly to excluded hosts and via the proxy otherwise" do
    server = HTTP::Server.new { |context| context.response.print "ok" }
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield

    begin
      uri = URI.parse("http://127.0.0.1:#{address.port}/")

      with_no_proxy("127.0.0.0/8") do
        count = CONNECTION_COUNT[0]
        ConnectProxy::HTTPClient.new(uri) { |client| client.get("/").body.should eq("ok") }
        ConnectProxy::HTTPClient.new("127.0.0.1", address.port) { |client| client.get("/").body.should eq("ok") }
        CONNECTION_COUNT[0].should eq(count)
      end

      with_no_proxy("example.com") do
        count = CONNECTION_COUNT[0]
        ConnectProxy::HTTPClient.new(uri) { |client| client.get("/").body.should eq("ok") }
        CONNECTION_COUNT[0].should eq(count + 1)
      end
    ensure
      server.close
    end
  end
end
