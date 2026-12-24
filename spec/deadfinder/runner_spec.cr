require "../spec_helper"

describe Deadfinder::Runner do
  before_each { WebMock.reset }

  describe "#run" do
    it "deduplicates absolute and relative aliases in either fragment order" do
      target = "https://order.test"
      html = %(<a href="/a#x"></a><a href="/a"></a><img src="#{target}/a"><img src="#{target}/a#x">)
      html += %(<a href="/b"></a><a href="/b#y"></a><img src="#{target}/b"><img src="#{target}/b#y">)
      WebMock.stub(:get, target).to_return(body: html)
      args = make_runner_args
      options = default_test_options
      options.concurrency = 1
      options.coverage = true
      %w(a b).each { |path| args[:status_cache]["#{target}/#{path}"] = 404 }
      Deadfinder::Runner.new.run(target, options, **args)
      args[:output][target].should eq ["/a#x", "/a", "/b", "/b#y"].map { |path| target + path }
      args[:coverage_data][target].total.should eq 4
    end

    it "finds broken links (404)" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/broken">Broken</a>
          <a href="http://example.com/valid">Valid</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/broken").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/valid").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target]?.should_not be_nil
      args[:output][target].should contain "http://example.com/broken"
      args[:output][target].should_not contain "http://example.com/valid"
    end

    it "finds multiple broken links" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/dead1">D1</a>
          <a href="http://example.com/dead2">D2</a>
          <a href="http://example.com/ok">OK</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/dead1").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/dead2").to_return(status: 500)
      WebMock.stub(:get, "http://example.com/ok").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target].should contain "http://example.com/dead1"
      args[:output][target].should contain "http://example.com/dead2"
      args[:output][target].should_not contain "http://example.com/ok"
    end

    it "does not flag 3xx as dead by default" do
      target = "http://example.com"
      html = %(<html><body><a href="http://example.com/redirect">R</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/redirect").to_return(status: 301)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      (args[:output][target]? || [] of String).should_not contain "http://example.com/redirect"
    end

    it "flags 3xx as dead when include30x is true" do
      target = "http://example.com"
      html = %(<html><body><a href="http://example.com/redirect">R</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/redirect").to_return(status: 301)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.include30x = true
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target]?.should_not be_nil
      args[:output][target].should contain "http://example.com/redirect"
    end

    it "respects match option - only checks matched URLs" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/broken">Broken</a>
          <a href="http://example.com/valid">Valid</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/broken").to_return(status: 404)
      # valid은 match 안 하므로 stub 불필요하지만 안전하게 추가
      WebMock.stub(:get, "http://example.com/valid").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.match = "broken"
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target]?.should_not be_nil
      args[:output][target].should contain "http://example.com/broken"
    end

    it "respects ignore option - skips ignored URLs" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/broken">Broken</a>
          <a href="http://example.com/valid">Valid</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/broken").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.ignore = "valid"
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target]?.should_not be_nil
      args[:output][target].should contain "http://example.com/broken"
      args[:output][target].should_not contain "http://example.com/valid"
    end

    it "handles invalid match pattern gracefully" do
      target = "http://example.com"
      html = %(<html><body><a href="http://example.com/page">Link</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/page").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.match = "["
      args = make_runner_args

      # Should not raise - error is logged internally
      runner.run(target, options, **args)
    end

    it "handles invalid ignore pattern gracefully" do
      target = "http://example.com"
      html = %(<html><body><a href="http://example.com/page">Link</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/page").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.ignore = "["
      args = make_runner_args

      # Should not raise
      runner.run(target, options, **args)
    end

    it "keeps filtering the page when one URL drives the pattern into PCRE2's match limit" do
      # `(\w|\d)+$` passes the up-front validation, then gives up on a long
      # digit run. That used to abort the filter mid-page: `--ignore` requested
      # every link it was told to skip, and `--match` widened to the whole page.
      target = "http://limit.test/page"
      pattern = "/private/(\\w|\\d)+$"
      html = <<-HTML
        <html><body>
          <a href="/private/logout">logout</a>
          <a href="/private/#{"1234567890" * 4}.x">poison</a>
          <a href="/private/#{"1234567890" * 4}.y">poison</a>
          <a href="/private/delete">delete</a>
          <a href="/public/ok">ok</a>
          <img src="/private/tracking">
        </body></html>
      HTML
      requested = [] of String
      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:any, /limit\.test\/(private|public)\//).to_return do |request|
        requested << request.path
        HTTP::Client::Response.new(200)
      end

      log = IO::Memory.new
      options = default_test_options
      options.silent = false
      options.ignore = pattern
      was_silent = Deadfinder::Logger.silent?
      Deadfinder::Logger.silent = false
      begin
        Deadfinder::Logger.with_buffer(log) { Deadfinder::Runner.new.run(target, options, **make_runner_args) }
      ensure
        Deadfinder::Logger.silent = was_silent
      end
      requested.should eq ["/public/ok"]
      # Reported once for the page, not once per poisoned link.
      log.to_s.scan("Ignore pattern").size.should eq 1

      requested.clear
      options = default_test_options
      options.match = pattern
      Deadfinder::Runner.new.run(target, options, **make_runner_args)
      requested.sort.should eq ["/private/delete", "/private/logout", "/private/tracking"]
    end

    it "handles target fetch failure gracefully" do
      target = "http://unreachable.invalid"
      WebMock.stub(:get, target).to_return(status: 500, body: "")

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      # Should not raise
      runner.run(target, options, **args)
    end

    it "extracts links from all 7 HTML element types" do
      target = "http://example.com"
      html = <<-HTML
        <html>
        <head>
          <script src="http://example.com/script.js"></script>
          <link href="http://example.com/style.css">
        </head>
        <body>
          <a href="http://example.com/page">Link</a>
          <iframe src="http://example.com/frame"></iframe>
          <form action="http://example.com/submit"></form>
          <object data="http://example.com/object.swf"></object>
          <embed src="http://example.com/embed.swf">
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/script.js").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/style.css").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/page").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/frame").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/submit").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/object.swf").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/embed.swf").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      dead = args[:output][target]
      dead.should contain "http://example.com/script.js"
      dead.should contain "http://example.com/style.css"
      dead.should contain "http://example.com/page"
      dead.should contain "http://example.com/frame"
      dead.should contain "http://example.com/submit"
      dead.should contain "http://example.com/object.swf"
      dead.should contain "http://example.com/embed.swf"
    end

    it "resolves relative URLs against target" do
      target = "http://example.com/docs/"
      html = %(<html><body><a href="/about">About</a><a href="page.html">Page</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/about").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/docs/page.html").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      dead = args[:output][target]
      dead.should contain "http://example.com/about"
      dead.should contain "http://example.com/docs/page.html"
    end

    it "skips mailto/tel/data scheme links" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="mailto:test@example.com">Mail</a>
          <a href="tel:1234567890">Tel</a>
          <a href="data:text/plain,hello">Data</a>
          <a href="http://example.com/real">Real</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/real").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      # No dead links from special schemes, and no errors
      dead = args[:output][target]? || [] of String
      dead.should_not contain "mailto:test@example.com"
      dead.should_not contain "tel:1234567890"
    end

    it "deduplicates URLs" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/dup">Link1</a>
          <a href="http://example.com/dup">Link2</a>
          <a href="http://example.com/dup">Link3</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/dup").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      # Should appear only once in output
      args[:output][target].count("http://example.com/dup").should eq 1
    end

    it "tracks coverage data when coverage is enabled" do
      target = "http://example.com"
      html = <<-HTML
        <html><body>
          <a href="http://example.com/dead">Dead</a>
          <a href="http://example.com/ok1">Ok1</a>
          <a href="http://example.com/ok2">Ok2</a>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/dead").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/ok1").to_return(status: 200)
      WebMock.stub(:get, "http://example.com/ok2").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.coverage = true
      args = make_runner_args

      runner.run(target, options, **args)

      cov = args[:coverage_data][target]
      cov.total.should eq 3
      cov.dead.should eq 1
      cov.status_counts["404"].should eq 1
      cov.status_counts["200"].should eq 2
    end

    it "does not track coverage when coverage is disabled" do
      target = "http://example.com"
      html = %(<html><body><a href="http://example.com/page">L</a></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/page").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.coverage = false
      args = make_runner_args

      runner.run(target, options, **args)

      args[:coverage_data][target]?.should be_nil
    end

    it "handles empty HTML page with no links" do
      target = "http://example.com"
      WebMock.stub(:get, target).to_return(body: "<html><body></body></html>")

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      (args[:output][target]? || [] of String).should be_empty
    end

    it "does not deadlock when scanning a page with more links than the channel buffer size (1000)" do
      target = "http://example.com/large"

      # Generate 1050 links
      links_html = (1..1050).map { |i| "<a href='http://example.com/link-#{i}'>L#{i}</a>" }.join("\n")
      html = "<html><body>#{links_html}</body></html>"

      WebMock.stub(:get, target).to_return(body: html)

      # Mock all 1050 link targets to return 200 OK quickly
      (1..1050).each do |i|
        WebMock.stub(:get, "http://example.com/link-#{i}").to_return(status: 200)
      end

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.concurrency = 10
      args = make_runner_args

      # This should finish successfully and NOT deadlock
      runner.run(target, options, **args)

      (args[:output][target]? || [] of String).should be_empty
    end

    it "does not hang when concurrency is 0 (clamps to at least one worker)" do
      target = "http://example.com/zero"
      html = %(<html><body><a href="http://example.com/x">x</a></body></html>)
      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://example.com/x").to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.concurrency = 0
      args = make_runner_args

      # With the unclamped code this blocked forever on results.receive.
      runner.run(target, options, **args)

      (args[:output][target]? || [] of String).should be_empty
    end

    it "attributes a shared dead link to every referencing page and fetches it once" do
      page_a = "http://multi.test/a"
      page_b = "http://multi.test/b"
      dead = "http://multi.test/dead"

      WebMock.stub(:get, page_a).to_return(body: %(<html><body><a href="#{dead}">x</a></body></html>))
      WebMock.stub(:get, page_b).to_return(body: %(<html><body><a href="#{dead}">y</a></body></html>))

      fetch_count = 0
      WebMock.stub(:get, dead).to_return do
        fetch_count += 1
        HTTP::Client::Response.new(404, "")
      end

      options = default_test_options
      args = make_runner_args

      # Same output/status_cache shared across both target runs (as in real runs).
      Deadfinder::Runner.new.run(page_a, options, **args)
      Deadfinder::Runner.new.run(page_b, options, **args)

      args[:output][page_a].should contain dead
      args[:output][page_b].should contain dead # previously only page_a got it
      fetch_count.should eq 1                   # but the URL is fetched only once
    end

    it "records a URL once per page when distinct links resolve to the same URL" do
      target = "http://dedup.test/"
      html = <<-HTML
        <html><body>
          <a href="/dead">absolute</a>
          <a href="dead">relative</a>
          <a href="./dead">dot-relative</a>
        </body></html>
      HTML
      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://dedup.test/dead").to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.run(target, options, **args)

      args[:output][target].count("http://dedup.test/dead").should eq 1
    end
  end

  describe ".each_concurrently" do
    it "handles every item, including falsy ones, with more workers than items" do
      got = [] of Bool
      Deadfinder.each_concurrently([true, false, true, false], 10) { |b| got << b }
      got.sort_by(&.hash).should eq [true, false, true, false].sort_by(&.hash)
    end

    it "returns at once for an empty list" do
      called = false
      Deadfinder.each_concurrently([] of String, 4) { called = true }
      called.should be_false
    end

    it "processes a single-worker queue in the caller with its log buffer" do
      parent = Fiber.current
      buffer = IO::Memory.new
      seen = [] of Tuple(Fiber, IO::Memory?)
      Deadfinder::Logger.with_buffer(buffer) do
        Deadfinder.each_concurrently([1, 2], 1) do |_|
          seen << {Fiber.current, Deadfinder::Logger.current_buffer}
        end
      end
      seen.should eq([{parent, buffer}, {parent, buffer}])
    end

    it "fills the worker budget for blocking jobs and inherits the caller buffer" do
      buffer = IO::Memory.new
      ready = Channel(IO::Memory?).new(4)
      release = Channel(Nil).new(4)
      done = Channel(Nil).new
      spawn do
        Deadfinder::Logger.with_buffer(buffer) do
          Deadfinder.each_concurrently((1..4).to_a, 4) do |_|
            ready.send(Deadfinder::Logger.current_buffer)
            release.receive
          end
        end
        done.send(nil)
      end
      4.times do
        select
        when current = ready.receive
          current.should be buffer
        when timeout(2.seconds)
          fail "worker did not start"
        end
      end
      4.times { release.send(nil) }
      done.receive
    end

    it "walks a Hash as key/value pairs" do
      seen = [] of String
      Deadfinder.each_concurrently({"a" => 1, "b" => 2}, 2) { |(k, v)| seen << "#{k}#{v}" }
      seen.sort.should eq ["a1", "b2"]
    end

    it "finishes the queue when every worker hits an exception" do
      completed = [] of Int32
      Deadfinder.each_concurrently((1..100).to_a, 2) do |item|
        raise "bad item" if item <= 2
        completed << item
      end
      completed.sort.should eq((3..100).to_a)
    end

    it "still returns when the block raises" do
      done = Channel(Nil).new
      spawn do
        Deadfinder.each_concurrently([1, 2, 3], 3) { |i| raise "boom" if i == 2 }
        done.send(nil)
      end
      select
      when done.receive
      when timeout(2.seconds)
        fail "each_concurrently hung after a raising block"
      end
    end
  end

  describe "#check_request" do
    it "detects 404 as broken link" do
      target = "http://example.com"
      url = "http://example.com/broken"

      WebMock.stub(:get, url).to_return(status: 404)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      args[:output][target].should contain url
    end

    it "detects 500 as broken link" do
      target = "http://example.com"
      url = "http://example.com/error"

      WebMock.stub(:get, url).to_return(status: 500)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      args[:output][target].should contain url
    end

    it "does not flag 200 as broken" do
      target = "http://example.com"
      url = "http://example.com/ok"

      WebMock.stub(:get, url).to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      (args[:output][target]? || [] of String).should_not contain url
    end

    it "does not flag 301 as broken without include30x" do
      target = "http://example.com"
      url = "http://example.com/moved"

      WebMock.stub(:get, url).to_return(status: 301)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.include30x = false
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      (args[:output][target]? || [] of String).should_not contain url
    end

    it "flags 301 as broken with include30x" do
      target = "http://example.com"
      url = "http://example.com/moved"

      WebMock.stub(:get, url).to_return(status: 301)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.include30x = true
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      args[:output][target].should contain url
    end

    it "reuses a cached status without re-fetching, still attributing it to the target" do
      target = "http://example.com"
      url = "http://example.com/cached"

      # No WebMock stub on purpose: if the worker tried to fetch, WebMock raises.
      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args
      # Pre-populate the status cache as if a previous page already checked it.
      args[:status_cache][url] = 404

      runner.check_request(*job_for(url), target, options, **args)

      # The cached dead status is attributed to this target without a 2nd request.
      args[:output][target].should contain url
    end

    it "processes multiple jobs sequentially" do
      target = "http://example.com"

      WebMock.stub(:get, "http://example.com/a").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/b").to_return(status: 200)
      WebMock.stub(:get, "http://example.com/c").to_return(status: 503)

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      ["http://example.com/a", "http://example.com/b", "http://example.com/c"].each do |url|
        runner.check_request(*job_for(url), target, options, **args)
      end

      dead = args[:output][target]
      dead.should contain "http://example.com/a"
      dead.should_not contain "http://example.com/b"
      dead.should contain "http://example.com/c"
    end

    it "tracks coverage with status counts" do
      target = "http://example.com"

      WebMock.stub(:get, "http://example.com/ok").to_return(status: 200)
      WebMock.stub(:get, "http://example.com/not-found").to_return(status: 404)
      WebMock.stub(:get, "http://example.com/server-err").to_return(status: 500)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.coverage = true
      args = make_runner_args

      ["http://example.com/ok", "http://example.com/not-found", "http://example.com/server-err"].each do |url|
        runner.check_request(*job_for(url), target, options, **args)
      end

      cov = args[:coverage_data][target]
      cov.total.should eq 3
      cov.dead.should eq 2
      cov.status_counts["200"].should eq 1
      cov.status_counts["404"].should eq 1
      cov.status_counts["500"].should eq 1
    end

    it "sends worker_headers with requests" do
      target = "http://example.com"
      url = "http://example.com/authed"

      WebMock.stub(:get, url)
        .with(headers: {"Authorization" => "Bearer token123"})
        .to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.worker_headers = ["Authorization: Bearer token123"]
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      # Should not be in dead links (200 response with correct headers)
      (args[:output][target]? || [] of String).should_not contain url
    end

    it "honors a User-Agent supplied via headers instead of the default" do
      target = "http://example.com"
      url = "http://example.com/ua"
      WebMock.stub(:get, url)
        .with(headers: {"User-Agent" => "my-custom-agent"})
        .to_return(status: 200)

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.worker_headers = ["User-Agent: my-custom-agent"]
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      # 200 only matches when the custom UA is sent; if the default UA overrode
      # it, WebMock would not match, the request would raise, and url would be
      # recorded as dead.
      (args[:output][target]? || [] of String).should_not contain url
    end

    it "detects socket/connection exceptions as broken links" do
      target = "http://example.com"
      url = "http://example.com/timeout"

      WebMock.stub(:get, url).to_return { raise IO::TimeoutError.new("Connection timeout") }

      runner = Deadfinder::Runner.new
      options = default_test_options
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      # Should be flagged as broken and present in the output
      args[:output][target].should contain url
    end

    it "tracks error/exception coverage when coverage is enabled" do
      target = "http://example.com"
      url = "http://example.com/connrefused"

      WebMock.stub(:get, url).to_return { raise Socket::Error.new("Connection refused") }

      runner = Deadfinder::Runner.new
      options = default_test_options
      options.coverage = true
      args = make_runner_args

      runner.check_request(*job_for(url), target, options, **args)

      cov = args[:coverage_data][target]
      cov.total.should eq 1
      cov.dead.should eq 1
      cov.status_counts["error"].should eq 1
    end
  end
end

describe Deadfinder::Runner do
  before_each { WebMock.reset }

  describe "#run redirect handling" do
    it "follows a redirected target page instead of parsing an empty body" do
      WebMock.stub(:get, "http://moved.test/")
        .to_return(status: 301, headers: {"Location" => "http://moved.test/home"})
      WebMock.stub(:get, "http://moved.test/home")
        .to_return(body: %(<html><body><a href="http://moved.test/dead">d</a></body></html>))
      WebMock.stub(:get, "http://moved.test/dead").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run("http://moved.test/", default_test_options, **args)

      # Output stays keyed by the target the user asked for.
      args[:output]["http://moved.test/"].should contain "http://moved.test/dead"
    end

    it "resolves relative links against the post-redirect location" do
      WebMock.stub(:get, "http://rel.test/old")
        .to_return(status: 302, headers: {"Location" => "http://rel.test/new/page"})
      WebMock.stub(:get, "http://rel.test/new/page")
        .to_return(body: %(<html><body><a href="sibling">s</a></body></html>))
      WebMock.stub(:get, "http://rel.test/new/sibling").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run("http://rel.test/old", default_test_options, **args)

      args[:output]["http://rel.test/old"].should eq ["http://rel.test/new/sibling"]
    end

    it "records a target stuck in a redirect loop as dead instead of as an empty page" do
      reset_deadfinder_state
      requests = 0
      WebMock.stub(:get, "http://stuck.test/loop").to_return do
        requests += 1
        HTTP::Client::Response.new(302, body: "", headers: HTTP::Headers{"Location" => "/loop"})
      end

      # Retries on: a loop is a property of the site and must not be retried.
      options = default_test_options
      options.retries = 2
      Deadfinder::Runner.new.run("http://stuck.test/loop", options, **make_runner_args)

      Deadfinder.dead_targets.should eq({"http://stuck.test/loop" => "error"})
      requests.should eq 1
    end

    it "records a target that outruns the redirect hop limit as dead" do
      reset_deadfinder_state
      requests = 0
      WebMock.stub(:get, /^http:\/\/hops\.test\//).to_return do
        requests += 1
        HTTP::Client::Response.new(302, body: "", headers: HTTP::Headers{"Location" => "/hop/#{requests}"})
      end

      Deadfinder::Runner.new.run("http://hops.test/hop/0", default_test_options, **make_runner_args)

      Deadfinder.dead_targets.should eq({"http://hops.test/hop/0" => "error"})
      requests.should eq Deadfinder::HttpClient::MAX_REDIRECTS + 1
    end

    it "records a sitemap stuck in a redirect loop as dead" do
      reset_deadfinder_state
      WebMock.stub(:get, "http://stuck.test/sitemap.xml")
        .to_return(status: 301, headers: {"Location" => "/sitemap.xml"})

      Deadfinder.run_sitemap("http://stuck.test/sitemap.xml", default_test_options)

      Deadfinder.dead_targets.should eq({"http://stuck.test/sitemap.xml" => "error"})
    end

    it "keeps a 3xx that is a legitimate final answer out of the dead targets" do
      reset_deadfinder_state
      WebMock.stub(:get, "http://final.test/choices").to_return(status: 300, body: "")
      WebMock.stub(:get, "http://final.test/ftp")
        .to_return(status: 302, headers: {"Location" => "ftp://final.test/file"})

      options = default_test_options
      Deadfinder::Runner.new.run("http://final.test/choices", options, **make_runner_args)
      Deadfinder::Runner.new.run("http://final.test/ftp", options, **make_runner_args)

      Deadfinder.dead_targets.should be_empty
    end

    it "still reports link redirects verbatim without following them" do
      followed = false
      WebMock.stub(:get, "http://link.test/")
        .to_return(body: %(<html><body><a href="http://link.test/moved">m</a></body></html>))
      WebMock.stub(:get, "http://link.test/moved")
        .to_return(status: 301, headers: {"Location" => "http://link.test/final"})
      WebMock.stub(:get, "http://link.test/final").to_return do
        followed = true
        HTTP::Client::Response.new(200, body: "")
      end

      options = default_test_options
      options.include30x = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://link.test/", options, **args)

      followed.should be_false
      args[:output]["http://link.test/"].should contain "http://link.test/moved"
    end
  end

  describe "#run base href handling" do
    it "resolves relative links against <base href>" do
      html = %(<html><head><base href="http://base.test/docs/"></head><body><a href="guide">g</a></body></html>)
      WebMock.stub(:get, "http://base.test/index.html").to_return(body: html)
      WebMock.stub(:get, "http://base.test/docs/guide").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run("http://base.test/index.html", default_test_options, **args)

      args[:output]["http://base.test/index.html"].should eq ["http://base.test/docs/guide"]
    end

    it "accepts a relative <base href>" do
      html = %(<html><head><base href="/docs/"></head><body><a href="guide">g</a></body></html>)
      WebMock.stub(:get, "http://relbase.test/a/index.html").to_return(body: html)
      WebMock.stub(:get, "http://relbase.test/docs/guide").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run("http://relbase.test/a/index.html", default_test_options, **args)

      args[:output]["http://relbase.test/a/index.html"].should eq ["http://relbase.test/docs/guide"]
    end

    it "uses the page URL when the first <base href> is empty" do
      html = %(<html><head><base href=""><base href="/other/"></head><body><a href="guide">g</a></body></html>)
      WebMock.stub(:get, "http://emptybase.test/a/index.html").to_return(body: html)
      WebMock.stub(:get, "http://emptybase.test/a/guide").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run("http://emptybase.test/a/index.html", default_test_options, **args)

      args[:output]["http://emptybase.test/a/index.html"].should eq ["http://emptybase.test/a/guide"]
    end
  end

  describe "#run fragment handling" do
    it "counts every fragment of a failed request under one error status" do
      request = "https://offline.test/doc"
      urls = Array.new(500) { |i| "#{request}#part-#{i}" }
      args = make_runner_args
      args[:status_cache][request] = Deadfinder::Runner::ERROR_STATUS
      options = default_test_options
      options.coverage = true
      target = "https://example.test"
      Deadfinder::Runner.new.check_request(request, urls, target, options, **args)
      args[:output][target].should eq urls
      coverage = args[:coverage_data][target]
      coverage.total.should eq 500
      coverage.dead.should eq 500
      coverage.status_counts.should eq({"error" => 500})
    end

    it "requests a URL once for links that differ only by fragment" do
      requests = 0
      html = %(<html><body>
        <a href="http://frag.test/guide#install">i</a>
        <a href="http://frag.test/guide#usage">u</a>
      </body></html>)
      WebMock.stub(:get, "http://frag.test/index.html").to_return(body: html)
      WebMock.stub(:get, "http://frag.test/guide").to_return do
        requests += 1
        HTTP::Client::Response.new(404, body: "")
      end

      options = default_test_options
      options.coverage = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://frag.test/index.html", options, **args)

      requests.should eq 1
      # Both link instances are still reported, so the user can find each one.
      args[:output]["http://frag.test/index.html"].sort.should eq [
        "http://frag.test/guide#install",
        "http://frag.test/guide#usage",
      ]
      coverage = args[:coverage_data]["http://frag.test/index.html"]
      coverage.total.should eq 2
      coverage.dead.should eq 2
      coverage.status_counts.should eq({"404" => 2})
    end
  end

  describe "#run cross-target request de-duplication" do
    it "requests a URL shared by two concurrently scanned targets only once" do
      link = %(<a href="http://shared.test/x">s</a>)
      WebMock.stub(:get, "http://a.test").to_return(body: "<html><body>#{link}</body></html>")
      WebMock.stub(:get, "http://b.test").to_return(body: "<html><body>#{link}</body></html>")
      # Sleeping inside the stub yields the fiber mid-request, which is exactly
      # the window in which the second target used to issue a duplicate request:
      # both miss the status cache, because neither has written it yet.
      shared = WebMock.stub(:get, "http://shared.test/x").to_return do
        sleep 20.milliseconds
        HTTP::Client::Response.new(404, body: "")
      end

      options = default_test_options
      args = make_runner_args
      runner = Deadfinder::Runner.new

      done = Channel(Nil).new
      ["http://a.test", "http://b.test"].each do |target|
        spawn do
          runner.run(target, options, **args)
          done.send(nil)
        end
      end
      2.times { done.receive }

      shared.calls.should eq 1
      # The second requester still gets the status attributed to its own target
      # rather than silently dropping the link.
      args[:output]["http://a.test"].should contain "http://shared.test/x"
      args[:output]["http://b.test"].should contain "http://shared.test/x"
      args[:status_cache]["http://shared.test/x"].should eq 404
    end

    it "lets a waiter fall through to its own request when the fetch failed" do
      link = %(<a href="http://unreachable.test/x">s</a>)
      WebMock.stub(:get, "http://c.test").to_return(body: "<html><body>#{link}</body></html>")
      WebMock.stub(:get, "http://d.test").to_return(body: "<html><body>#{link}</body></html>")
      # No stub for unreachable.test: every fetch raises, so the owner records
      # ERROR_STATUS. The in-flight entry must still be cleared, otherwise the
      # waiter would block on a channel nobody ever closes.
      options = default_test_options
      args = make_runner_args
      runner = Deadfinder::Runner.new

      done = Channel(Nil).new
      ["http://c.test", "http://d.test"].each do |target|
        spawn do
          runner.run(target, options, **args)
          done.send(nil)
        end
      end
      2.times { done.receive }

      args[:status_cache]["http://unreachable.test/x"].should eq Deadfinder::Runner::ERROR_STATUS
      args[:output]["http://c.test"].should contain "http://unreachable.test/x"
      args[:output]["http://d.test"].should contain "http://unreachable.test/x"
    end
  end
end

describe Deadfinder::RequestPermits do
  it "never lets more than `size` blocks run at once" do
    permits = Deadfinder::RequestPermits.new(3)
    inflight = 0
    peak = 0
    done = Channel(Nil).new

    10.times do
      spawn do
        permits.acquire do
          inflight += 1
          peak = inflight if inflight > peak
          sleep 2.milliseconds
          inflight -= 1
        end
        done.send(nil)
      end
    end
    10.times { done.receive }

    peak.should eq 3
    inflight.should eq 0
  end

  it "hands permits to waiters after failing jobs under contention" do
    permits = Deadfinder::RequestPermits.new(2)
    active = 0
    peak = 0
    completed = 0
    Deadfinder.each_concurrently((1..200).to_a, 20) do |i|
      begin
        permits.acquire do
          active += 1
          peak = Math.max(peak, active)
          Fiber.yield
          active -= 1
          raise "retry" if i.even?
          completed += 1
        end
      rescue
      end
    end
    peak.should eq 2
    completed.should eq 100
    permits.acquire { permits.acquire { 42 } }.should eq 42
  end

  it "uses a large configured limit without reserving one slot per permit" do
    permits = Deadfinder::RequestPermits.new(Int32::MAX)
    permits.acquire { permits.acquire { 42 } }.should eq 42
  end

  it "clamps a non-positive size to one" do
    Deadfinder::RequestPermits.new(0).size.should eq 1
    Deadfinder::RequestPermits.new(-5).size.should eq 1
  end

  it "returns the permit when the block raises" do
    permits = Deadfinder::RequestPermits.new(1)
    expect_raises(Exception, "boom") { permits.acquire { raise "boom" } }
    # The slot has to be free again; otherwise the next acquire hangs forever.
    permits.acquire { 42 }.should eq 42
  end

  it "reuses one pool per size so every target draws from the same budget" do
    pool = Deadfinder::Runner.permits(7)
    pool.size.should eq 7
    Deadfinder::Runner.permits(7).should be pool
    Deadfinder::Runner.permits(9).should_not be pool
    minimum_pool = Deadfinder::Runner.permits(1)
    Deadfinder::Runner.permits(0).should be minimum_pool
  end
end

describe Deadfinder::Runner do
  before_each { WebMock.reset }

  describe "#run media and image extraction" do
    it "extracts img/source/video/audio/track/area resources" do
      target = "http://media.test/"
      html = <<-HTML
        <html><body>
          <img src="/i.png">
          <picture><source srcset="/p.webp"></picture>
          <video src="/v.mp4" poster="/poster.jpg">
            <source src="/v.webm">
            <track src="/subs.vtt">
          </video>
          <audio src="/a.mp3"></audio>
          <map><area href="/region"></map>
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      %w[/i.png /p.webp /v.mp4 /poster.jpg /v.webm /subs.vtt /a.mp3 /region].each do |path|
        WebMock.stub(:get, "http://media.test#{path}").to_return(status: 404)
      end

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      dead = args[:output][target]
      dead.should contain "http://media.test/i.png"
      dead.should contain "http://media.test/p.webp"
      dead.should contain "http://media.test/v.mp4"
      dead.should contain "http://media.test/poster.jpg"
      dead.should contain "http://media.test/v.webm"
      dead.should contain "http://media.test/subs.vtt"
      dead.should contain "http://media.test/a.mp3"
      dead.should contain "http://media.test/region"
      dead.size.should eq 8
    end

    it "still extracts the seven original element types" do
      target = "http://legacy.test/"
      html = <<-HTML
        <html><head>
          <script src="/s.js"></script>
          <link href="/s.css">
        </head><body>
          <a href="/page">a</a>
          <iframe src="/frame"></iframe>
          <form action="/submit"></form>
          <object data="/o.swf"></object>
          <embed src="/e.swf">
        </body></html>
      HTML

      WebMock.stub(:get, target).to_return(body: html)
      %w[/s.js /s.css /page /frame /submit /o.swf /e.swf].each do |path|
        WebMock.stub(:get, "http://legacy.test#{path}").to_return(status: 404)
      end

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      args[:output][target].size.should eq 7
    end
  end

  describe "#run srcset parsing" do
    it "extracts each candidate URL and drops the descriptors" do
      target = "http://srcset.test/"
      html = %(<html><body><img srcset="/img-480.png 480w, /img-2x.png 2x"></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://srcset.test/img-480.png").to_return(status: 404)
      WebMock.stub(:get, "http://srcset.test/img-2x.png").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      args[:output][target].sort.should eq [
        "http://srcset.test/img-2x.png",
        "http://srcset.test/img-480.png",
      ]
    end

    it "keeps commas that belong to the URL instead of splitting on them" do
      target = "http://comma.test/"
      html = %(<html><body><img srcset="/a,b.png 1x, /c.png 2x"></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://comma.test/a,b.png").to_return(status: 404)
      WebMock.stub(:get, "http://comma.test/c.png").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      args[:output][target].sort.should eq [
        "http://comma.test/a,b.png",
        "http://comma.test/c.png",
      ]
    end

    it "splits candidates that carry no descriptor at all" do
      target = "http://nodesc.test/"
      html = %(<html><body><source srcset="  /a.png ,   /b.png  "></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://nodesc.test/a.png").to_return(status: 404)
      WebMock.stub(:get, "http://nodesc.test/b.png").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      args[:output][target].sort.should eq [
        "http://nodesc.test/a.png",
        "http://nodesc.test/b.png",
      ]
    end

    it "keeps UTF-8 and embedded commas across parenthesized descriptors" do
      target = "http://images.test/"
      html = %(<img srcset="/한,글.png calc(1,2), /雪.png,, /end.png 2x">)
      WebMock.stub(:get, target).to_return(body: html)
      args = make_runner_args
      expected = %w(한,글.png 雪.png end.png).map { |name| target + name }
      expected.each { |url| args[:status_cache][url] = 404 }
      Deadfinder::Runner.new.run(target, default_test_options, **args)
      args[:output][target].sort.should eq expected.sort
    end

    it "ignores an empty or whitespace-only srcset" do
      target = "http://empty.test/"
      html = %(<html><body><img srcset="   ,  , "><img src="/real.png"></body></html>)

      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "http://empty.test/real.png").to_return(status: 404)

      args = make_runner_args
      Deadfinder::Runner.new.run(target, default_test_options, **args)

      args[:output][target].should eq ["http://empty.test/real.png"]
    end
  end

  describe "#run anchor checking" do
    doc = %(<html><body><h1 id="install">i</h1><a name="legacy"></a><div id="\u{d55c}\u{ae00}"></div></body></html>)

    # The per-document id cache is run-wide; an example must not inherit it.
    before_each { Deadfinder::Runner.reset_shared_state }

    it "recognizes both ID and name on anchors and ignores other names" do
      target = "https://both.test/page"
      html = %(<a id="a" name="b"></a><div id="c" name="d"></div>)
      html += %(<a href="#a"></a><a href="#b"></a><a href="#c"></a><a href="#d"></a>)
      WebMock.stub(:get, target).to_return(body: html)
      args = make_runner_args
      options = default_test_options
      options.check_anchors = true
      Deadfinder::Runner.new.run(target, options, **args)
      args[:output][target].should eq ["#{target}#d"]
    end

    it "does not check fragments unless --check-anchors is given" do
      WebMock.stub(:get, "http://anchor.test/")
        .to_return(body: %(<html><body><a href="/guide#nope">n</a></body></html>))
      WebMock.stub(:get, "http://anchor.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      args = make_runner_args
      Deadfinder::Runner.new.run("http://anchor.test/", default_test_options, **args)

      (args[:output]["http://anchor.test/"]? || [] of String).should be_empty
    end

    it "deduplicates explicit and fragment-only aliases before counting missing IDs" do
      target = "https://aliases.test/page"
      html = %(<a href="#x">one</a><a href="/page#x">two</a><a href="#%79">three</a><div id="y"></div>)
      page = WebMock.stub(:get, target).to_return(body: html)
      args = make_runner_args
      options = default_test_options
      options.check_anchors = options.coverage = true
      Deadfinder::Runner.new.run(target, options, **args)
      page.calls.should eq 1
      args[:output][target].should eq ["#{target}#x"]
      coverage = args[:coverage_data][target]
      coverage.status_counts.should eq({"200" => 2})
      coverage.dead.should eq 1
    end

    it "splits UTF-8 paths, IDs and text directives without changing the request key" do
      target = "http://utf8.test/"
      WebMock.stub(:get, target).to_return(body: %(<a href="/文#한글:~:text=文">ok</a><a href="/文#없는">missing</a>))
      WebMock.stub(:get, "http://utf8.test/%E6%96%87").to_return(body: %(<p id="한글">ok</p>), headers: {"Content-Type" => "text/html"})
      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run(target, options, **args)
      args[:status_cache].should eq({"http://utf8.test/文" => 200})
      args[:output][target].should eq ["http://utf8.test/文#없는"]
    end

    it "reports a fragment with no matching id as dead" do
      WebMock.stub(:get, "http://anchor.test/")
        .to_return(body: %(<html><body><a href="/guide#nope">n</a></body></html>))
      WebMock.stub(:get, "http://anchor.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://anchor.test/", options, **args)

      args[:output]["http://anchor.test/"].should eq ["http://anchor.test/guide#nope"]
    end

    it "accepts a fragment matching an id, a legacy <a name>, or a percent-encoded id" do
      html = %(<html><body>
        <a href="/guide#install">a</a>
        <a href="/guide#legacy">b</a>
        <a href="/guide#%ED%95%9C%EA%B8%80">c</a>
      </body></html>)
      WebMock.stub(:get, "http://ok-anchor.test/").to_return(body: html)
      WebMock.stub(:get, "http://ok-anchor.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://ok-anchor.test/", options, **args)

      (args[:output]["http://ok-anchor.test/"]? || [] of String).should be_empty
    end

    it "treats #top, encoded #top and an empty fragment as valid by definition" do
      html = %(<html><body>
        <a href="#%74op">same-page encoded top</a>
        <a href="/guide#top">t</a>
        <a href="/guide#TOP">T</a>
        <a href="/guide#T%4FP">encoded top</a>
        <a href="/guide#">e</a>
      </body></html>)
      WebMock.stub(:get, "http://top.test/").to_return(body: html)
      WebMock.stub(:get, "http://top.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://top.test/", options, **args)

      (args[:output]["http://top.test/"]? || [] of String).should be_empty
    end

    it "leaves hash-route fragments alone" do
      html = %(<html><body>
        <a href="#/quickstart">docsify route</a>
        <a href="#!/home">hashbang route</a>
        <a href="/guide#/usage">route on another page</a>
        <a href="/guide#%2Fencoded">encoded route</a>
      </body></html>)
      WebMock.stub(:get, "http://route.test/").to_return(body: html)
      WebMock.stub(:get, "http://route.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://route.test/", options, **args)

      (args[:output]["http://route.test/"]? || [] of String).should be_empty
    end

    it "verifies only the id in front of a text-fragment directive" do
      html = %(<html><body>
        <a href="/guide#:~:text=hello">directive only</a>
        <a href="/guide#install:~:text=hello">id + directive</a>
        <a href="/guide#top:~:text=hello">top + directive</a>
        <a href="/guide#nope:~:text=hello">missing id + directive</a>
      </body></html>)
      WebMock.stub(:get, "http://textfrag.test/").to_return(body: html)
      WebMock.stub(:get, "http://textfrag.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://textfrag.test/", options, **args)

      args[:output]["http://textfrag.test/"].should eq ["http://textfrag.test/guide#nope:~:text=hello"]
    end

    it "uses the final explicit GET for fragment checks across targets" do
      attempts = 0
      url = "http://captured.test/doc"
      WebMock.stub(:get, url).to_return do
        attempts += 1
        if attempts == 1
          HTTP::Client::Response.new(503, body: "busy")
        else
          HTTP::Client::Response.new(200, body: doc, headers: HTTP::Headers{"Content-Type" => "text/html"})
        end
      end
      options = default_test_options
      options.retries = 1
      options.check_anchors = options.coverage = true
      options.http_method = "get"
      args = make_runner_args
      %w(a b).each do |path|
        target = "http://captured.test/#{path}"
        WebMock.stub(:get, target).to_return(body: %(<a href="/doc#install"></a><a href="/doc#absent"></a>))
        Deadfinder::Runner.new.run(target, options, **args)
        args[:output][target].should eq [url + "#absent"]
        args[:coverage_data][target].status_counts.should eq({"200" => 2})
      end
      attempts.should eq 2
    end

    it "distinguishes markup-free HTML from an opaque document in GET mode" do
      target = "http://plain.test/"
      WebMock.stub(:get, target).to_return(body: %(<a href="/html#id"></a><a href="/data#id"></a>))
      html = WebMock.stub(:get, target + "html").to_return(body: "plain", headers: {"Content-Type" => "text/html"})
      data = WebMock.stub(:get, target + "data").to_return(body: "plain", headers: {"Content-Type" => "text/plain"})
      options = default_test_options
      options.check_anchors = true
      options.http_method = "get"
      args = make_runner_args
      Deadfinder::Runner.new.run(target, options, **args)
      html.calls.should eq 1
      data.calls.should eq 1
      args[:output][target].should eq [target + "html#id"]
    end

    it "opens the linked document once no matter how many fragments point at it" do
      requests = 0
      html = %(<html><body>
        <a href="/guide#install">a</a>
        <a href="/guide#nope1">b</a>
        <a href="/guide#nope2">c</a>
      </body></html>)
      WebMock.stub(:get, "http://once.test/").to_return(body: html)
      WebMock.stub(:get, "http://once.test/guide").to_return do
        requests += 1
        HTTP::Client::Response.new(200, body: doc, headers: HTTP::Headers{"Content-Type" => "text/html"})
      end

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://once.test/", options, **args)

      # One status check for the link pass plus one body read for the anchor
      # pass — not one per fragment.
      requests.should eq 2
      args[:output]["http://once.test/"].sort.should eq [
        "http://once.test/guide#nope1",
        "http://once.test/guide#nope2",
      ]
    end

    same_page = %(<html><body>
      <h1 id="install">i</h1><a name="legacy"></a>
      <a href="#install">present</a>
      <a href="#legacy">present, legacy name</a>
      <a href="#nope">missing</a>
      <a href="#nope">missing, linked twice</a>
      <a href="#">empty</a>
      <a href="#top">top</a>
      <a href="#TOP">TOP</a>
      <a href="#:~:text=hello">directive only</a>
      <a href="/other">o</a>
    </body></html>)

    it "verifies same-page fragments against the page itself, without another request" do
      page = WebMock.stub(:get, "http://self.test/page").to_return(body: same_page)
      WebMock.stub(:get, "http://self.test/other").to_return(status: 404)

      options = default_test_options
      options.check_anchors = true
      options.coverage = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://self.test/page", options, **args)

      page.calls.should eq 1
      args[:output]["http://self.test/page"].sort.should eq [
        "http://self.test/other",
        "http://self.test/page#nope",
      ]

      # /other plus the three distinct verifiable fragments; `#`, `#top` and a
      # bare directive stay out of the count as they always have.
      cov = args[:coverage_data]["http://self.test/page"]
      cov.total.should eq 4
      cov.status_counts.should eq({"404" => 1, "200" => 3})
      cov.status_counts.values.sum.should eq cov.total
      cov.dead.should eq args[:output]["http://self.test/page"].size
    end

    it "treats #x and /#x on a slashless target as one link" do
      html = %(<html><body><div id="x"></div>
        <a href="#x">x</a><a href="/#x">x again</a>
        <a href="#y">y</a><a href="/#y">y again</a>
      </body></html>)
      # WebMock serves `http://slashless.test` and `.../` from this one stub.
      page = WebMock.stub(:get, "http://slashless.test/")
        .to_return(status: 200, body: html, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://slashless.test", options, **args)

      page.calls.should eq 1
      args[:output]["http://slashless.test"].should eq ["http://slashless.test/#y"]
    end

    it "checks absolute same-page fragments against the final redirected document" do
      start = "http://self-redirect.test/start"
      final = "http://self-redirect.test/page?tab=1"
      html = %(<base href="/elsewhere"><h1 id="here">present</h1>
        <a href="#{final}#here">here</a><a href="#{final}#missing">missing</a>)
      WebMock.stub(:get, start).to_return(status: 302, headers: {"Location" => final})
      page = WebMock.stub(:get, final).to_return(body: html)
      options = default_test_options
      options.check_anchors = true
      args = make_runner_args

      Deadfinder::Runner.new.run(start, options, **args)

      page.calls.should eq 1
      args[:output][start].should eq ["#{final}#missing"]
    end

    it "uses the MIME type rather than looking for html in a content-type parameter" do
      target = "http://anchor-type.test/"
      WebMock.stub(:get, target).to_return(body: %(<a href="/plain#section">plain</a><a href="/html#section">html</a>))
      WebMock.stub(:get, "#{target}plain").to_return(body: "plain text", headers: {"Content-Type" => "text/plain; name=example.html"})
      WebMock.stub(:get, "#{target}html").to_return(body: "<p>plain text</p>", headers: {"Content-Type" => "Text/HTML; charset=utf-8"})
      options = default_test_options
      options.check_anchors = true
      args = make_runner_args

      Deadfinder::Runner.new.run(target, options, **args)

      args[:output][target].should eq ["#{target}html#section"]
    end

    it "resolves a fragment-only link against <base href> when it names another document" do
      html = %(<html><head><base href="http://based.test/guide"></head><body>
        <h1 id="here">only on this page</h1>
        <a href="#install">in the base document</a>
        <a href="#here">not in the base document</a>
      </body></html>)
      page = WebMock.stub(:get, "http://based.test/page").to_return(body: html)
      WebMock.stub(:get, "http://based.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://based.test/page", options, **args)

      page.calls.should eq 1
      args[:output]["http://based.test/page"].should eq ["http://based.test/guide#here"]
    end

    it "still drops fragment-only links without --check-anchors" do
      page = WebMock.stub(:get, "http://noflag.test/page").to_return(body: same_page)
      other = WebMock.stub(:get, "http://noflag.test/other").to_return(status: 404)

      options = default_test_options
      options.coverage = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://noflag.test/page", options, **args)

      page.calls.should eq 1
      other.calls.should eq 1
      args[:output]["http://noflag.test/page"].should eq ["http://noflag.test/other"]
      cov = args[:coverage_data]["http://noflag.test/page"]
      cov.total.should eq 1
      cov.dead.should eq 1
      cov.status_counts.should eq({"404" => 1})
    end

    it "reads a document that several targets link to only once per run" do
      link = %(<a href="http://shared-doc.test/guide#nope">n</a>)
      targets = ["http://t1.test/", "http://t2.test/", "http://t3.test/"]
      targets.each { |t| WebMock.stub(:get, t).to_return(body: "<html><body>#{link}</body></html>") }
      # Sleeping yields mid-request: the window in which a second target used
      # to start its own read of the same document.
      shared = WebMock.stub(:get, "http://shared-doc.test/guide").to_return do
        sleep 20.milliseconds
        HTTP::Client::Response.new(200, body: doc, headers: HTTP::Headers{"Content-Type" => "text/html"})
      end

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      runner = Deadfinder::Runner.new

      done = Channel(Nil).new
      targets.first(2).each do |target|
        spawn do
          runner.run(target, options, **args)
          done.send(nil)
        end
      end
      2.times { done.receive }
      # And a target that arrives after the fact reuses the result as well.
      runner.run(targets.last, options, **args)

      # One status check for the link pass plus one body read for the anchor
      # pass, for the whole run — not one body read per target.
      shared.calls.should eq 2
      targets.each { |t| args[:output][t].should eq ["http://shared-doc.test/guide#nope"] }
    end

    it "remembers a document that cannot answer instead of re-reading it per target" do
      link = %(<a href="http://shared-pdf.test/manual.pdf#page=3">p</a>)
      targets = ["http://p1.test/", "http://p2.test/"]
      targets.each { |t| WebMock.stub(:get, t).to_return(body: "<html><body>#{link}</body></html>") }
      pdf = WebMock.stub(:get, "http://shared-pdf.test/manual.pdf")
        .to_return(status: 200, body: "%PDF-1.4", headers: {"Content-Type" => "application/pdf"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      runner = Deadfinder::Runner.new
      targets.each { |t| runner.run(t, options, **args) }

      pdf.calls.should eq 2
      args[:output].values.flatten.should be_empty
    end

    it "re-reads a document whose body read failed transiently instead of caching the failure" do
      link = %(<a href="http://flaky-doc.test/guide#nope">n</a>)
      targets = ["http://f1.test/", "http://f2.test/"]
      targets.each { |t| WebMock.stub(:get, t).to_return(body: "<html><body>#{link}</body></html>") }
      # Call 1 is the (run-wide cached) status check, call 2 the first body
      # read: only that one is unlucky.
      calls = 0
      flaky = WebMock.stub(:get, "http://flaky-doc.test/guide").to_return do
        calls += 1
        if calls == 2
          HTTP::Client::Response.new(503, body: "busy")
        else
          HTTP::Client::Response.new(200, body: doc, headers: HTTP::Headers{"Content-Type" => "text/html"})
        end
      end

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      runner = Deadfinder::Runner.new
      targets.each { |t| runner.run(t, options, **args) }

      flaky.calls.should eq 3
      (args[:output]["http://f1.test/"]? || [] of String).should be_empty
      args[:output]["http://f2.test/"].should eq ["http://flaky-doc.test/guide#nope"]
    end

    it "leaves a fragment on a non-HTML document alone" do
      WebMock.stub(:get, "http://pdf.test/")
        .to_return(body: %(<html><body><a href="/manual.pdf#page=3">p</a></body></html>))
      WebMock.stub(:get, "http://pdf.test/manual.pdf")
        .to_return(status: 200, body: "%PDF-1.4", headers: {"Content-Type" => "application/pdf"})

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://pdf.test/", options, **args)

      (args[:output]["http://pdf.test/"]? || [] of String).should be_empty
    end

    it "does not re-report a fragment whose document already failed the HTTP check" do
      WebMock.stub(:get, "http://gone.test/")
        .to_return(body: %(<html><body><a href="/guide#nope">n</a></body></html>))
      WebMock.stub(:get, "http://gone.test/guide").to_return(status: 404)

      options = default_test_options
      options.check_anchors = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://gone.test/", options, **args)

      # Reported exactly once, as the HTTP failure it is.
      args[:output]["http://gone.test/"].should eq ["http://gone.test/guide#nope"]
    end

    it "counts a missing anchor as dead in coverage" do
      html = %(<html><body>
        <a href="/guide#install">a</a>
        <a href="/guide#nope">b</a>
      </body></html>)
      WebMock.stub(:get, "http://cov.test/").to_return(body: html)
      WebMock.stub(:get, "http://cov.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      options.coverage = true
      args = make_runner_args
      Deadfinder::Runner.new.run("http://cov.test/", options, **args)

      cov = args[:coverage_data]["http://cov.test/"]
      cov.total.should eq 2
      cov.dead.should eq 1
      # The HTTP histogram still reports what the server actually answered.
      cov.status_counts["200"].should eq 2
    end

    it "does not count a link twice when its 2xx is listed in --dead-status" do
      html = %(<html><body><a href="/guide#nope">n</a></body></html>)
      WebMock.stub(:get, "http://soft404.test/").to_return(body: html)
      WebMock.stub(:get, "http://soft404.test/guide")
        .to_return(status: 200, body: doc, headers: {"Content-Type" => "text/html"})

      options = default_test_options
      options.check_anchors = true
      options.coverage = true
      options.dead_status = "200"
      args = make_runner_args
      Deadfinder::Runner.new.run("http://soft404.test/", options, **args)

      args[:output]["http://soft404.test/"].should eq ["http://soft404.test/guide#nope"]
      args[:coverage_data]["http://soft404.test/"].dead.should eq 1
    end
  end
end
