# frozen_string_literal: true

require 'json'
require 'open3'
require 'openssl'
require 'socket'
require 'tempfile'

# Exercise HTTPS over an HTTPS proxy with real sockets. Both the proxy and the
# origin use a temporary localhost certificate trusted only by the tested
# process, so this also checks that the nested TLS path verifies certificates.
def https_proxy_roundtrip(bin)
  key = OpenSSL::PKey::RSA.new(2048)
  cert = OpenSSL::X509::Certificate.new
  cert.version = 2
  cert.serial = 1
  cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
  cert.public_key = key.public_key
  cert.not_before = Time.now - 60
  cert.not_after = Time.now + 3600
  factory = OpenSSL::X509::ExtensionFactory.new
  factory.subject_certificate = factory.issuer_certificate = cert
  cert.add_extension(factory.create_extension('subjectAltName', 'IP:127.0.0.1'))
  cert.sign(key, OpenSSL::Digest.new('SHA256'))

  context = OpenSSL::SSL::SSLContext.new
  context.cert = cert
  context.key = key
  proxy_listener = TCPServer.new('127.0.0.1', 0)
  origin_listener = TCPServer.new('127.0.0.1', 0)
  origin_port = origin_listener.addr[1]
  proxy_port = proxy_listener.addr[1]

  origin = Thread.new do
    tls = OpenSSL::SSL::SSLServer.new(origin_listener, context).accept
    request = tls.gets
    while (line = tls.gets) && line != "\r\n"
      # Drain the request headers.
    end
    raise 'unexpected request at the TLS origin' unless request == "GET /page HTTP/1.1\r\n"

    tls.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  ensure
    tls&.close
  end

  proxy = Thread.new do
    tls = OpenSSL::SSL::SSLServer.new(proxy_listener, context).accept
    raise 'unexpected CONNECT target' unless tls.gets == "CONNECT 127.0.0.1:#{origin_port} HTTP/1.1\r\n"
    while (line = tls.gets) && line != "\r\n"
      # Drain the request headers.
    end
    upstream = TCPSocket.new('127.0.0.1', origin_port)
    tls.write("HTTP/1.1 200 Connection Established\r\n\r\n")

    peers = { tls => upstream, upstream => tls }
    loop do
      readable = tls.pending.positive? ? [tls] : IO.select(peers.keys, nil, nil, 5)&.first
      break unless readable

      readable.each { |source| peers.fetch(source).write(source.readpartial(16_384)) }
    end
  rescue EOFError, Errno::EPIPE
    # One side closed the tunnel.
  ensure
    upstream&.close
    tls&.close
  end

  Tempfile.create('deadfinder-proxy-ca') do |ca|
    ca.write(cert.to_pem)
    ca.flush
    stdout, stderr, status = Open3.capture3(
      { 'SSL_CERT_FILE' => ca.path },
      bin, 'url', "https://127.0.0.1:#{origin_port}/page", '--proxy', "https://127.0.0.1:#{proxy_port}",
      '-s', '-o', '-', '--fail-on-dead', '--timeout=2', '--retry=0'
    )
    passed = status.success? && JSON.parse(stdout).empty? && !!origin.join(3)
    warn "FAIL: HTTPS proxy tunnel — exit #{status.exitstatus}\n#{stdout}#{stderr}" unless passed
    passed
  end
ensure
  [proxy, origin].compact.each { |thread| thread.kill if thread.alive? }
  proxy_listener&.close
  origin_listener&.close
end
