require "http/client"
require "openssl"
require "uri"
require "base64"
require "socket"
require "compress/gzip"

module Deadfinder
  module HttpClient
    # Redirect hops followed when fetching a *document* (a scan target page or a
    # sitemap). Link status checks deliberately pass 0: there the 30x status is
    # the answer being reported (see `--include30x`).
    MAX_REDIRECTS = 5

    # Raised when a document fetch never reaches a document: the redirect chain
    # loops or outruns its hop budget. The last 30x is not the page, so handing
    # it back made a target stuck in redirects look like a healthy empty one.
    class RedirectError < Exception
    end

    # Headers that must not be replayed to a different origin after a redirect.
    # Mirrors curl's default behaviour: following a redirect off-host with a
    # user-supplied `Authorization`/`Cookie` would leak the credential.
    CROSS_ORIGIN_SENSITIVE_HEADERS = ["Authorization", "Cookie", "Proxy-Authorization"]

    # `--method` values. These select the HTTP method used for a *link status
    # check*; documents (the scan target page, a sitemap) are always fetched
    # with GET because their body is what the caller wants.
    #
    #   auto (default) — send a HEAD first, and re-issue the check as a GET
    #                    whenever that HEAD answer cannot be trusted. "Cannot be
    #                    trusted" means any status >= 400 (which covers the
    #                    405/501 "method not supported" pair, the CDNs and app
    #                    servers that answer HEAD with a 403/404/500 while GET is
    #                    fine, and bot-defense codes such as LinkedIn's 999) as
    #                    well as any status judged dead by the scan policy or
    #                    a HEAD failure after reaching the host.
    #                    A link is therefore never reported dead on the strength
    #                    of a HEAD alone — a GET always confirms it.
    #   head           — HEAD only. Cheapest, but takes the server's HEAD answer
    #                    at face value, so it can produce false positives.
    #   get            — GET only. The pre-2.1 behaviour: always downloads the
    #                    body just to read the status line.
    METHOD_AUTO = "auto"
    METHOD_HEAD = "head"
    METHOD_GET  = "get"

    METHODS = [METHOD_AUTO, METHOD_HEAD, METHOD_GET]

    # In `auto` mode a HEAD response at or above this status is not trusted and
    # is confirmed with a GET before it can be reported.
    HEAD_UNTRUSTED_STATUS = 400

    # Transport failures that mean the host was never reached at all. A GET
    # cannot succeed where the TCP connect timed out, was refused, or the name
    # did not resolve, so `auto` must not spend a second full timeout proving
    # it — that turned one connect timeout per unreachable link into four
    # (HEAD + GET on the first attempt, then one GET per retry). Any *other*
    # failure (a reset mid-response, a read timeout after the connection was
    # established) still earns a GET: those can be HEAD-specific.
    UNREACHABLE_ERRORS = {Socket::ConnectError, Socket::Addrinfo::Error}

    # A scan uses one proxy. Embedded callers may rotate that setting
    # across runs, so avoid retaining each previous URL and its userinfo.
    @@proxy_cache : Tuple(String, URI)?
    @@proxy_cache_mutex = Mutex.new

    # Monotonic clock reads for the pool and the throttle. Wall-clock time is
    # the wrong source here: an NTP step or a DST change would make an idle
    # connection look fresh forever, or a throttle slot unreachable.
    #
    # Crystal 1.21 renamed `Time.monotonic` to `Time.instant` and deprecated the
    # old spelling, but shard.yml still supports 1.19.1 where `Time.instant`
    # does not exist. Pick the available one at compile time rather than force a
    # compiler floor bump for a clock read.
    {% if Time.class.has_method?("instant") %}
      alias MonotonicTime = Time::Instant

      def self.monotonic_now : MonotonicTime
        Time.instant
      end
    {% else %}
      alias MonotonicTime = Time::Span

      def self.monotonic_now : MonotonicTime
        Time.monotonic
      end
    {% end %}

    # Bounded pool of idle keep-alive clients, keyed by origin (plus the
    # connection settings that shape the client, so a differently-configured run
    # can never pick up a client built for the previous one).
    #
    # Borrow/return, not share: `checkout` *removes* the client from the pool,
    # so it is invisible to every other fiber until `checkin` puts it back.
    # That exclusivity is the whole point — Crystal fibers yield on every socket
    # read, so two fibers holding one `HTTP::Client` would interleave their
    # requests on a single connection and read each other's responses.
    class ConnectionPool
      # Idle clients kept per origin. Chosen to sit above the default
      # concurrency (50) so a single-host scan — the case the pool exists for —
      # reuses every worker's connection instead of re-handshaking most of them.
      MAX_IDLE_PER_ORIGIN = 64

      # Idle clients kept across *all* origins. A scan whose links fan out over
      # hundreds of hosts would otherwise retain a few sockets per host and run
      # the process out of file descriptors; past this point the least recently
      # used connection is closed to make room.
      MAX_IDLE_TOTAL = 64

      # Servers close idle keep-alive connections after a few seconds. Handing
      # out one the peer already dropped costs a failed request plus a
      # reconnect, so anything idle longer than this is closed on borrow.
      MAX_IDLE_AGE = 20.seconds

      record Entry, client : HTTP::Client, idle_since : MonotonicTime

      def initialize(@max_idle_age : Time::Span = MAX_IDLE_AGE)
        @next_sweep = HttpClient.monotonic_now + @max_idle_age
        # Per origin, oldest first: entries are appended on check-in and taken
        # from the end, so the front of each bucket is that origin's stalest
        # connection and the natural eviction candidate.
        @idle = {} of String => Array(Entry)
        @total = 0
        @mutex = Mutex.new
      end

      # Returns a client the caller now owns exclusively, or nil when the pool
      # has nothing fresh for this origin.
      def checkout(key : String) : HTTP::Client?
        expired = @mutex.synchronize do
          entries = @idle[key]?
          return nil unless entries

          # Each bucket is ordered by check-in time. If its newest entry
          # expired, the entire bucket can be closed outside the lock.
          if HttpClient.monotonic_now - entries.last.idle_since > @max_idle_age
            @idle.delete(key)
            @total -= entries.size
            entries
          else
            entry = entries.pop
            @total -= 1
            @idle.delete(key) if entries.empty?
            return entry.client
          end
        end
        expired.each { |entry| close_quietly(entry.client) }
        nil
      end

      def checkin(key : String, client : HTTP::Client) : Nil
        stale = nil
        evicted = @mutex.synchronize do
          now = HttpClient.monotonic_now
          if now >= @next_sweep
            stale = expire_idle(now)
            @next_sweep = now + @max_idle_age
          end
          entries = (@idle[key] ||= [] of Entry)
          if entries.size >= MAX_IDLE_PER_ORIGIN
            client
          else
            entries << Entry.new(client, now)
            @total += 1
            # A single check-in can exceed the global cap by at most one.
            take_oldest if @total > MAX_IDLE_TOTAL
          end
        end
        stale.try &.each { |old| close_quietly(old) }
        close_quietly(evicted) if evicted
      end

      # Detach expired clients under the lock, close them outside it.
      private def expire_idle(now : MonotonicTime) : Array(HTTP::Client)
        stale = [] of HTTP::Client
        @idle.reject! do |_, entries|
          while !entries.empty? && now - entries.first.idle_since > @max_idle_age
            stale << entries.shift.client
          end
          entries.empty?
        end
        @total -= stale.size
        stale
      end

      def close_all : Nil
        idle = @mutex.synchronize do
          return if @total.zero?
          previous = @idle
          @idle = {} of String => Array(Entry)
          @total = 0
          previous
        end
        idle.each_value do |entries|
          entries.each { |entry| close_quietly(entry.client) }
        end
      end

      def idle_count(key : String) : Int32
        @mutex.synchronize { @idle[key]?.try(&.size) || 0 }
      end

      def total_idle : Int32
        @mutex.synchronize { @total }
      end

      # Removes and returns the globally least recently used idle client, or nil
      # when nothing is pooled. The caller must already hold the lock.
      private def take_oldest : HTTP::Client?
        oldest_key : String? = nil
        oldest_at : MonotonicTime? = nil

        @idle.each do |candidate_key, entries|
          front = entries.first?
          next unless front
          current = oldest_at
          if current.nil? || front.idle_since < current
            oldest_at = front.idle_since
            oldest_key = candidate_key
          end
        end

        key = oldest_key
        return nil unless key
        entries = @idle[key]
        entry = entries.shift
        @idle.delete(key) if entries.empty?
        @total -= 1
        entry.client
      end

      private def close_quietly(client : HTTP::Client) : Nil
        client.close
      rescue
        # Already closed / reset by the peer; nothing left to clean up.
      end
    end

    # Per-host minimum interval between requests (`--delay`). Keyed by host so a
    # slow or throttled host only ever delays the fibers that are talking to it.
    #
    # A caller claims a slot only when it can start a request. Waiting callers
    # check again after sleeping so they respect any newly applied Retry-After.
    class HostThrottle
      private SWEEP_INTERVAL = 256

      def initialize
        @next_slot = {} of String => MonotonicTime
        @until_sweep = SWEEP_INTERVAL
        @mutex = Mutex.new
        @penalized = false
      end

      def acquire(key : String, delay : Time::Span) : Nil
        loop do
          wait = reserve(key, delay)
          return if wait.zero?
          sleep wait
        end
      end

      # Returns zero after claiming a slot, or the time until a slot may open.
      def reserve(key : String, delay : Time::Span) : Time::Span
        # With no delay or outstanding penalties, skip the clock and lock.
        return Time::Span.zero if delay <= Time::Span.zero && !@penalized

        @mutex.synchronize do
          now = HttpClient.monotonic_now
          slot = @next_slot[key]?
          return slot - now if slot && slot > now

          if delay > Time::Span.zero
            @next_slot[key] = now + delay
            prune_expired(now)
          else
            @next_slot.delete(key)
            @penalized = false if @next_slot.empty?
          end
          Time::Span.zero
        end
      end

      # Pushes a host's next free slot out by `span`, so a `Retry-After` earned
      # by one fiber also holds back every other fiber queued on that host
      # instead of each of them having to collect its own 429 first.
      def penalize(key : String, span : Time::Span) : Nil
        return if span <= Time::Span.zero
        @mutex.synchronize do
          now = HttpClient.monotonic_now
          until_time = now + span
          slot = @next_slot[key]?
          @next_slot[key] = until_time if slot.nil? || slot < until_time
          @penalized = true
          prune_expired(now)
        end
      end

      # Sweep after at least as many writes as there are live origins.
      # This amortizes the scan even if every host has a long delay.
      private def prune_expired(now : MonotonicTime) : Nil
        @until_sweep -= 1
        return unless @until_sweep.zero?
        @next_slot.reject! { |_, deadline| deadline <= now }
        @until_sweep = Math.max(SWEEP_INTERVAL, @next_slot.size)
      end

      def tracked_origins : Int32
        @mutex.synchronize { @next_slot.size }
      end

      def reset : Nil
        @mutex.synchronize do
          # The common no-delay scan never allocated any entries.
          @next_slot = {} of String => MonotonicTime unless @next_slot.empty?
          @until_sweep = SWEEP_INTERVAL
          @penalized = false
        end
      end
    end

    @@pool = ConnectionPool.new
    @@throttle = HostThrottle.new

    def self.pool : ConnectionPool
      @@pool
    end

    def self.throttle : HostThrottle
      @@throttle
    end

    # Drops every pooled connection. Only needed when a process performs several
    # independent runs (specs, embedded usage); a one-shot CLI run just exits.
    def self.close_idle_connections : Nil
      @@pool.close_all
      @@throttle.reset
      @@proxy_cache_mutex.synchronize { @@proxy_cache = nil }
    end

    # Origin identity used for both throttling and pooling: two URLs share a
    # connection only when scheme, host and effective port all match.
    def self.origin_key(uri : URI) : String
      port = uri.port || (uri.scheme == "https" ? 443 : 80)
      "#{uri.scheme}://#{uri.host.try(&.downcase)}:#{port}"
    end

    # Parses a `Retry-After` header in either of its two RFC 9110 forms —
    # delta-seconds ("120") or an HTTP-date ("Wed, 21 Oct 2015 07:28:00 GMT").
    # Returns nil when the header is absent or unparseable, and clamps a past
    # date to zero so a stale header cannot produce a negative sleep.
    def self.parse_retry_after(value : String?) : Time::Span?
      raw = value.try(&.strip)
      return nil if raw.nil? || raw.empty?

      if seconds = raw.to_i?
        return seconds < 0 ? Time::Span.zero : seconds.seconds
      end

      if time = HTTP.parse_time(raw)
        span = time - Time.utc
        return span < Time::Span.zero ? Time::Span.zero : span
      end

      nil
    end

    # Parse "Name: value" header strings. Accepts ":" or ": " as the
    # separator and trims both sides — every request the tool makes (target
    # page, sitemap document, link check) builds its headers here so users
    # don't hit depending-on-which-flag surprises.
    def self.build_headers(raw : Array(String), user_agent : String) : HTTP::Headers
      headers = HTTP::Headers.new
      raw.each do |header|
        name, sep, value = header.partition(':')
        next if sep.empty?
        name = name.strip
        next if name.empty?
        headers[name] = value.strip
      end
      # Honor a user-supplied User-Agent (HTTP::Headers is case-insensitive);
      # only fall back to the default when none was provided.
      headers["User-Agent"] = user_agent unless headers.has_key?("User-Agent")
      headers
    end

    def self.create(uri : URI, options : Options) : HTTP::Client
      # `presence` (not just `nil?`): `file:///etc/hosts` parses to an *empty*
      # host, which passed a nil-check and then tried to connect to ":80".
      host = uri.host.presence
      if host.nil?
        raise ArgumentError.new("missing host - did you include the scheme (http:// or https://)?")
      end
      scheme = uri.scheme
      # Anything other than http/https cannot be fetched here; without this
      # guard `ftp://host/x` was silently requested as plain HTTP on port 80.
      unless scheme == "http" || scheme == "https"
        raise ArgumentError.new("Unsupported URL scheme: #{scheme || "(none)"} (only http and https are supported)")
      end
      use_ssl = scheme == "https"
      return create_direct(host, uri.port, use_ssl, options) unless proxy_configured?(options)

      proxy = resolve_proxy(options.proxy)
      credentials = proxy_credentials(proxy, options)
      proxy_tls = proxy.scheme == "https"
      proxy_port = proxy.port || (proxy_tls ? 443 : 8080)
      if use_ssl
        return create_tunnel(uri, proxy, proxy_port, credentials, options)
      end

      client = create_direct(proxy.host.not_nil!, proxy_port, proxy_tls, options)
      if credentials
        client.before_request { |request| request.headers["Proxy-Authorization"] = credentials }
      end
      client
    end

    # Validate the proxy before the CLI opens an input stream or starts a scan.
    def self.validate_proxy!(options : Options) : Nil
      return unless proxy_configured?(options)
      proxy = resolve_proxy(options.proxy)
      proxy_credentials(proxy, options)
    end

    private def self.proxy_credentials(proxy : URI, options : Options) : String?
      user, password = proxy.user, proxy.password
      unless options.proxy_auth.empty?
        user, separator, password = options.proxy_auth.partition(':')
        raise ArgumentError.new("Proxy authentication requires user:pass") if separator.empty?
      end
      "Basic #{Base64.strict_encode("#{user}:#{password}")}" if user && password
    end

    private def self.create_tunnel(target : URI, proxy : URI, proxy_port : Int32,
                                   credentials : String?, options : Options) : HTTP::Client
      timeout = options.timeout.seconds
      proxy_host = proxy.hostname.not_nil!
      socket = TCPSocket.new(proxy_host, proxy_port, dns_timeout: timeout, connect_timeout: timeout)
      transport : IO = socket

      begin
        socket.read_timeout = timeout
        socket.write_timeout = timeout
        proxy_tls = proxy.scheme == "https"
        if proxy_tls
          transport = OpenSSL::SSL::Socket::Client.new(socket, context: ssl_context(options),
            hostname: proxy_host.rchop('.'), sync_close: true)
        end

        host = target.host.not_nil!
        port = target.port || 443
        authority = "#{host}:#{port}"
        headers = HTTP::Headers{"Host" => authority}
        headers["Proxy-Authorization"] = credentials if credentials
        HTTP::Request.new("CONNECT", authority, headers).to_io(transport)
        transport.flush

        response = HTTP::Client::Response.from_io(transport, ignore_body: true)
        while response.status.informational? && response.status_code != 101
          response = HTTP::Client::Response.from_io(transport, ignore_body: true)
        end
        unless response.status.success?
          raise IO::Error.new("Proxy CONNECT to #{authority} failed: HTTP #{response.status_code}")
        end

        # Closing the origin TLS stream must also close the proxy transport and
        # the TCP socket underneath it. Tunnel connections are never pooled.
        tls_socket = OpenSSL::SSL::Socket::Client.new(transport, context: ssl_context(options, nested: proxy_tls),
          hostname: target.hostname.not_nil!.rchop('.'), sync_close: true)
        HTTP::Client.new(io: tls_socket, host: host, port: port)
      rescue ex
        close_quietly(transport)
        raise ex
      end
    end

    def self.proxy_configured?(options : Options) : Bool
      !options.proxy.empty?
    end

    # Request-line target for `uri`: an absolute URI when talking plain HTTP to
    # a forward proxy, an origin-form path otherwise.
    def self.request_path(uri : URI, options : Options) : String
      path = uri.path.presence || "/"
      query = uri.query
      target = if proxy_configured?(options) && uri.scheme == "http"
                 String.build do |io|
                   io << "http://" << uri.host
                   io << ':' << uri.port if uri.port
                   io << path
                   io << '?' << query if query
                 end
               elsif query
                 "#{path}?#{query}"
               else
                 path
               end
      return target if target.each_byte.all? { |byte| 0x21 <= byte < 0x7F }

      # Crystal 1.22+ rejects a request target holding raw non-ASCII or control
      # bytes (a link to `/한글.html` was never checked), so percent-encode them
      # the way a browser does. `%XX` escapes and reserved characters stay as-is.
      String.build { |io| URI.encode(target, io) { |byte| 0x21 <= byte < 0x7F } }
    end

    # Runs a single link status check against `uri`, honoring `--method`.
    # Redirects are never followed here: the 30x status is itself the reported
    # result (`--include30x`). The runner opts out of retaining GET bodies.
    #
    # `force_get` is set by the retry loop once an attempt for this URL has
    # already failed at the transport level: the HEAD probe has nothing left to
    # prove there, and re-running it would make every retry of an unreachable
    # host pay two connect timeouts instead of one.
    def self.check(uri : URI, options : Options, headers : HTTP::Headers,
                   force_get : Bool = false, *, discard_body : Bool = false) : HTTP::Client::Response
      policy = discard_body ? BodyPolicy::Discard : BodyPolicy::Keep
      case options.http_method
      when METHOD_GET
        request_once(uri, options, headers, "GET", policy)
      when METHOD_HEAD
        request_once(uri, options, headers, "HEAD")
      else
        return request_once(uri, options, headers, "GET", policy) if force_get

        # `auto`: HEAD first, GET whenever the HEAD answer is untrustworthy —
        # see METHOD_AUTO for why a HEAD is never allowed to condemn a link.
        head_response = begin
          request_once(uri, options, headers, "HEAD")
        rescue ex
          # The host was never reached, so there is nothing a GET could add and
          # a great deal of time it could waste. Propagate; the caller's retry
          # loop already re-attempts with GET (see `force_get`).
          # Crystal also uses IO::TimeoutError for both connect and read
          # timeouts. Its socket backends identify connect timeouts by name.
          raise ex if UNREACHABLE_ERRORS.includes?(ex.class) ||
                      (ex.is_a?(IO::TimeoutError) && ex.message.try(&.downcase) == "connect timed out")
          # Anything else told us nothing about the *link*, only about HEAD, so
          # this is not yet a failure to report.
          Deadfinder::Logger.debug { "HEAD failed for #{uri} (#{ex.message}); confirming with GET" }
          nil
        end

        if head_response && head_response.status_code < HEAD_UNTRUSTED_STATUS &&
           !options.dead_status?(head_response.status_code)
          head_response
        else
          request_once(uri, options, headers, "GET", policy)
        end
      end
    end

    # Fetches `uri` with `method` and returns the response together with the URI
    # it was finally served from. `max_redirects` hops of 30x `Location` are
    # followed; with the default of 0 the redirect response itself is returned
    # untouched. A caller that does follow redirects wants the document behind
    # them, so a chain that loops or is still redirecting once the hops are
    # spent raises `RedirectError` instead of returning a 30x as if it were one.
    #
    # Callers need the final URI because relative links (and relative sitemap
    # `<loc>` entries) must resolve against the post-redirect location, not
    # against the address the user originally typed.
    def self.fetch(uri : URI, options : Options, headers : HTTP::Headers,
                   max_redirects : Int32 = 0,
                   method : String = "GET", *, retry_pending : Bool = false, sitemap : Bool = false) : {HTTP::Client::Response, URI}
      current = uri
      current_headers = headers
      seen : Set(String)? = nil
      hops = 0

      document = DocumentPolicy.new(retry_pending, sitemap) if max_redirects > 0
      loop do
        response = request_once(current, options, current_headers, method, document || BodyPolicy::Keep)
        next_uri = document.try &.destination
        return {response, current} unless next_uri

        # Stop on a redirect loop rather than burning every remaining hop.
        seen ||= Set{current.to_s}
        unless seen.add?(next_uri.to_s)
          raise RedirectError.new("redirect loop at #{next_uri}")
        end
        raise RedirectError.new("too many redirects (more than #{max_redirects})") if hops >= max_redirects

        current_headers = strip_cross_origin_headers(current_headers, current, next_uri)
        current = next_uri
        hops += 1
      end
    end

    # The body reader and the redirect loop must agree on which responses
    # are terminal. A malformed or unsupported Location still has a body
    # that the caller may need to scan.
    private class DocumentPolicy
      getter destination : URI?

      def initialize(@retry_pending : Bool, @sitemap : Bool)
      end

      def keep_body?(current : URI, response : HTTP::Client::Response) : Bool
        @destination = redirect_destination(current, response)
        # Sitemaps only parse successful documents. Ordinary scan targets
        # can contain links even on an error page.
        return false if @sitemap && !response.status.success?
        return false if @retry_pending && HttpClient.transient_status?(response.status_code)
        @destination.nil?
      end

      private def redirect_destination(current : URI, response : HTTP::Client::Response) : URI?
        return unless response.status.redirection?
        location = response.headers["Location"]?.try(&.strip).presence
        return unless location
        destination = current.resolve(location)
        return unless destination.scheme == "http" || destination.scheme == "https"
        destination if destination.host.presence
      rescue
        nil
      end
    end

    # Keep the streaming decision and the retry loop on the same policy.
    def self.transient_status?(status : Int32) : Bool
      status == 429 || (500..599).includes?(status)
    end

    private enum BodyPolicy
      Keep
      Discard
      Anchor
    end

    # Only a successful HTML representation can answer fragment checks.
    # Keep returning the status so callers can distinguish transient errors.
    def self.fetch_for_anchors(uri : URI, options : Options, headers : HTTP::Headers) : {Int32, String?}
      response = anchor_response(uri, options, headers)
      {response.status_code, html_document?(response) ? response.body : nil}
    end

    def self.anchor_response(uri : URI, options : Options, headers : HTTP::Headers) : HTTP::Client::Response
      request_once(uri, options, headers, "GET", BodyPolicy::Anchor)
    end

    def self.html_document?(response : HTTP::Client::Response) : Bool
      return false unless response.status.success?
      media_type = response.headers["Content-Type"]?.try { |value| value.partition(';').first.strip.downcase }
      media_type.in?("text/html", "application/xhtml+xml")
    end

    # Claims the host slot with a permit in hand so busy connections cannot
    # bunch up scheduled requests. Releases the permit before any throttle wait.
    private def self.request_once(uri : URI, options : Options,
                                  headers : HTTP::Headers, method : String, policy : BodyPolicy | DocumentPolicy = BodyPolicy::Keep) : HTTP::Client::Response
      key = origin_key(uri)
      delay = options.delay.milliseconds
      permits = Runner.permits(options.concurrency)

      loop do
        wait = permits.acquire do
          remaining = @@throttle.reserve(key, delay)
          next remaining unless remaining.zero?

          response = execute_request(uri, options, headers, method, key, policy)
          if response.status_code.in?(429, 503) && (retry_after = parse_retry_after(response.headers["Retry-After"]?))
            @@throttle.penalize(key, Math.min(retry_after, options.timeout.seconds))
          end
          return response
        end
        sleep wait
      end
    end

    private def self.execute_request(uri : URI, options : Options, headers : HTTP::Headers,
                                     method : String, origin : String, policy : BodyPolicy | DocumentPolicy) : HTTP::Client::Response
      # Only plain direct connections are pooled. With a proxy configured the
      # HTTPS path builds a client on top of a hand-rolled CONNECT tunnel whose
      # lifecycle this pool does not model, and the HTTP path aims every client
      # at the proxy rather than at the origin the pool is keyed by — so both
      # are left to the old create-and-close behaviour. Correctness over
      # coverage.
      # Include the connection settings so a differently configured scan
      # cannot borrow a client with the wrong timeouts or TLS verification.
      pool_key = proxy_configured?(options) ? nil : "#{origin}|t=#{options.timeout}|k=#{options.insecure}"

      client = pool_key.try { |k| @@pool.checkout(k) } || create(uri, options)

      begin
        request = HTTP::Request.new(method, request_path(uri, options), headers)
        if proxy_configured?(options) && !request.headers.has_key?("Host")
          host = uri.host.not_nil!
          request.headers["Host"] = (port = uri.port) ? "#{host}:#{port}" : host
        end
        response = if policy == BodyPolicy::Keep
                     client.exec(request)
                   else
                     # Drain before returning a keep-alive client to the pool.
                     # A read error still closes the client and reaches retries.
                     client.exec(request) do |res|
                       keep = policy.is_a?(DocumentPolicy) ? policy.keep_body?(uri, res) : policy.anchor? && html_document?(res)
                       if keep
                         res.consume_body_io
                         res
                       else
                         res.body_io?.try &.skip_to_end
                         HTTP::Client::Response.new(res.status, headers: res.headers,
                           status_message: res.status_message, version: res.version)
                       end
                     end
                   end
      rescue ex
        # The connection may be half-written or half-read; reusing it would
        # desynchronize the next response, so it never goes back to the pool.
        # A peer that closed an idle keep-alive socket needs no handling here:
        # `HTTP::Client#exec` reconnects transparently in that case.
        close_quietly(client)
        raise ex
      end

      if pool_key && response.keep_alive?
        @@pool.checkin(pool_key, client)
      else
        # Unpooled, or `Connection: close` — the server is done with this socket.
        close_quietly(client)
      end

      response
    end

    private def self.close_quietly(connection : HTTP::Client | IO) : Nil
      connection.close
    rescue
      # Already closed or reset by the peer.
    end

    # Sitemaps are routinely published gzipped (`sitemap.xml.gz`). When the file
    # is served as an opaque `application/gzip` body there is no
    # `Content-Encoding` for HTTP::Client to transparently undo, so detect the
    # gzip magic bytes and inflate here. Returns the body unchanged when it is
    # not gzip, or when it cannot be inflated.
    def self.decompress_if_gzip(body : String) : String
      bytes = body.to_slice
      return body unless bytes.size >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b

      begin
        Compress::Gzip::Reader.open(IO::Memory.new(bytes)) do |gz|
          gz.gets_to_end
        end
      rescue ex
        Deadfinder::Logger.debug { "Gzip decompression failed: #{ex.message}" }
        body
      end
    end

    private def self.strip_cross_origin_headers(headers : HTTP::Headers, from : URI, to : URI) : HTTP::Headers
      return headers unless CROSS_ORIGIN_SENSITIVE_HEADERS.any? { |name| headers.has_key?(name) }
      return headers if origin_key(from) == origin_key(to)

      # Build a fresh instance rather than duplicating: HTTP::Headers is a
      # struct wrapping a Hash, so `dup` would share that Hash and deleting
      # from the copy would strip the caller's headers too.
      stripped = HTTP::Headers.new
      headers.each do |name, values|
        next if CROSS_ORIGIN_SENSITIVE_HEADERS.any? { |sensitive| name.compare(sensitive, case_insensitive: true) == 0 }
        values.each { |value| stripped.add(name, value) }
      end
      stripped
    end

    private def self.create_direct(host : String, port : Int32?, use_ssl : Bool, options : Options) : HTTP::Client
      client = HTTP::Client.new(host, port: port, tls: use_ssl ? ssl_context(options) : nil)
      client.read_timeout = options.timeout.seconds
      client.connect_timeout = options.timeout.seconds
      client
    end

    private def self.resolve_proxy(proxy_str : String) : URI
      @@proxy_cache_mutex.synchronize do
        if cached = @@proxy_cache
          return cached.last if cached.first == proxy_str
        end
        # Bare proxy hostnames and host:port keep the HTTP defaults.
        normalized = proxy_str.includes?("://") ? proxy_str : "http://#{proxy_str}"
        uri = begin
          URI.parse(normalized)
        rescue URI::Error | ArgumentError
          # A proxy URL can contain credentials, so leave it out of errors.
          raise ArgumentError.new("Invalid proxy URL")
        end
        unless uri.scheme.in?("http", "https")
          raise ArgumentError.new("Unsupported proxy scheme (only http and https proxies are supported)")
        end
        raise ArgumentError.new("Invalid proxy URL: missing host") unless uri.hostname.presence
        if (port = uri.port) && !port.in?(1..65535)
          raise ArgumentError.new("Invalid proxy URL: port must be between 1 and 65535")
        end
        @@proxy_cache = {proxy_str, uri}
        uri
      end
    end

    # Reuse contexts across connections to avoid reloading the system CA bundle.
    # SNI and hostname verification are set per connection on the SSL object.
    @@ssl_contexts = {} of {Bool, Bool} => OpenSSL::SSL::Context::Client
    @@ssl_context_mutex = Mutex.new

    private def self.ssl_context(options : Options, *, nested : Bool = false) : OpenSSL::SSL::Context::Client
      @@ssl_context_mutex.synchronize do
        @@ssl_contexts[{options.insecure, nested}] ||= begin
          ctx = OpenSSL::SSL::Context::Client.new
          ctx.verify_mode = options.insecure ? OpenSSL::SSL::VerifyMode::NONE : OpenSSL::SSL::VerifyMode::PEER
          {% if OpenSSL::SSL::Options.has_constant?(:ENABLE_KTLS) %}
            # The inner connection reads from another TLS stream. Kernel TLS
            # expects a raw TCP socket and cannot run on that transport.
            ctx.remove_options(OpenSSL::SSL::Options::ENABLE_KTLS) if nested
          {% end %}
          ctx
        end
      end
    end
  end
end
