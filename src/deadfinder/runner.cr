require "http/client"
require "wait_group"
require "uri"
require "lexbor"

module Deadfinder
  # Keep a counter instead of preallocating a channel slot for every
  # requested permit. A negative balance counts blocked borrowers. Each
  # release with a waiter hands over exactly one slot via the channel.
  class RequestPermits
    getter size : Int32

    def initialize(size : Int32)
      @size = Math.max(size, 1)
      @available = Atomic(Int32).new(@size)
      @handoff = Channel(Nil).new
    end

    def acquire(&)
      # Atomic arithmetic returns the balance before the change.
      @handoff.receive if @available.sub(1) <= 0
      begin
        yield
      ensure
        @handoff.send(nil) if @available.add(1) < 0
      end
    end
  end

  # Runs `block` over `items` (an Array or Hash; never nil items) on at most
  # `limit` fibers and returns once every item has been handled. The block
  # should handle expected failures. Unexpected callback errors are logged
  # per job so that later items are not stranded.
  #
  # Workers log on the caller's behalf, so they inherit its log buffer (nil
  # unless several targets are being scanned at once) and their lines land
  # inside the caller's block instead of racing straight to the sink.
  def self.each_concurrently(items : Enumerable(T), limit : Int32, &block : T ->) : Nil forall T
    workers = Math.min(Math.max(limit, 1), items.size)
    return if workers < 1
    if workers == 1
      items.each { |item| run_job(item, block) }
      return
    end

    # Pull from the collection directly. A separate producer could remain
    # blocked on a full jobs channel after all the consumers had exited.
    # The caller is the first worker. Each worker schedules at most one
    # successor after finding work. On a fully cached page the caller can
    # drain the queue before that successor starts, avoiding idle fibers.
    group = WaitGroup.new
    drain_jobs(items.each, Mutex.new, group, workers, block)
    group.wait
  end

  private def self.drain_jobs(jobs : Iterator(T), lock : Mutex, group : WaitGroup,
                              workers : Int32, block : T ->) : Nil forall T
    item = lock.synchronize { jobs.next }
    return if item.is_a?(Iterator::Stop)

    if workers > 1
      buffer = Deadfinder::Logger.current_buffer
      group.spawn do
        Deadfinder::Logger.with_buffer(buffer) do
          drain_jobs(jobs, lock, group, workers - 1, block)
        end
      end
    end

    until item.is_a?(Iterator::Stop)
      run_job(item, block)
      item = lock.synchronize { jobs.next }
    end
  end

  private def self.run_job(item : T, block : T ->) : Nil forall T
    block.call(item)
  rescue ex
    Deadfinder::Logger.error "Worker failed: #{ex}"
  end

  class Runner
    LINK_SELECTORS = {
      "anchor" => {"a", "href"},
      "script" => {"script", "src"},
      "link"   => {"link", "href"},
      "iframe" => {"iframe", "src"},
      "form"   => {"form", "action"},
      "object" => {"object", "data"},
      "embed"  => {"embed", "src"},
      # Images and media. A broken <img> is one of the most common dead links
      # on a real site, yet none of these resources were visible at all before.
      # <source> covers all three of its parents (<picture>, <video>, <audio>).
      "image"        => {"img", "src"},
      "source"       => {"source", "src"},
      "video"        => {"video", "src"},
      "video-poster" => {"video", "poster"},
      "audio"        => {"audio", "src"},
      "track"        => {"track", "src"},
      "area"         => {"area", "href"},
    }

    # `srcset` holds a *list* of candidates with optional descriptors
    # (`img-480.png 480w, img-2x.png 2x`), so it is expanded by `parse_srcset`
    # rather than read verbatim like the single-URL attributes above.
    SRCSET_SELECTORS = {
      "image-srcset"  => {"img", "srcset"},
      "source-srcset" => {"source", "srcset"},
    }

    ALL_SELECTORS = LINK_SELECTORS.merge(SRCSET_SELECTORS)
    private LINK_TAGS     = (ALL_SELECTORS.values.map(&.first).uniq << "base").join(", ")
    private BY_TAG        = ALL_SELECTORS.group_by do |_, (tag, _)|
      Lexbor::Utils::TagConverter.string_to_id(tag)
    end

    # Fragments that address the top of the document rather than an element.
    # `#` (empty) and `#top` are valid by definition (HTML spec, "scroll to the
    # fragment"), so `--check-anchors` must never report them as broken.
    TOP_FRAGMENT = "top"

    # Sentinel stored in the status cache when a URL could not be fetched
    # (connection refused, timeout, TLS failure, …). Real HTTP status codes are
    # always >= 0, so -1 unambiguously marks a connection error.
    ERROR_STATUS = -1

    # Share immutable labels for known statuses without retaining arbitrary
    # nonstandard codes supplied by servers or embedded callers.
    private STATUS_LABELS = HTTP::Status.values.to_h { |status| {status.code, status.code.to_s} }

    def self.status_label(status : Int32) : String
      return "error" if status == ERROR_STATUS
      STATUS_LABELS[status]? || status.to_s
    end

    # Global cap on concurrent HTTP requests, shared by every target in flight.
    # Target-level concurrency multiplies the number of fibers that *want* to
    # make a request; it must not multiply the number that actually do — ten
    # targets times fifty workers is 500 sockets aimed at one host, which is a
    # self-inflicted DoS rather than throughput. So `-c` means "requests in
    # flight anywhere in the run", and target concurrency rides on top of that
    # fixed budget instead of multiplying it.
    @@permits = RequestPermits.new(1)

    # Requests currently being made, keyed by URL. See `resolve_status`.
    @@inflight = {} of String => Channel(Nil)?
    @@anchor_inflight = {} of String => Channel(Nil)?
    @@shared_mutex = Mutex.new

    # Fragment names per document, read at most once per run however many
    # targets link to it (`--check-anchors`). nil is a result too: a document
    # that is not HTML or answered 4xx is not asked again. A transient failure
    # (exception, 429, 5xx) is not stored, so the next target re-reads it.
    # See `anchor_ids`.
    @@anchor_ids = {} of String => Set(String)?

    # Sized lazily from the run's `-c`. `Runner` is instantiated in several
    # places (and per target on some paths), so the budget cannot live on an
    # instance — every target has to draw from the same pool for the cap to mean
    # anything.
    def self.permits(size : Int32) : RequestPermits
      size = Math.max(size, 1)
      @@shared_mutex.synchronize do
        permits = @@permits
        return permits if permits.size == size
        @@permits = RequestPermits.new(size)
      end
    end

    # Drops any in-flight bookkeeping left over from a previous run. Only
    # relevant to back-to-back runs in one process (tests, embedded usage).
    def self.reset_shared_state : Nil
      @@shared_mutex.synchronize do
        {@@inflight, @@anchor_inflight}.each do |pending|
          pending.each_value { |waiters| waiters.try &.close }
          pending.clear
        end
        @@anchor_ids = {} of String => Set(String)? unless @@anchor_ids.empty?
      end
    end

    # Called under @@shared_mutex after checking the corresponding cache.
    # An absent key is unclaimed, nil marks an owner with no waiters.
    private def claim_request(pending : Hash(String, Channel(Nil)?), key : String) : Channel(Nil)?
      if pending.has_key?(key)
        pending[key] ||= Channel(Nil).new
      else
        pending[key] = nil
      end
    end

    # First backoff step for `--retry`. Doubles per attempt (200ms, 400ms,
    # 800ms, …) and is jittered, so a burst of workers that all trip the same
    # rate limiter does not come back in lockstep and trip it again.
    RETRY_BASE_DELAY = 200.milliseconds

    # Fraction of the computed backoff that jitter may add or remove.
    RETRY_JITTER = 0.25

    def run(target : String, options : Options,
            output : Hash(String, Array(String)),
            coverage_data : Hash(String, TargetCoverage),
            status_cache : Hash(String, Int32),
            mutex : Mutex)
      Deadfinder::Logger.apply_options(options)

      status, links = load_page(target, options)
      grouped, own_anchors, own_ids = links

      # At most one worker per request: with several targets in flight the
      # fiber count is multiplied by the number of targets, and a page with
      # three links has no use for fifty idle fibers. (Fewer workers than `-c`
      # costs nothing: the global permit pool bounds concurrency.)
      Deadfinder.each_concurrently(grouped, options.concurrency) do |(request, linked_urls)|
        check_request(request, linked_urls, target, options, output, coverage_data, status_cache, mutex)
      end

      # Fragment targets are verified in a second, opt-in pass so the default
      # path never pays for reading a response body. It reuses `grouped`, so a
      # document that many fragments point at is still opened only once.
      verify_anchors(target, grouped, options, output, coverage_data, status_cache, mutex) if options.check_anchors

      # Same-page fragments count like any other checked link, under the status
      # the page itself answered with, so coverage stays `total ==
      # sum(status_counts)` with them in it.
      unless own_anchors.empty?
        if options.verbose && !Deadfinder::Logger.silent?
          own_anchors.each { |url, _| Deadfinder::Logger.verbose_ok "[#{status}] #{url}" }
        end
        if options.coverage
          mutex.synchronize do
            entry = (coverage_data[target] ||= TargetCoverage.new)
            entry.record(Runner.status_label(status), own_anchors.size, dead: false)
          end
        end
      end
      if own_ids
        report_missing_anchors(own_ids, own_anchors, target, options, output, coverage_data, mutex)
      end

      # A slow log sink must not hold up updates from unrelated targets.
      if options.coverage && !Deadfinder::Logger.silent?
        counts = mutex.synchronize do
          coverage_data[target]?.try { |data| {data.dead, data.total} }
        end
        if counts && counts.last > 0
          dead, total = counts
          percentage = ((dead.to_f / total) * 100).round(2)
          Deadfinder::Logger.sub_info "Coverage: #{dead}/#{total} URLs are dead links (#{percentage}%)"
        end
      end

      Deadfinder::Logger.sub_complete "Task completed"
    rescue ex
      Deadfinder::Logger.error "[#{ex}] #{target}" unless Deadfinder::Logger.silent?
    end

    # Keep the response body off the worker's stack during link checks.
    # An embedded caller may scan many large documents concurrently.
    private def load_page(target : String, options : Options)
      headers = HttpClient.build_headers(options.headers, options.user_agent)

      uri = URI.parse(target)
      # Follow redirects for the page itself: a target that moves (http -> https,
      # / -> /index.html, an apex -> www hop) would otherwise be parsed as an
      # empty redirect body and silently report zero links.
      #
      # The page fetch counts against the same global budget as the link checks
      # below; otherwise `--target-concurrency` would quietly add one extra
      # in-flight request per target on top of `-c`. It is also retried like
      # one: a single 503 on the page must not write off every link on it.
      response, final_uri = begin
        fetch_document(uri, options, headers)
      rescue ex
        # A target we cannot reach at all is itself a finding, not just a log
        # line: without this a URL list whose entries all refuse connections
        # reported an empty result. Re-raised so the rescue below still logs it.
        Deadfinder.record_dead_target(target, ERROR_STATUS, options)
        raise ex
      end

      # Same reasoning as above for a target that answers but answers badly.
      # Judged by the link policy, so `--accept-status 403` keeps a 403 target
      # quiet and `--dead-status 200` flags a soft-404 target.
      if options.dead_status?(response.status_code)
        unless Deadfinder::Logger.silent?
          Deadfinder::Logger.error "Target page returned HTTP #{response.status_code} (links below, if any, come from that response): #{target}"
        end
        Deadfinder.record_dead_target(target, response.status_code, options)
      end

      {response.status_code, prepare_links(response, final_uri, options)}
    end

    # Keep only copied URLs and any local IDs after parsing. No Lexbor nodes
    # may escape this scope because the native document is released here.
    private def prepare_links(response : HTTP::Client::Response, final_uri : URI, options : Options)
      # A tag cannot start without a literal '<', even in malformed HTML.
      unless response.body.includes?('<')
        empty = {} of String => Array(String)
        filter_links(empty, options.match, ignore: false)
        filter_links(empty, options.ignore, ignore: true)
        Deadfinder::Logger.sub_info "Discovered 0 URLs on this page, nothing to check."
        return {empty, [] of Tuple(String, String), nil}
      end

      page = Lexbor::Parser.new(response.body)
      links, base_href = extract_links(page)

      filter_links(links, options.match, ignore: false)
      filter_links(links, options.ignore, ignore: true)

      all_links = Set(String).new
      # Discovery and logging follow selector order, independent of the DOM.
      ALL_SELECTORS.each_key do |type|
        if urls = links[type]?
          all_links.concat(urls)
        end
      end
      unless Deadfinder::Logger.silent?
        total_links_count = all_links.size
        link_info = ALL_SELECTORS.keys.compact_map { |type|
          if (urls = links[type]?) && !urls.empty?
            "#{type}:#{urls.size}"
          end
        }.join(" / ")
        if link_info.empty?
          # Say so explicitly: silence here used to be indistinguishable from a
          # page that was fetched but never parsed.
          Deadfinder::Logger.sub_info "Discovered 0 URLs on this page, nothing to check."
        else
          Deadfinder::Logger.sub_info "Discovered #{total_links_count} URLs, currently checking them. [#{link_info}]"
        end
      end

      # Relative links resolve against `<base href>` when the document declares
      # one, and otherwise against the URL the page was *finally* served from
      # (which differs from `target` whenever the request was redirected).
      base_url = base_href.try { |href| Deadfinder.generate_url(href, final_uri) }
      # An invalid base must not prevent absolute links from being checked.
      base = if base_url
               URI.parse(base_url) rescue base_url
             else
               final_uri
             end
      fragments = [] of String if options.check_anchors

      # Fragment-only references resolve against the document base too, which
      # can be a different page. Keep local fragments that can be verified
      # against the response we already fetched.
      own_document : String? = nil
      own_request : String? = nil
      if fragments
        final_url = final_uri.to_s
        final_document = document_url(final_url)
        doc_url = base_url ? document_url(base_url) : final_document
        verifiable = response.status.success? && !options.dead_status?(response.status_code)
        if verifiable
          own_document = final_document
          own_request = request_url(final_url)
        end
      end

      # Group by the URL that is actually requested. A fragment is a client-side
      # anchor and is never transmitted, so `/guide#install` and `/guide#usage`
      # are one request while both still appear in the report. Grouping keeps
      # this target's workers off each other's toes; collisions with *other*
      # targets are handled by the in-flight registry in `resolve_status`.
      grouped = {} of String => Array(String)
      own_anchors = [] of Tuple(String, String)
      variants = Set(String).new
      all_links.each do |raw|
        node = Deadfinder.clean_link(raw)
        if node.starts_with?('#')
          fragments.try &.push(node)
          next
        end
        next unless url = Deadfinder.resolve_link(node, base)
        request = request_url(url)
        if request == url
          # The group key deduplicates ordinary links. A bare URL that
          # follows a fragment belongs later in the same group, once.
          urls = grouped[request] ||= [url]
          urls << url if urls.first != url && variants.add?(url)
        elsif variants.add?(url)
          if (request == own_document || request == own_request) && (fragment = checkable_fragment(url))
            own_anchors << {url, fragment}
          else
            (grouped[request] ||= [] of String) << url
          end
        end
      end

      # Fragment-only references follow explicit URLs in discovery order.
      # When the base belongs to this page we already know the document,
      # so no request URL needs to be sliced or looked up a second time.
      if fragments && doc_url
        fragments.each do |node|
          url = doc_url + node
          next unless variants.add?(url)
          if doc_url == final_document
            if own_document && (fragment = checkable_fragment(node))
              own_anchors << {url, fragment}
            end
          else
            (grouped[doc_url] ||= [] of String) << url
          end
        end
      end

      own_ids = element_ids(page) unless own_anchors.empty?
      {grouped, own_anchors, own_ids}
    ensure
      page.try &.free
    end

    def check_request(request : String, linked_urls : Array(String),
                      target : String, options : Options,
                      output : Hash(String, Array(String)),
                      coverage_data : Hash(String, TargetCoverage),
                      status_cache : Hash(String, Int32),
                      mutex : Mutex) : Nil
      status_code = resolve_status(request, linked_urls, status_cache, mutex, options)
      # One request, but every link that pointed at it is recorded, so
      # fragment variants are neither lost nor re-fetched.
      return if linked_urls.empty?
      failed = status_code == ERROR_STATUS
      dead = failed || options.dead_status?(status_code)
      unless failed || Deadfinder::Logger.silent?
        if dead
          linked_urls.each { |url| Deadfinder::Logger.found "[#{status_code}] #{url}" }
        elsif options.verbose
          linked_urls.each { |url| Deadfinder::Logger.verbose_ok "[#{status_code}] #{url}" }
        end
      end
      return unless dead || options.coverage

      mutex.synchronize do
        (output[target] ||= [] of String).concat(linked_urls) if dead
        if options.coverage
          entry = (coverage_data[target] ||= TargetCoverage.new)
          entry.record(Runner.status_label(status_code), linked_urls.size, dead: dead)
        end
      end
    rescue ex
      # A recording/logging failure (e.g. a broken STDOUT pipe under
      # `... | head`) must never kill the worker fiber — it would stop
      # draining the queue and the target would never finish.
      Deadfinder::Logger.verbose "[record failed: #{ex}] #{request}" if options.verbose && !Deadfinder::Logger.silent?
    end

    # Returns the HTTP status for `url`, fetching it at most once across the
    # entire run. Subsequent references (including from other pages) reuse the
    # cached status, so every page that links to the URL is still attributed it
    # without paying for a second network request. `ERROR_STATUS` marks a
    # connection failure.
    #
    # The cache alone is not enough once targets run concurrently. This used to
    # lean on "within a single target run resolved URLs are unique, so no two
    # workers ever fetch the same URL at once" — an invariant that dies the
    # moment two targets are in flight, because two pages linking to the same
    # URL would both miss the cache and both issue a request before either
    # wrote the result. So a requester publishes an in-flight entry for the URL
    # before fetching; anyone arriving in that window waits on it (holding no
    # permit, so it costs nothing from the request budget) and then re-reads the
    # cache instead of duplicating the request.
    #
    # Only the *final* verdict of `fetch_status_with_retries` is cached. The
    # cache is process-global and never expires, so writing an intermediate
    # failure into it used to mark a URL dead for every remaining page in the
    # run on the strength of a single TCP reset.
    private def resolve_status(url : String, linked_urls : Array(String), status_cache : Hash(String, Int32),
                               mutex : Mutex, options : Options) : Int32
      # Loop rather than check-once: after waiting on someone else's request the
      # cache is normally populated, but if that fiber's entry vanished without
      # a result (a reset between runs) we fall through and take ownership on
      # the next pass rather than returning a bogus status.
      loop do
        pending = nil

        # Hold the cache lock through the claim so an owner cannot publish
        # and retire between the miss and registration. Hits take one lock.
        mutex.synchronize do
          if cached = status_cache[url]?
            return cached
          end
          pending = @@shared_mutex.synchronize { claim_request(@@inflight, url) }
        end

        if pending
          # Closed, never sent to: `receive?` returns nil for every waiter at
          # once when the owner finishes.
          pending.receive?
          next
        end

        # This fiber now owns the request for `url`. The `ensure` is what makes
        # that safe: however this ends, the in-flight entry is dropped and its
        # channel closed, or every later requester blocks on a channel nobody
        # will ever close.
        begin
          capture = options.check_anchors && options.http_method == HttpClient::METHOD_GET &&
                    linked_urls.any? { |link| checkable_fragment(link) }
          status = fetch_status_with_retries(url, options, capture)
          # Publish the result before waking the waiters, so they find it in the
          # cache rather than racing back around the loop.
          mutex.synchronize { status_cache[url] = status }
          return status
        ensure
          @@shared_mutex.synchronize { @@inflight.delete(url).try(&.close) }
        end
      end
    end

    # Fetches a document (a scan target page or a sitemap): GET, redirects
    # followed, and the same `--retry` treatment a link check gets. Raises when
    # the last attempt still could not produce a response.
    def fetch_document(uri : URI, options : Options,
                       headers : HTTP::Headers, *, sitemap : Bool = false) : {HTTP::Client::Response, URI}
      with_retries(uri.to_s, options) do |retry_pending|
        HttpClient.fetch(uri, options, headers, HttpClient::MAX_REDIRECTS, retry_pending: retry_pending, sitemap: sitemap)
      end
    end

    # The final status of a link check, `ERROR_STATUS` when no attempt produced
    # a response.
    private def fetch_status_with_retries(url : String, options : Options, capture : Bool) : Int32
      # Set once an attempt has failed outright: from then on `auto` mode skips
      # the HEAD probe, so retrying an unreachable host costs one connect
      # timeout per attempt instead of two.
      force_get = false

      # Retrying cannot fix a malformed URI. HTTP::Request duplicates its
      # input headers, so reuse this template on every transport attempt.
      uri, headers = begin
        {URI.parse(url), HttpClient.build_headers(options.worker_headers, options.user_agent)}
      rescue ex
        Deadfinder::Logger.verbose "[#{ex}] #{url}" if options.verbose && !Deadfinder::Logger.silent?
        return ERROR_STATUS
      end
      response, _ = with_retries(url, options) do
        {check_url(uri, options, headers, force_get, capture), uri}
      rescue ex
        force_get = true
        raise ex
      end
      if capture && response.status.success? && !options.dead_status?(response.status_code)
        remember_anchors(url, response)
      end
      response.status_code
    rescue
      ERROR_STATUS
    end

    # Link checks never follow redirects. Only explicit GET mode can
    # guarantee the status check also carries a fragment document.
    private def check_url(uri : URI, options : Options, headers : HTTP::Headers,
                          force_get : Bool, capture : Bool) : HTTP::Client::Response
      return HttpClient.anchor_response(uri, options, headers) if capture
      HttpClient.check(uri, options, headers, force_get, discard_body: true)
    end

    # Runs the request in the block until it answers or the `--retry` budget
    # runs out, and returns the final response (re-raising the final failure
    # when there is none). Transient failures back off exponentially with
    # jitter (see `retry_delay`); a definitive answer such as a 404 returns on
    # the first attempt.
    #
    # The HTTP client releases its request permit before the backoff sleep:
    # holding one while waiting would let a handful of retrying fibers idle the
    # entire `-c` budget and stall every other link in the run.
    private def with_retries(url : String, options : Options,
                             & : Bool -> {HTTP::Client::Response, URI}) : {HTTP::Client::Response, URI}
      attempts = Math.max(options.retries, 0).to_i64 + 1
      attempt = 1_i64

      loop do
        status = ERROR_STATUS
        retry_after : Time::Span? = nil

        begin
          result = yield attempt < attempts
          response = result.first
          status = response.status_code
          return result if attempt >= attempts || !HttpClient.transient_status?(status)
          # `Retry-After` is only meaningful on the statuses that define it;
          # reading it elsewhere would let an unrelated header stretch the
          # backoff.
          if status == 429 || status == 503
            retry_after = HttpClient.parse_retry_after(response.headers["Retry-After"]?)
          end
        rescue ex : HttpClient::RedirectError
          # A property of the site, not a blip: another attempt would only walk
          # the same chain again.
          raise ex
        rescue ex
          # Say which attempt this was: without it a retried link logged the
          # same line two or three times and read as several distinct failures.
          if options.verbose && !Deadfinder::Logger.silent?
            suffix = attempts > 1 ? " (attempt #{attempt}/#{attempts})" : ""
            Deadfinder::Logger.verbose "[#{ex}]#{suffix} #{url}"
          end
          raise ex if attempt >= attempts
        end

        wait = retry_delay(attempt, retry_after, options)
        Deadfinder::Logger.debug { "Retrying #{url} in #{wait.total_milliseconds.round}ms (attempt #{attempt + 1}/#{attempts}, last status #{status})" }
        sleep wait

        attempt += 1
      end
    end

    # Exponential backoff with +/-`RETRY_JITTER` jitter, raised to the server's
    # `Retry-After` when it asked for longer. Bounded by `--timeout` so a
    # hostile (or absurd) `Retry-After: 86400` cannot park the run for a day.
    private def retry_delay(attempt : Int64, retry_after : Time::Span?, options : Options) : Time::Span
      backoff = RETRY_BASE_DELAY * (1 << Math.min(attempt - 1, 16))
      jitter = 1.0 + (Random.rand * 2.0 - 1.0) * RETRY_JITTER
      wait = backoff * jitter
      wait = retry_after if retry_after && retry_after > wait

      cap = options.timeout.seconds
      wait > cap ? cap : wait
    end

    # A fragment is a client-side anchor and never reaches the server, so it is
    # dropped from the URL that is actually requested.
    private def request_url(url : String) : String
      idx = url.byte_index('#')
      return url if idx.nil? || idx == 0
      url.byte_slice(0, idx)
    end

    # `request_url`, spelled the way `generate_url` resolves a link to the same
    # document: an empty path is `/`, so `#x` on `http://host` and `/#x` land on
    # one URL rather than being checked and reported twice.
    private def document_url(url : String) : String
      url = request_url(url)
      uri = URI.parse(url)
      return url unless uri.host && uri.path.empty?
      uri.path = "/"
      uri.to_s
    end

    private def filter_links(links : Hash(String, Array(String)), pattern : String, *, ignore : Bool) : Nil
      return if pattern.empty?
      name = ignore ? "Ignore" : "Match"
      failures = 0
      first_reason = nil
      UrlPatternMatcher.filter!(links, pattern, ignore: ignore) do |reason|
        failures += 1
        first_reason ||= reason
      end
      if failures > 0
        Deadfinder::Logger.error "#{name} pattern left #{failures} URL(s) out of the scan: #{first_reason}"
      end
    rescue ex : ArgumentError
      Deadfinder::Logger.error "Invalid #{ignore ? "ignore" : "match"} pattern: #{ex.message}"
    end

    private def extract_links(page : Lexbor::Parser)
      links = {} of String => Array(String)
      base_href = nil
      page.css(LINK_TAGS) do |element|
        tag = element.tag_id
        if tag == Lexbor::Lib::TagIdT::LXB_TAG_BASE
          # The first href wins, including an empty value.
          base_href ||= element.attribute_by("href")
          next
        end
        BY_TAG[tag].each do |type, (_, attr)|
          next unless val = element.attribute_by(attr)
          next if val.empty?
          urls = links[type] ||= [] of String
          if attr == "srcset"
            parse_srcset(val, urls)
          else
            urls << val
          end
        end
      end
      {links, base_href}
    end

    # Expands a `srcset` attribute into its candidate URLs, following the HTML
    # spec's "parse a srcset attribute" grammar rather than splitting on every
    # comma: a URL may legally *contain* commas (`/a,b.png 2x`), and the comma
    # that separates candidates is only recognised after the URL token ends.
    # A URL token runs to the next whitespace; if it ends with commas those are
    # the separator (`a.png, b.png`) and the candidate has no descriptor,
    # otherwise the descriptor runs to the next comma outside parentheses.
    private def parse_srcset(value : String, urls : Array(String)) : Nil
      # All delimiters are ASCII. Their byte offsets are UTF-8 boundaries,
      # so even non-ASCII URLs can be copied directly from the attribute.
      bytes = value.to_slice
      pos = 0
      size = bytes.size

      while pos < size
        # Separators between candidates: whitespace and commas alike.
        while pos < size && (bytes[pos].chr.ascii_whitespace? || bytes[pos].chr == ',')
          pos += 1
        end
        break if pos >= size

        start = pos
        while pos < size && !bytes[pos].chr.ascii_whitespace?
          pos += 1
        end
        finish = pos
        if bytes[finish - 1] == ','.ord
          while finish > start && bytes[finish - 1] == ','.ord
            finish -= 1
          end
        else
          # Skip this candidate's descriptor. Parentheses are tracked because
          # the grammar allows a parenthesised descriptor whose contents may
          # contain commas that do not end the candidate.
          in_parens = false
          while pos < size
            char = bytes[pos].chr
            break if char == ',' && !in_parens
            in_parens = true if char == '('
            in_parens = false if char == ')'
            pos += 1
          end
        end

        urls << value.byte_slice(start, finish - start) if finish > start
      end
    end

    # Explicit GET checks can already have populated the ID cache. In
    # other modes this pass retrieves a body only for a usable fragment.
    # It reads `status_cache` rather than re-deciding anything: only a document
    # that answered 2xx is worth opening, and every other outcome was already
    # reported (or deliberately not) by the link pass above.
    private def verify_anchors(target : String, grouped : Hash(String, Array(String)),
                               options : Options,
                               output : Hash(String, Array(String)),
                               coverage_data : Hash(String, TargetCoverage),
                               status_cache : Hash(String, Int32),
                               mutex : Mutex) : Nil
      # Reference the existing groups. Only active workers need to decode
      # fragments, and each group still gets at most one document read.
      pending = [] of Tuple(String, Array(String))

      grouped.each do |request, linked_urls|
        # A unique URL with no fragment needs neither a status lookup nor
        # a document read. Only the cache lookup itself needs the lock.
        next if linked_urls.size == 1 && linked_urls.first == request
        status = mutex.synchronize { status_cache[request]? }
        next unless status && status >= 200 && status < 300
        # A 2xx listed in --dead-status was already recorded by the link pass.
        next if options.dead_status?(status)

        pending << {request, linked_urls}
      end

      Deadfinder.each_concurrently(pending, options.concurrency) do |(request, linked_urls)|
        verify_document_anchors(request, linked_urls, target, options, output, coverage_data, mutex)
      end
    end

    private def verify_document_anchors(request : String, linked_urls : Array(String),
                                        target : String, options : Options,
                                        output : Hash(String, Array(String)),
                                        coverage_data : Hash(String, TargetCoverage),
                                        mutex : Mutex) : Nil
      ids = nil
      missing = linked_urls.compact_map do |url|
        next unless fragment = checkable_fragment(url)
        # A document without any checkable fragment needs no GET. If the
        # body cannot answer, skip the rest of this document as well.
        ids ||= anchor_ids(request, options)
        return unless ids
        url unless ids.includes?(fragment)
      end
      record_missing_anchors(missing, target, options, output, coverage_data, mutex)
    rescue ex
      # `anchor_ids` handles its own fetch errors; only reporting gets here.
      Deadfinder::Logger.verbose "[anchor report failed: #{ex}] #{request}" if options.verbose && !Deadfinder::Logger.silent?
    end

    private def report_missing_anchors(ids : Set(String), entries : Array(Tuple(String, String)),
                                       target : String, options : Options,
                                       output : Hash(String, Array(String)),
                                       coverage_data : Hash(String, TargetCoverage),
                                       mutex : Mutex) : Nil
      missing = entries.compact_map { |url, fragment| url unless ids.includes?(fragment) }
      record_missing_anchors(missing, target, options, output, coverage_data, mutex)
    end

    private def record_missing_anchors(missing : Array(String), target : String, options : Options,
                                       output : Hash(String, Array(String)),
                                       coverage_data : Hash(String, TargetCoverage), mutex : Mutex) : Nil
      return if missing.empty?
      unless Deadfinder::Logger.silent?
        missing.each { |url| Deadfinder::Logger.found "[anchor-missing] #{url}" }
      end

      # The HTTP pass already counted these links as successful. Only the
      # number of dead links changes when a fragment is missing.
      mutex.synchronize do
        (output[target] ||= [] of String).concat(missing)
        coverage_data[target].dead += missing.size if options.coverage
      end
    end

    # Every fragment name `url` offers, or nil when the response cannot answer
    # the question (not fetchable, not a success, or not HTML — a fragment on a
    # PDF or a plain-text file is not ours to judge).
    #
    # Run-wide like the status cache, and for the same reason: thirty pages
    # linking to `/doc#x` used to read `/doc` thirty times. The in-flight
    # registry for body reads is separate from the status registry,
    # so a second target arriving mid-fetch waits — holding no permit — and
    # then reads the cache instead of duplicating the request. After a
    # transient failure there is nothing cached and a waiter fetches itself.
    private def anchor_ids(url : String, options : Options) : Set(String)?
      loop do
        pending = nil

        @@shared_mutex.synchronize do
          return @@anchor_ids[url] if @@anchor_ids.has_key?(url)
          pending = claim_request(@@anchor_inflight, url)
        end

        if pending
          pending.receive?
          next
        end

        begin
          ids, definitive = begin
            fetch_anchor_ids(url, options)
          rescue ex
            Deadfinder::Logger.verbose "[anchor check failed: #{ex}] #{url}" if options.verbose && !Deadfinder::Logger.silent?
            {nil, false}
          end
          @@shared_mutex.synchronize { @@anchor_ids[url] = ids } if definitive
          return ids
        ensure
          @@shared_mutex.synchronize { @@anchor_inflight.delete(url).try(&.close) }
        end
      end
    end

    # The ids, and whether that answer holds for the rest of the run: a 429 or
    # 5xx says nothing about the document, only about this moment.
    private def fetch_anchor_ids(url : String, options : Options) : Tuple(Set(String)?, Bool)
      uri = URI.parse(url)
      headers = HttpClient.build_headers(options.worker_headers, options.user_agent)
      status, body = HttpClient.fetch_for_anchors(uri, options, headers)
      return {nil, status != 429 && status < 500} unless body

      {parse_ids(body), true}
    end

    # Publish before the status wakes other targets. A parsing failure
    # leaves the ordinary anchor pass available and never changes status.
    private def remember_anchors(url : String, response : HTTP::Client::Response) : Nil
      ids = parse_ids(response.body) if HttpClient.html_document?(response)
      @@shared_mutex.synchronize { @@anchor_ids[url] = ids }
    rescue ex
      Deadfinder::Logger.debug { "Could not read anchors from #{url}: #{ex.message}" }
    end

    # An HTML response with no tags is verifiable but has no anchors.
    # Keep this distinct from a non-HTML body, which produces nil.
    private def parse_ids(body : String) : Set(String)
      return Set(String).new unless body.includes?('<')
      page = Lexbor::Parser.new(body)
      element_ids(page)
    ensure
      page.try &.free
    end

    # Everything in `page` a fragment can address.
    private def element_ids(page : Lexbor::Parser) : Set(String)
      ids = Set(String).new
      # Pre-HTML5 documents still address sections via `<a name="install">`,
      # which browsers honor as a fragment target to this day.
      page.css("[id], a[name]") do |element|
        if id = element.attribute_by("id")
          ids << id unless id.empty?
        end
        if element.tag_sym == :a && (name = element.attribute_by("name"))
          ids << name unless name.empty?
        end
      end
      ids
    end

    # The fragment of `url` in the form an `id` attribute would hold, or nil
    # when there is nothing to verify: no fragment at all, or one of the
    # document-top fragments. Percent-encoding is undone first because the
    # attribute it has to match is stored decoded (`#%EC%95%88` -> `#안`).
    #
    # A fragment directive (`:~:text=...`, the "scroll to text" syntax) is an
    # instruction to the browser, not part of the element id, so everything
    # from `:~:` on is dropped: `#intro:~:text=x` verifies `intro`, and a bare
    # `#:~:text=x` leaves nothing to verify.
    #
    # A fragment starting with `/` or `!` (`#/quickstart`, `#!/home`) is a
    # client-side route of a hash-routed app (Docsify, hashbang SPAs), not an
    # element id, so it is left alone too.
    private def checkable_fragment(url : String) : String?
      idx = url.byte_index('#')
      return nil if idx.nil?

      start = idx + 1
      finish = url.byte_index(":~:", start) || url.bytesize
      return nil if start == finish
      raw = url.byte_slice(start, finish - start)

      decoded = begin
        URI.decode(raw)
      rescue
        raw
      end
      return nil if decoded.compare(TOP_FRAGMENT, case_insensitive: true) == 0
      return nil if decoded.starts_with?('/') || decoded.starts_with?('!')
      decoded.presence
    end
  end
end
