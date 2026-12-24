require "uri"
require "json"
require "yaml"
require "csv"
require "xml"
require "sarif"
require "./deadfinder/version"
require "./deadfinder/types"
require "./deadfinder/utils"
require "./deadfinder/logger"
require "./deadfinder/url_pattern_matcher"
require "./deadfinder/http_client"
require "./deadfinder/runner"
require "./deadfinder/visualizer"
require "./deadfinder/completion"

module Deadfinder
  MAX_SITEMAP_DEPTH = 5

  # `deadfinder file -` reads the list from STDIN, matching the convention of
  # other CLI tools.
  STDIN_FILENAME = "-"

  # `deadfinder ... -o -` streams the report to STDOUT instead of creating a
  # file literally named `-` in the cwd, so `deadfinder url X -f json -o - | jq`
  # works. Same spelling as STDIN_FILENAME but the opposite direction, hence a
  # separate name.
  STDOUT_FILENAME = "-"

  # Exit status for "the scan itself ran fine, but dead links/targets were
  # found". Deliberately distinct from 1, which stays reserved for usage and
  # I/O errors. Only emitted when `--fail-on-dead` is given: the v1 CLI
  # contract is that a scan always exits 0.
  EXIT_DEAD_FOUND = 2

  # How many individually invalid input lines are reported before switching to
  # a single summary line.
  MAX_INVALID_TARGET_REPORTS = 10

  @@output = {} of String => Array(String)
  @@coverage_data = {} of String => TargetCoverage
  # Global URL -> HTTP status code cache. A URL is fetched at most once across
  # the whole run; every page that references it is still attributed the cached
  # status. A value of `Runner::ERROR_STATUS` (-1) records a connection failure.
  @@status_cache = {} of String => Int32
  # Scan targets that are themselves broken, mapped to the same status
  # vocabulary coverage `status_counts` uses: the numeric HTTP code, or
  # "error" when the target could not be reached at all.
  @@dead_targets = {} of String => String
  # Where `-o -` streams the report. Mirrors `Logger.sink`: the two are the
  # opposite halves of the same split (report on STDOUT, logs on STDERR), and
  # both are swappable so an embedded caller — or a test — can collect them.
  @@report_sink : IO = STDOUT
  # The targets that were dispatched, in the order the user supplied them.
  # Targets finish out of order once several are scanned at once, so the report
  # would otherwise be keyed in whatever order results happened to land in;
  # this restores the requested order at serialization time.
  @@target_order = [] of Array(String)
  # Set once the run could not read its input or write its report or chart.
  # Library code must not `exit` (embedded callers and the specs expect
  # `run_*` to return), so it records the failure here and the CLI turns it
  # into exit status 1.
  @@io_failed = false
  @@mutex = Mutex.new

  def self.io_failed? : Bool
    @@io_failed
  end

  # Reports an I/O failure. Deliberately not `Logger.error`: `--silent` mutes
  # that, and then nothing told a CI job that the report it is about to read
  # was never written, or that the list it meant to scan was never read.
  def self.io_error(message : String) : Nil
    @@io_failed = true
    begin
      STDERR.puts "Error: #{message}"
    rescue IO::Error
      # STDERR itself is gone; the exit status still carries the failure.
    end
  end

  def self.output
    @@output
  end

  def self.coverage_data
    @@coverage_data
  end

  def self.status_cache
    @@status_cache
  end

  def self.dead_targets
    @@dead_targets
  end

  def self.report_sink : IO
    @@mutex.synchronize { @@report_sink }
  end

  def self.report_sink=(io : IO)
    @@mutex.synchronize { @@report_sink = io }
  end

  def self.reset_report_sink
    self.report_sink = STDOUT
  end

  # Hash#clear retains its backing buffers. Keep small maps reusable, but
  # avoid clearing the high-water allocation of a bulk scan on every
  # later reset. References retained by callers must also see an empty map.
  private def self.reset_map(data : Hash(String, V)) : Hash(String, V) forall V
    large = data.size >= 4096
    data.clear
    large ? Hash(String, V).new : data
  end

  # Clears module-level accumulator state so back-to-back runs in the
  # same process (e.g. tests, embedded usage) start from a clean slate.
  def self.reset_state : Nil
    @@mutex.synchronize do
      @@output = reset_map(@@output)
      @@coverage_data = reset_map(@@coverage_data)
      @@status_cache = reset_map(@@status_cache)
      @@dead_targets = reset_map(@@dead_targets)
      @@target_order = [] of Array(String)
      @@io_failed = false
    end
    Runner.reset_shared_state
    HttpClient.close_idle_connections
  end

  # Records a scan target that is itself dead. `Runner#run` only ever collects
  # the links *found on* a page, so before this a URL list whose entries all
  # 404 or refuse connections (the advertised
  # `deadfinder file <(subfinder | httpx)` workflow) reported nothing at all.
  # The dead/alive rule is `Options#dead_status?`, the same one link checks
  # use, so `--include30x`, `--accept-status` and `--dead-status` govern
  # targets and links identically.
  def self.record_dead_target(target : String, status : Int32, options : Options) : Nil
    connection_error = status == Runner::ERROR_STATUS
    return unless connection_error || options.dead_status?(status)
    label = Runner.status_label(status)
    @@mutex.synchronize { @@dead_targets[target] = label }
  end

  # True when the run recorded anything dead — a broken link on a page, or a
  # target that was itself broken. Drives the `--fail-on-dead` exit code.
  def self.dead_findings? : Bool
    @@mutex.synchronize do
      !@@dead_targets.empty? || @@output.any? { |_, urls| !urls.empty? }
    end
  end

  def self.run_pipe(options : Options)
    run_with_input(options, "STDIN") { read_targets(STDIN, options.limit) }
  end

  def self.run_file(filename : String, options : Options)
    return run_pipe(options) if filename == STDIN_FILENAME

    run_with_input(options, "input file #{filename}") do
      File.open(filename) { |file| read_targets(file, options.limit) }
    end
  end

  # Reads scan targets from `io`, one per line, applying the input rules shared
  # by the `pipe` and `file` commands:
  #
  #   * a leading UTF-8 BOM is dropped, so a list exported from Windows/Excel
  #     doesn't lose its first URL
  #   * surrounding whitespace is trimmed, so a padded line doesn't become a
  #     distinct target (and a distinct key) in the report
  #   * blank lines and `#` comments are skipped instead of being fetched —
  #     neither can be a valid target, and both previously logged an error
  #   * duplicates are dropped, keeping first-seen order
  #   * lines that aren't absolute http(s) URLs are reported and skipped rather
  #     than handed to the fetcher to fail on
  #   * reading stops once `limit` targets are collected, so `--limit` no longer
  #     drains a huge list (or a live stream) first — and, because only real
  #     targets are counted, blank/comment lines can't eat into the limit
  def self.read_targets(io : IO, limit : Int32) : Array(String)
    seen = Set(String).new
    invalid = 0
    first_line = true

    io.each_line(chomp: true) do |raw|
      line = raw
      if first_line
        line = line.lchop(UTF8_BOM)
        first_line = false
      end
      line = line.strip
      next if line.empty? || line.starts_with?('#')

      next unless seen.add?(line)
      unless http_target?(line)
        # Invalid lines still count individually and must not fill the set.
        seen.delete(line)
        invalid += 1
        # Cap the per-line reports: a list of bare domains would otherwise
        # bury everything else under one error per line.
        if invalid <= MAX_INVALID_TARGET_REPORTS && !Deadfinder::Logger.silent?
          Deadfinder::Logger.error "Skipping invalid target (expected an absolute http:// or https:// URL): #{line}"
        end
        next
      end

      break if limit > 0 && seen.size >= limit
    end

    if invalid > MAX_INVALID_TARGET_REPORTS
      Deadfinder::Logger.error "Skipped #{invalid} invalid targets in total"
    end

    seen.to_a
  end

  def self.run_url(url : String, options : Options)
    Deadfinder::Logger.apply_options(options)
    if reason = http_target_error(url)
      Deadfinder::Logger.error "Cannot scan target: #{reason}"
      return
    end
    run_with_target(url.strip, options)
    gen_output(options)
  end

  def self.run_sitemap(sitemap_url : String, options : Options)
    Deadfinder::Logger.apply_options(options)
    if reason = http_target_error(sitemap_url)
      Deadfinder::Logger.error "Cannot fetch sitemap: #{reason}"
      return
    end

    app = Runner.new
    collector = SitemapCollector.new(options.limit)
    parse_sitemap(sitemap_url.strip, options, collector)
    urls = collector.urls

    if collector.truncated?
      Deadfinder::Logger.info "Found #{urls.size} URLs from #{sitemap_url} (stopped early at --limit #{options.limit})"
    else
      Deadfinder::Logger.info "Found #{urls.size} URLs from #{sitemap_url}"
    end

    run_targets(urls, options, app)
    gen_output(options)
  end

  # Accumulates state across the recursive sitemap walk: the ordered, unique
  # page URLs found so far, the sitemap documents already fetched (cycle
  # guard), and the `--limit` cutoff. Threading the limit through the walk lets
  # a huge sitemap index stop downloading children as soon as enough URLs are
  # in hand, instead of fetching every child and throwing the surplus away.
  private class SitemapCollector
    def urls : Array(String)
      @seen.to_a
    end

    getter? truncated : Bool = false

    def initialize(@limit : Int32 = 0)
      @seen = Set(String).new
      @visited = Set(String).new
    end

    def add(url : String) : Nil
      if full?
        @truncated = true unless @seen.includes?(url)
        return
      end
      @seen << url
    end

    # A later invalid line must still send the entire document to the XML
    # parser. Stage unique destinations until validation succeeds, keeping
    # at most the unused portion of the limit. Adopt the set for a root
    # text sitemap instead of copying its entries a second time.
    def collect_text(body : String, base : URI) : Bool
      pending = Set(String).new
      truncated = false
      body.each_line do |line|
        next if line.blank? || pending.includes?(line)
        return false unless Deadfinder.http_target?(line)
        next if truncated
        next unless url = Deadfinder.generate_url(line, base)
        next if @seen.includes?(url)
        if @limit > 0 && @seen.size + pending.size >= @limit
          truncated = !pending.includes?(url)
        else
          pending << url
        end
      end
      if @seen.empty?
        @seen = pending
      else
        @seen.concat(pending)
      end
      @truncated ||= truncated
      true
    end

    def full? : Bool
      @limit > 0 && @seen.size >= @limit
    end

    def mark_truncated : Nil
      @truncated = true
    end

    # Returns false when this sitemap document has already been fetched.
    def visit(sitemap_url : String) : Bool
      @visited.add?(sitemap_url)
    end
  end

  # How a malformed sitemap's ampersands are rewritten before it is parsed
  # again (see `parse_sitemap`); anything else the pattern matches is kept.
  private XML_CHAR_REFS = {"&" => "&#38;", "&amp;" => "&#38;", "&lt;" => "&#60;",
                           "&gt;" => "&#62;", "&quot;" => "&#34;", "&apos;" => "&#39;"}

  private def self.sitemap_key(uri : URI) : String
    key = uri.dup
    key.fragment = nil
    key.path = "/" if key.path.empty?
    key.to_s
  end

  private def self.parse_sitemap(sitemap_url : String, options : Options,
                                 collector : SitemapCollector,
                                 depth : Int32 = 0) : Nil
    if collector.full?
      collector.mark_truncated
      return
    end
    if depth >= MAX_SITEMAP_DEPTH
      Deadfinder::Logger.error "Sitemap depth limit (#{MAX_SITEMAP_DEPTH}) reached at #{sitemap_url}"
      return
    end
    begin
      uri = URI.parse(sitemap_url)
      key = sitemap_key(uri)
      unless collector.visit(key)
        Deadfinder::Logger.error "Sitemap cycle detected at #{sitemap_url}"
        return
      end
      headers = HttpClient.build_headers(options.headers, options.user_agent)
      # Sitemaps very commonly sit behind a redirect (http -> https, apex -> www,
      # /sitemap.xml -> /sitemap_index.xml). Follow it instead of reporting the
      # 30x itself as a fetch failure.
      #
      # A sitemap that cannot be fetched is recorded like a dead scan target:
      # otherwise a deleted sitemap scanned zero pages and `--fail-on-dead`
      # still exited 0.
      response, final_uri = begin
        Runner.new.fetch_document(uri, options, headers, sitemap: true)
      rescue ex
        Deadfinder::Logger.error "Failed to fetch sitemap #{sitemap_url}: #{ex.message}"
        record_dead_target(sitemap_url, Runner::ERROR_STATUS, options)
        return
      end

      record_dead_target(sitemap_url, response.status_code, options)
      unless response.status.success?
        Deadfinder::Logger.error "Failed to fetch sitemap #{sitemap_url}: HTTP #{response.status_code}"
        return
      end
      if options.dead_status?(response.status_code)
        Deadfinder::Logger.error "Sitemap returned HTTP #{response.status_code}: #{sitemap_url}"
      end

      # An index can refer to the final URL even if its input URL was an alias.
      final_key = sitemap_key(final_uri)
      return if key != final_key && !collector.visit(final_key)

      # Relative <loc> values (and relative child-sitemap references) resolve
      # against the document's final location, not the address originally
      # requested.
      base = final_uri
      # Whitespace (and a BOM) before `<?xml` is common in generated sitemaps
      # and makes libxml2 call the whole document malformed; drop it.
      body = HttpClient.decompress_if_gzip(response.body).lchop(UTF8_BOM).lstrip

      # sitemaps.org also defines a plain-text sitemap: one absolute URL per
      # line. It is no XML document, so it would otherwise be reported dead.
      # A minified XML document can be one very large line. Avoid parsing
      # that whole line as a URI and constructing a diagnostic for it.
      return if !body.empty? && !body.starts_with?('<') && collector.collect_text(body, base)

      doc = XML.parse(body)

      # libxml2 parses in recover mode, and its recovery from a raw `&` in a
      # query string -- the commonest mistake in hand-written sitemaps -- is to
      # drop it along with the parameter name, so `?q=ok&page=2` was scanned as
      # `?q=ok=2` and reported dead. Worse, once it has met any error it drops
      # every later `&amp;` (and the other predefined entities) as well, while
      # character references survive. So escape the bare ones, spell the
      # predefined ones as character references, and parse again. Only a
      # document that did not parse cleanly is touched, so a well-formed
      # sitemap is never rewritten, and only a UTF-8 one, because the regex
      # engine raises on anything else. CDATA sections are matched whole and
      # put back untouched: `&` is literal there. That half of the pattern is
      # possessive so a huge or unterminated section cannot hit the PCRE2 match
      # limit or rescan the document once per `<![CDATA[`.
      if xml_error(doc) && body.includes?('&') && body.valid_encoding?
        repaired = body.gsub(/<!\[CDATA\[(?:[^\]]++|\](?!\]>))*+(?:\]\]>|\z)|&(?:amp|lt|gt|quot|apos);|&(?!(?:#\d+|#x[[:xdigit:]]+|\w+);)/) do |m|
          XML_CHAR_REFS[m]? || m
        end
        doc = XML.parse(repaired)
      end

      # Namespace-agnostic extraction via local-name(): handles the standard
      # 0.9 namespace, the legacy Google 0.84 namespace, and namespace-free
      # documents uniformly. Require each <loc> to match its parent's namespace
      # so extension elements such as <image:loc> cannot become page targets.
      url_locs = doc.xpath_nodes("//*[local-name()='url']/*[local-name()='loc' and namespace-uri()=namespace-uri(..)]")
      url_locs.each do |node|
        collect_sitemap_url(collector, node.text, base, sitemap_url)
        break if collector.truncated?
      end

      # Keep the node set so reaching the limit in an early child avoids
      # extracting all remaining locations in a large index.
      sitemap_locs = doc.xpath_nodes("//*[local-name()='sitemap']/*[local-name()='loc' and namespace-uri()=namespace-uri(..)]")

      # Tolerate malformed sitemaps that put <loc> at the top level (no <url>
      # wrapper). Only used when *this document* matched neither a urlset nor a
      # sitemap index, so it cannot reintroduce the index double-processing bug.
      # That is judged on the node sets, not on whether the collector grew: a
      # urlset whose pages were all collected from an earlier sitemap adds
      # nothing either, and `//loc` then picked up its <image:loc> entries.
      if url_locs.empty? && sitemap_locs.all? { |node| node.text.strip.empty? }
        top_locs = doc.xpath_nodes("/*[local-name()='loc'] | /*/*[local-name()='loc' and namespace-uri()=namespace-uri(..)]")
        top_locs.each do |node|
          collect_sitemap_url(collector, node.text, base, sitemap_url)
          break if collector.truncated?
        end

        # A 200 that is no sitemap at all (an HTML page, a soft 404) is the
        # same hole as one that cannot be fetched: zero pages scanned, exit 0.
        # An empty <urlset/> is a legitimate sitemap and stays clean.
        if top_locs.empty? && !doc.root.try(&.name.in?("urlset", "sitemapindex"))
          Deadfinder::Logger.error "Not a sitemap (no <urlset>, <sitemapindex> or <loc>): #{sitemap_url}"
          record_dead_target(sitemap_url, Runner::ERROR_STATUS, options)
          return
        end
      end

      # Whatever libxml2 recovered is still scanned -- dropping a whole sitemap
      # for one bad entry would be worse -- but say so: a truncated document
      # ends in a cut-off <loc> that is then reported as a dead target.
      if error = xml_error(doc)
        Deadfinder::Logger.error "Sitemap #{sitemap_url} is not well-formed XML (#{error.message}), results may be incomplete"
      end

      sitemap_locs.each do |node|
        loc = node.text.strip
        next if loc.empty?
        if collector.full?
          collector.mark_truncated
          break
        end
        sub_sitemap = generate_url(loc, base)
        unless sub_sitemap
          Deadfinder::Logger.error "Skipping unusable child sitemap #{loc.inspect} in #{sitemap_url}"
          next
        end
        parse_sitemap(sub_sitemap, options, collector, depth + 1)
      end
    rescue ex
      # An empty or binary 200 body makes `XML.parse` raise instead of
      # returning a rootless document; it is no more a sitemap than an HTML page.
      Deadfinder::Logger.error "Failed to parse sitemap #{sitemap_url}: #{ex.message}"
      record_dead_target(sitemap_url, Runner::ERROR_STATUS, options)
    end
  end

  # The first real parse error in `doc`. libxml2 (2.9 at least) reports a
  # non-absolute `xmlns` URI through the same channel even under NOWARNING,
  # yet such a document is well-formed, so those are skipped.
  private def self.xml_error(doc : XML::Node) : XML::Error?
    doc.errors.try &.find { |e| !e.message.to_s.starts_with?("xmlns") }
  end

  private def self.collect_sitemap_url(collector : SitemapCollector, raw : String,
                                       base : URI, sitemap_url : String) : Nil
    text = raw.strip
    return if text.empty?
    if url = generate_url(text, base)
      collector.add(url)
    else
      Deadfinder::Logger.debug { "Skipping unusable sitemap entry #{text.inspect} in #{sitemap_url}" }
    end
  end

  private def self.run_with_input(options : Options, source : String, &block : -> Array(String))
    Deadfinder::Logger.apply_options(options)
    Deadfinder::Logger.info "Reading input"
    # `read_targets` has already trimmed, deduped and limited the list.
    targets = begin
      yield
    rescue ex : IO::Error
      io_error "Failed to read #{source}: #{ex.message}"
      [] of String
    end
    if targets.empty?
      Deadfinder::Logger.info "No URLs to scan"
    else
      run_targets(targets, options, Runner.new)
    end
    gen_output(options)
  end

  # Scans `targets`, up to `options.target_concurrency` of them at a time.
  #
  # This is what makes `file`, `pipe` and `sitemap` scale: `-c` only ever
  # parallelized the links *within* one page, so pages themselves were fetched
  # strictly one after another and a 5000-URL sitemap paid 5000 serial round
  # trips first. Total network pressure is unchanged — `Runner` hands out a
  # global budget of `-c` in-flight requests however many targets are running.
  private def self.run_targets(targets : Array(String), options : Options, app : Runner) : Nil
    # These private input arrays are never mutated after dispatch.
    @@mutex.synchronize { @@target_order << targets }

    # One target in flight: run it inline and leave the log stream alone, so
    # output is byte-for-byte what it has always been and still streams line by
    # line instead of arriving in one burst at the end.
    if options.target_concurrency <= 1 || targets.size <= 1
      targets.each { |target| run_with_target(target, options, app) }
      return
    end

    each_concurrently(targets, options.target_concurrency) do |target|
      begin
        # Buffer this target's lines and flush them as one block, so
        # concurrent targets don't shred each other's output.
        if Deadfinder::Logger.silent?
          run_with_target(target, options, app)
        else
          Deadfinder::Logger.buffered { run_with_target(target, options, app) }
        end
      rescue ex
        # `Runner#run` already reports its own failures; this is the
        # last-resort net. A fiber that dies here would stop draining the
        # queue, and the run would then block forever waiting for targets
        # nobody is left to pick up.
        Deadfinder::Logger.error "[#{ex}] #{target}"
      end
    end
  end

  # Re-keys a per-target hash into the order the targets were requested in.
  # Anything not dispatched through `run_targets` (a single `url` scan) keeps
  # its existing position at the end.
  private def self.in_target_order(data : Hash(String, V)) : Hash(String, V) forall V
    return data if data.size < 2
    batches = @@mutex.synchronize { @@target_order.dup }
    return data if batches.empty?
    if batches.size == 1
      order = batches.first
      return data if order.size < 2
      # Sequential scans commonly produce a row for every target.
      return data if data.size == order.size && data.each_key.with_index.all? { |key, index| key == order[index] }
    end

    ordered = Hash(String, V).new(initial_capacity: data.size)
    batches.each do |order|
      order.each do |target|
        if value = data[target]?
          ordered[target] = value
          return ordered if ordered.size == data.size
        end
      end
    end
    data.each { |key, value| ordered[key] = value unless ordered.has_key?(key) }
    ordered
  end

  def self.run_with_target(target : String, options : Options, app : Runner = Runner.new)
    Deadfinder::Logger.target "Fetching #{target}" unless options.silent || Deadfinder::Logger.silent?
    app.run(target, options, @@output, @@coverage_data, @@status_cache, @@mutex)
  end

  def self.calculate_coverage : CoverageResult
    aggregate_coverage(include_targets: true, snapshot: true)
  end

  private def self.aggregate_coverage(*, include_targets : Bool, snapshot : Bool = false) : CoverageResult
    total_all_tested = 0
    total_all_dead = 0
    overall_status_counts = {} of String => Int32

    # A target that is itself dead is folded in as one tested-and-dead unit
    # under its own key. Without this a scan whose every target 404s reported
    # "0 tested" coverage even though every single thing it looked at failed.
    # Preserve input order without allocating an intermediate copy of
    # every TargetCoverage. Entries in the shallow copy stay read-only.
    merged = @@coverage_data
    unless @@dead_targets.empty?
      # Missing rows all have the same read-only zero counts.
      empty = TargetCoverage.new
      @@dead_targets.each_key do |target|
        next if merged.has_key?(target)
        merged = merged.dup if merged.same?(@@coverage_data)
        merged[target] = empty
      end
    end

    coverage_summary = Hash(String, CoverageTarget).new(initial_capacity: include_targets ? merged.size : 0)
    in_target_order(merged).each do |target, data|
      total = data.total
      dead = data.dead
      # Report writers read the completed scan synchronously. Only public
      # snapshots and augmented rows need their own mutable histogram.
      status = @@dead_targets[target]?
      status_counts = snapshot || status ? data.status_counts.dup : data.status_counts
      if status
        total += 1
        dead += 1
        status_counts[status] = (status_counts[status]? || 0) + 1
      end
      if include_targets
        coverage_percentage = total > 0 ? ((dead.to_f / total) * 100).round(2) : 0.0

        # Scrubbed for the same reason as the report keys in `gen_output`.
        coverage_summary[target.scrub] = CoverageTarget.new(
          total_tested: total,
          dead_links: dead,
          coverage_percentage: coverage_percentage,
          status_counts: status_counts
        )
      end

      total_all_tested += total
      total_all_dead += dead
      status_counts.each do |code, count|
        overall_status_counts[code] = (overall_status_counts[code]? || 0) + count
      end
    end

    overall_coverage = total_all_tested > 0 ? ((total_all_dead.to_f / total_all_tested) * 100).round(2) : 0.0

    CoverageResult.new(
      targets: coverage_summary,
      summary: CoverageSummary.new(
        total_tested: total_all_tested,
        total_dead: total_all_dead,
        overall_coverage_percentage: overall_coverage,
        overall_status_counts: overall_status_counts
      )
    )
  end

  private def self.report_keys(data : Hash(String, V)) : Hash(String, V) forall V
    ordered = in_target_order(data)
    return ordered if ordered.each_key.all?(&.valid_encoding?)
    ordered.transform_keys(&.scrub)
  end

  def self.gen_output(options : Options)
    return if options.output.empty? && (options.visualize.empty? || !options.coverage)

    format = options.output_format.downcase
    include_targets = !options.output.empty? && format != "sarif"
    needs_coverage = include_targets || !options.visualize.empty?
    coverage_info : CoverageResult? = nil
    if options.coverage && needs_coverage && (@@coverage_data.each_value.any? { |v| v.total > 0 } || !@@dead_targets.empty?)
      coverage_info = aggregate_coverage(include_targets: include_targets)
    end

    unless options.output.empty?
      # Dedupe per-target URLs so a page that references the same link twice
      # (or is scanned more than once) never lists it twice in the report.
      #
      # Every URL is scrubbed on its way into the report: an input line or a
      # redirect `Location` can carry bytes that are not valid UTF-8 (a Latin-1
      # `é`), which crashed the YAML and TOML emitters and left the other formats
      # writing a file strict parsers reject. A valid string comes back untouched.
      # Keys are scrubbed last because `in_target_order` looks them up raw.
      # ponytail: two targets that differ only in their invalid bytes scrub to
      # one key and the later one wins; merge the entries if that ever matters.
      output_data = report_keys(@@output)
      dead_targets = report_keys(@@dead_targets)

      write_report(options.output) do |io, stdout|
        case format
        when "yaml", "yml"
          generate_yaml(io, output_data, dead_targets, coverage_info)
        when "csv"
          generate_csv(io, output_data, dead_targets, coverage_info)
        when "toml"
          generate_toml(io, output_data, dead_targets, coverage_info)
        when "sarif"
          generate_sarif(io, output_data, dead_targets)
          io.puts if stdout
        else
          generate_json(io, output_data, dead_targets, coverage_info)
          io.puts if stdout
        end
      end
    end

    if !options.visualize.empty? && coverage_info
      # Compare after writing the report so aliases of a newly created file,
      # including symbolic links, are detected before the PNG write.
      report_file = File.info?(options.output) unless options.output.in?("", STDOUT_FILENAME)
      chart_file = File.info?(options.visualize) if report_file
      if report_file && chart_file && report_file.same_file?(chart_file)
        io_error "Report and visualization must use different files"
      else
        Visualizer.generate(coverage_info, options.visualize)
      end
    end
  end

  # Only JSON and SARIF need an extra newline on stdout. Preserve the file
  # formats and tolerate a consumer closing the pipe early.
  private def self.write_report(path : String, &) : Nil
    if path == STDOUT_FILENAME
      io = report_sink
      # Crystal flushes stdout at every newline even through a pipe.
      # Keep the native fixed-size buffer until the report is complete.
      descriptor = io.as?(IO::FileDescriptor)
      line_buffered = descriptor.try(&.flush_on_newline?)
      begin
        descriptor.flush_on_newline = false if descriptor && line_buffered
        yield io, true
        io.flush
      ensure
        descriptor.flush_on_newline = true if descriptor && line_buffered
      end
    else
      File.open(path, "w") { |file| yield file, false }
    end
  rescue ex : IO::Error
    io_error "Failed to write output file #{path}: #{ex.message}" unless path == STDOUT_FILENAME
  end

  # Writers consume each group immediately. Retain at most one extra
  # page of URLs and never mutate the scan or leak the scratch array.
  private def self.each_report_group(output_data : Hash(String, Array(String)), &)
    scratch = [] of String
    output_data.each do |target, urls|
      scratch.clear
      urls.each { |url| scratch << url.scrub }
      yield target, scratch.uniq!
    end
  end

  private def self.generate_json(io : IO, output_data : Hash(String, Array(String)),
                                 dead_targets : Hash(String, String),
                                 coverage_info : CoverageResult?) : Nil
    JSON.build(io, indent: "  ") do |json|
      json.object do
        if coverage_info
          json.field("dead_links") { json.object { links_to_json(json, output_data) } }
        else
          links_to_json(json, output_data)
        end
        # Sits alongside the per-target keys, which are always absolute
        # http(s) URLs and so can never collide with this literal name.
        dead_targets_to_json(json, dead_targets)
        json.field("coverage") { coverage_to_json(json, coverage_info) } if coverage_info
      end
    end
  end

  private def self.links_to_json(json : JSON::Builder, output_data : Hash(String, Array(String)))
    each_report_group(output_data) do |target, urls|
      json.field target do
        json.array { urls.each { |url| json.string url } }
      end
    end
  end

  # Emitted only when there is something to report, so a run without dead
  # targets produces exactly the bytes it produced before this key existed.
  private def self.dead_targets_to_json(json : JSON::Builder, dead_targets : Hash(String, String))
    return if dead_targets.empty?
    json.field "dead_targets" do
      json.object do
        dead_targets.each do |target, status|
          json.field target, status
        end
      end
    end
  end

  private def self.coverage_to_json(json : JSON::Builder, coverage : CoverageResult)
    json.object do
      json.field "targets" do
        json.object do
          coverage.targets.each do |target, data|
            json.field target do
              json.object do
                json.field "total_tested", data.total_tested
                json.field "dead_links", data.dead_links
                json.field "dead_link_percentage", data.dead_link_percentage
                # Deprecated alias of dead_link_percentage; kept so existing
                # parsers keep working. See CoverageTarget in types.cr.
                json.field "coverage_percentage", data.coverage_percentage
                json.field "status_counts" do
                  json.object do
                    data.status_counts.each do |code, count|
                      json.field code, count
                    end
                  end
                end
              end
            end
          end
        end
      end
      json.field "summary" do
        json.object do
          json.field "total_tested", coverage.summary.total_tested
          json.field "total_dead", coverage.summary.total_dead
          json.field "overall_dead_link_percentage", coverage.summary.overall_dead_link_percentage
          # Deprecated alias of overall_dead_link_percentage.
          json.field "overall_coverage_percentage", coverage.summary.overall_coverage_percentage
          json.field "overall_status_counts" do
            json.object do
              coverage.summary.overall_status_counts.each do |code, count|
                json.field code, count
              end
            end
          end
        end
      end
    end
  end

  private def self.generate_yaml(io : IO, output_data : Hash(String, Array(String)),
                                 dead_targets : Hash(String, String),
                                 coverage_info : CoverageResult?) : Nil
    YAML.build(io) do |yaml|
      yaml.mapping do
        if coverage_info
          yaml.scalar "dead_links"
          yaml.mapping { links_to_yaml(yaml, output_data) }
        else
          links_to_yaml(yaml, output_data)
        end
        dead_targets_to_yaml(yaml, dead_targets)
        if coverage_info
          yaml.scalar "coverage"
          yaml.mapping do
            yaml.scalar "targets"
            yaml.mapping do
              coverage_info.targets.each do |target, data|
                yaml.scalar target
                yaml.mapping do
                  yaml.scalar "total_tested"
                  yaml.scalar data.total_tested
                  yaml.scalar "dead_links"
                  yaml.scalar data.dead_links
                  yaml.scalar "dead_link_percentage"
                  yaml.scalar data.dead_link_percentage
                  # Deprecated alias of dead_link_percentage.
                  yaml.scalar "coverage_percentage"
                  yaml.scalar data.coverage_percentage
                  yaml.scalar "status_counts"
                  yaml.mapping do
                    data.status_counts.each do |code, count|
                      yaml.scalar code
                      yaml.scalar count
                    end
                  end
                end
              end
            end
            yaml.scalar "summary"
            yaml.mapping do
              yaml.scalar "total_tested"
              yaml.scalar coverage_info.summary.total_tested
              yaml.scalar "total_dead"
              yaml.scalar coverage_info.summary.total_dead
              yaml.scalar "overall_dead_link_percentage"
              yaml.scalar coverage_info.summary.overall_dead_link_percentage
              # Deprecated alias of overall_dead_link_percentage.
              yaml.scalar "overall_coverage_percentage"
              yaml.scalar coverage_info.summary.overall_coverage_percentage
              yaml.scalar "overall_status_counts"
              yaml.mapping do
                coverage_info.summary.overall_status_counts.each do |code, count|
                  yaml.scalar code
                  yaml.scalar count
                end
              end
            end
          end
        end
      end
    end
  end

  private def self.links_to_yaml(yaml : YAML::Builder, output_data : Hash(String, Array(String)))
    each_report_group(output_data) do |target, urls|
      yaml.scalar target
      yaml.sequence { urls.each { |url| yaml.scalar url } }
    end
  end

  # See `dead_targets_to_json`: skipped entirely when empty.
  private def self.dead_targets_to_yaml(yaml : YAML::Builder, dead_targets : Hash(String, String))
    return if dead_targets.empty?
    yaml.scalar "dead_targets"
    yaml.mapping do
      dead_targets.each do |target, status|
        yaml.scalar target
        # Quote explicitly: a plain `404` would be loaded as an integer while
        # `error` stays a string, giving the same field two types depending on
        # the value. Every other format emits this as a string.
        yaml.scalar status, style: YAML::ScalarStyle::DOUBLE_QUOTED
      end
    end
  end

  private def self.generate_csv(io : IO, output_data : Hash(String, Array(String)),
                                dead_targets : Hash(String, String),
                                coverage_info : CoverageResult?) : Nil
    CSV.build(io) do |csv|
      csv.row "target", "url"
      each_report_group(output_data) do |target, urls|
        urls.each { |url| csv.row target, url }
      end

      # Its own section rather than a `target,url` row: the target *is* the
      # finding here, there is no link to put in the second column. Omitted
      # entirely when empty so a clean run's CSV is unchanged.
      unless dead_targets.empty?
        csv.row # Empty row separator
        csv.row "Dead Targets"
        csv.row "target", "status"
        dead_targets.each do |target, status|
          csv.row target, status
        end
      end

      if coverage_info
        csv.row # Empty row separator
        csv.row "Coverage Report"
        # The correctly named columns are appended rather than inserted so
        # positional readers of the existing four columns keep working.
        csv.row "target", "total_tested", "dead_links", "coverage_percentage", "dead_link_percentage"
        coverage_info.targets.each do |target, data|
          percentage = "#{data.dead_link_percentage}%"
          csv.row target, data.total_tested, data.dead_links, percentage, percentage
        end
        csv.row # Empty row separator
        csv.row "Overall Summary"
        csv.row "total_tested", "total_dead", "overall_coverage_percentage", "overall_dead_link_percentage"
        percentage = "#{coverage_info.summary.overall_dead_link_percentage}%"
        csv.row coverage_info.summary.total_tested, coverage_info.summary.total_dead, percentage, percentage
      end
    end
  end

  private def self.generate_toml(io : IO, output_data : Hash(String, Array(String)),
                                 dead_targets : Hash(String, String),
                                 coverage_info : CoverageResult?) : Nil
    io.puts "[dead_links]" if coverage_info
    each_report_group(output_data) do |target, urls|
      write_toml_key(io, target) << " = ["
      urls.each_with_index do |url, i|
        io << ", " unless i.zero?
        io << '"' << toml_escape(url) << '"'
      end
      io.puts "]"
    end

    # Table headers must follow all bare top-level pairs.
    unless dead_targets.empty?
      io.puts if coverage_info || !output_data.empty?
      io.puts "[dead_targets]"
      dead_targets.each do |target, status|
        write_toml_key(io, target) << " = \"" << toml_escape(status) << "\"\n"
      end
    end

    unless coverage_info
      io.puts if output_data.empty? && dead_targets.empty?
      return
    end

    io.puts
    io.puts "[coverage.targets]"
    coverage_info.targets.each do |target, data|
      io << "[coverage.targets."
      write_toml_key(io, target) << "]\n"
      io << "total_tested = " << data.total_tested << '\n'
      io << "dead_links = " << data.dead_links << '\n'
      io << "dead_link_percentage = " << data.dead_link_percentage << '\n'
      io << "coverage_percentage = " << data.coverage_percentage << '\n'
      io << "[coverage.targets."
      write_toml_key(io, target) << ".status_counts]\n"
      data.status_counts.each do |code, count|
        write_toml_key(io, code) << " = " << count << '\n'
      end
    end
    summary = coverage_info.summary
    io.puts
    io.puts "[coverage.summary]"
    io << "total_tested = " << summary.total_tested << '\n'
    io << "total_dead = " << summary.total_dead << '\n'
    io << "overall_dead_link_percentage = " << summary.overall_dead_link_percentage << '\n'
    io << "overall_coverage_percentage = " << summary.overall_coverage_percentage << '\n'
    io.puts "[coverage.summary.overall_status_counts]"
    summary.overall_status_counts.each do |code, count|
      write_toml_key(io, code) << " = " << count << '\n'
    end
  end

  # Produce a SARIF 2.1.0 report where each dead link is a `Result` with
  # rule id "DEAD_LINK". The scanned target is attached as a related
  # location so downstream tools (GitHub code scanning, editors) can link
  # back to the page on which the broken URL was found.
  private def self.generate_sarif(io : IO, output_data : Hash(String, Array(String)),
                                  dead_targets : Hash(String, String)) : Nil
    log = Sarif::Builder.build do |b|
      b.run("deadfinder", Deadfinder::VERSION) do |r|
        r.information_uri("https://github.com/hahwul/deadfinder")
        r.rule(
          "DEAD_LINK",
          name: "DeadLink",
          short_description: "Broken or unreachable link",
          full_description: "A link on the scanned page returned an HTTP error status or failed to resolve.",
          help_uri: "https://github.com/hahwul/deadfinder",
          level: Sarif::Level::Warning,
        )

        # A dead scan target is a different finding from a dead link on a live
        # page, so it gets its own rule id. Declared only when there is at
        # least one, to keep a clean run's SARIF unchanged.
        unless dead_targets.empty?
          r.rule(
            "DEAD_TARGET",
            name: "DeadTarget",
            short_description: "Scan target is itself broken or unreachable",
            full_description: "A URL given to deadfinder as a scan target returned an HTTP error status or could not be reached at all.",
            help_uri: "https://github.com/hahwul/deadfinder",
            level: Sarif::Level::Error,
          )
        end
      end
    end

    # Keep the shard's rule metadata and result serialization, but avoid
    # retaining a graph of locations and messages for every finding.
    tool = log.runs.first.tool
    rules = tool.driver.rules.not_nil!
    JSON.build(io, indent: "  ") do |json|
      json.object do
        json.field "version", log.version
        json.field "$schema", log.schema
        json.field "runs" do
          json.array do
            json.object do
              json.field "tool", tool
              # The shard omits results entirely for a clean run.
              if !dead_targets.empty? || output_data.any? { |_, urls| !urls.empty? }
                json.field "results" do
                  json.array { sarif_results(json, rules, output_data, dead_targets) }
                end
              end
            end
          end
        end
      end
    end
  end

  private def self.sarif_location(artifact : Sarif::ArtifactLocation, message : String? = nil) : Sarif::Location
    Sarif::Location.new(
      physical_location: Sarif::PhysicalLocation.new(artifact_location: artifact),
      message: message.try { |text| Sarif::Message.new(text: text) }
    )
  end

  private def self.sarif_results(json : JSON::Builder, rules, output_data, dead_targets) : Nil
    # Serialization is synchronous. Each rule can reuse its own result
    # and location objects, updating only the URIs and message text.
    unless dead_targets.empty?
      page = Sarif::ArtifactLocation.new
      failed = Sarif::Result.new(
        message: Sarif::Message.new, level: Sarif::Level::Error,
        rule_id: "DEAD_TARGET", rule_index: rules.index { |rule| rule.id == "DEAD_TARGET" },
        locations: [sarif_location(page)]
      )
      dead_targets.each do |target, status|
        page.uri = target
        failed.message.text = "Dead target: #{target} (#{status})"
        failed.to_json(json)
      end
    end

    return if output_data.empty?
    link = Sarif::ArtifactLocation.new
    source = Sarif::ArtifactLocation.new
    broken = Sarif::Result.new(
      message: Sarif::Message.new, level: Sarif::Level::Warning,
      rule_id: "DEAD_LINK", rule_index: rules.index { |rule| rule.id == "DEAD_LINK" },
      locations: [sarif_location(link)],
      related_locations: [sarif_location(source, "Referenced from this page")]
    )
    each_report_group(output_data) do |target, urls|
      source.uri = target
      urls.each do |url|
        link.uri = url
        broken.message.text = "Dead link detected: #{url} (found on #{target})"
        broken.to_json(json)
      end
    end
  end

  private def self.write_toml_key(io : IO, key : String) : IO
    # TOML keys with special chars need quoting
    if !key.empty? && key.each_byte.all? { |byte| byte.chr.ascii_alphanumeric? || byte == '_'.ord || byte == '-'.ord }
      io << key
    else
      io << '"' << toml_escape(key) << '"'
    end
  end

  # Escape a string for a TOML basic string. In addition to backslash and
  # double-quote, TOML forbids raw control characters (U+0000..U+001F and
  # U+007F) inside basic strings, so they must be emitted as escapes — otherwise
  # a URL containing an embedded newline/CR would produce unparseable TOML.
  private def self.toml_escape(s : String) : String
    return s unless s.each_byte.any? { |b| b < 0x20 || b == 0x7F || b == '"'.ord || b == '\\'.ord }

    String.build do |io|
      s.each_char do |c|
        case c
        when '\\' then io << "\\\\"
        when '"'  then io << "\\\""
        when '\b' then io << "\\b"
        when '\t' then io << "\\t"
        when '\n' then io << "\\n"
        when '\f' then io << "\\f"
        when '\r' then io << "\\r"
        else
          if c.ord < 0x20 || c.ord == 0x7F
            io << "\\u" << c.ord.to_s(16).rjust(4, '0').upcase
          else
            io << c
          end
        end
      end
    end
  end
end
