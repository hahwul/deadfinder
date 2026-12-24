require "file_utils"
require "../spec_helper"

# Covers the CI-facing half of the reporting surface: the `--fail-on-dead`
# exit code, `-o -` streaming to STDOUT, the `dead_targets` key, and the
# correctly-named dead-link percentage fields.
describe "reporting" do
  before_each do
    WebMock.reset
    reset_deadfinder_state
  end

  it "preserves the report and returns an error when the chart resolves to the same file" do
    options = default_test_options
    options.coverage = true
    path = File.tempname("deadfinder-report", ".json")
    options.output = path
    options.visualize = File.join(File.dirname(path), ".", File.basename(path))
    Deadfinder.record_dead_target("http://missing.test/", 404, options)

    Deadfinder.gen_output(options)

    JSON.parse(File.read(path))["dead_targets"]["http://missing.test/"].should eq "404"
    Deadfinder::CLI.exit_code(options).should eq 1
  ensure
    File.delete?(path) if path
  end

  it "renders the same chart with standalone, SARIF and full coverage output" do
    target = "https://example.test"
    counts = {"200" => 5, "404" => 1}
    Deadfinder.coverage_data[target] = Deadfinder::TargetCoverage.new(6, 1, counts)
    Deadfinder.dead_targets[target] = "404"
    options = default_test_options
    options.coverage = true
    path = File.tempname("deadfinder-chart", ".png")
    options.visualize = path
    Deadfinder.report_sink = IO::Memory.new
    charts = ["json", "sarif", ""].map do |format|
      options.output = format.empty? ? "" : "-"
      options.output_format = format
      Deadfinder.gen_output(options)
      bytes = File.read(path)
      File.delete(path)
      bytes
    end
    charts.uniq.size.should eq 1
    counts.should eq({"200" => 5, "404" => 1})
  ensure
    File.delete?(path) if path
    Deadfinder.reset_report_sink
  end

  describe "--fail-on-dead" do
    it "is off by default so a scan still exits 0" do
      Deadfinder::Options.new.fail_on_dead.should be_false
    end

    it "uses an exit code distinct from the usage/IO error code 1" do
      Deadfinder::EXIT_DEAD_FOUND.should eq 2
    end

    it "reports no findings on a clean run" do
      Deadfinder.dead_findings?.should be_false
    end

    it "ignores targets whose dead-link list is empty" do
      Deadfinder.output["http://example.com"] = [] of String
      Deadfinder.dead_findings?.should be_false
    end

    it "reports findings when a dead link was recorded" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      Deadfinder.dead_findings?.should be_true
    end

    it "reports findings when only the target itself was dead" do
      Deadfinder.dead_targets["http://example.com"] = "404"
      Deadfinder.dead_findings?.should be_true
    end

    it "does not exit when the flag is given but nothing is dead" do
      target = "http://mock-fod.test"
      html = <<-HTML
        <html><body><a href="http://mock-fod.test/ok">OK</a></body></html>
      HTML
      WebMock.stub(:get, target).to_return(body: html)
      WebMock.stub(:get, "#{target}/ok").to_return(status: 200)

      # Reaching the next line at all is the assertion: `exit_on_findings`
      # would terminate the spec process if it fired.
      Deadfinder::CLI.run(["url", target, "-s", "--fail-on-dead"])
      Deadfinder.dead_findings?.should be_false
    end

    it "maps findings to the exit code only when the flag is given" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      options = default_test_options

      Deadfinder::CLI.exit_code(options).should eq 0
      options.fail_on_dead = true
      Deadfinder::CLI.exit_code(options).should eq Deadfinder::EXIT_DEAD_FOUND
    end

    it "yields to an I/O failure, which exits 1 with or without the flag" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      Deadfinder.io_error "simulated by the spec"
      options = default_test_options

      Deadfinder::CLI.exit_code(options).should eq 1
      options.fail_on_dead = true
      Deadfinder::CLI.exit_code(options).should eq 1
    end
  end

  describe ".record_dead_target" do
    it "records a 4xx target under its numeric status" do
      options = default_test_options
      Deadfinder.record_dead_target("http://example.com", 404, options)
      Deadfinder.dead_targets["http://example.com"].should eq "404"
    end

    it "records a 5xx target" do
      options = default_test_options
      Deadfinder.record_dead_target("http://example.com", 503, options)
      Deadfinder.dead_targets["http://example.com"].should eq "503"
    end

    it "records an unreachable target as \"error\"" do
      options = default_test_options
      Deadfinder.record_dead_target("http://example.com", Deadfinder::Runner::ERROR_STATUS, options)
      Deadfinder.dead_targets["http://example.com"].should eq "error"
    end

    it "ignores a healthy target" do
      options = default_test_options
      Deadfinder.record_dead_target("http://example.com", 200, options)
      Deadfinder.dead_targets.should be_empty
    end

    it "ignores a 30x target unless --include30x is set" do
      options = default_test_options
      Deadfinder.record_dead_target("http://example.com", 301, options)
      Deadfinder.dead_targets.should be_empty

      options.include30x = true
      Deadfinder.record_dead_target("http://example.com", 301, options)
      Deadfinder.dead_targets["http://example.com"].should eq "301"
    end

    it "follows --accept-status and --dead-status like a link check" do
      options = default_test_options
      options.accept_status = "403"
      Deadfinder.record_dead_target("http://example.com", 403, options)
      Deadfinder.dead_targets.should be_empty

      options.dead_status = "200"
      Deadfinder.record_dead_target("http://example.com", 200, options)
      Deadfinder.dead_targets["http://example.com"].should eq "200"
    end
  end

  describe "dead targets through a real run" do
    it "records a target that returns 404" do
      target = "http://mock-dead-target.test"
      WebMock.stub(:get, target).to_return(status: 404, body: "")

      Deadfinder.run_url(target, default_test_options)

      Deadfinder.dead_targets[target].should eq "404"
    end

    it "records a target that cannot be reached at all" do
      # No stub registered, so the HTTP client raises the way a refused
      # connection does.
      target = "http://mock-unreachable.test"

      Deadfinder.run_url(target, default_test_options)

      Deadfinder.dead_targets[target].should eq "error"
    end

    it "applies --accept-status and --dead-status to the target page" do
      accepted = "http://mock-accepted-target.test"
      soft404 = "http://mock-soft404-target.test"
      WebMock.stub(:get, accepted).to_return(status: 403, body: "")
      WebMock.stub(:get, soft404).to_return(status: 200, body: "")

      options = default_test_options
      options.accept_status = "403"
      options.dead_status = "200"
      Deadfinder.run_url(accepted, options)
      Deadfinder.run_url(soft404, options)

      Deadfinder.dead_targets.has_key?(accepted).should be_false
      Deadfinder.dead_targets[soft404].should eq "200"
    end

    it "records a sitemap that returns 404" do
      sitemap = "http://mock-gone-sitemap.test/sitemap.xml"
      WebMock.stub(:get, sitemap).to_return(status: 404, body: "")

      Deadfinder.run_sitemap(sitemap, default_test_options)

      Deadfinder.dead_targets[sitemap].should eq "404"
    end

    it "records a sitemap that cannot be reached at all" do
      sitemap = "http://mock-unreachable-sitemap.test/sitemap.xml"

      Deadfinder.run_sitemap(sitemap, default_test_options)

      Deadfinder.dead_targets[sitemap].should eq "error"
    end

    it "leaves dead_targets empty for a healthy target" do
      target = "http://mock-live-target.test"
      WebMock.stub(:get, target).to_return(body: "<html><body></body></html>")

      Deadfinder.run_url(target, default_test_options)

      Deadfinder.dead_targets.should be_empty
    end
  end

  it "keeps first dispatch order across overlapping input batches" do
    targets = %w(http://batch.test/c http://batch.test/a http://batch.test/b)
    targets.each { |target| WebMock.stub(:get, target).to_return(body: "plain text") }
    # Populate the accumulators in a different order, as concurrent workers can.
    targets.reverse_each do |target|
      Deadfinder.output[target] = [target + "/missing"]
      Deadfinder.coverage_data[target] = Deadfinder::TargetCoverage.new(1, 1, {"404" => 1})
    end
    file = File.tempfile("deadfinder-batches", ".txt")
    [targets.first(2), targets.last(2)].each do |batch|
      File.write(file.path, batch.join('\n'))
      Deadfinder.run_file(file.path, default_test_options)
    end
    json = JSON.parse(report_for("json", coverage: true))
    json["dead_links"].as_h.keys.should eq targets
    json["coverage"]["targets"].as_h.keys.should eq targets
    Deadfinder.reset_state
    targets.reverse_each { |target| Deadfinder.output[target] = ["missing"] }
    JSON.parse(report_for("json")).as_h.keys.should eq targets.reverse
  ensure
    file.try &.delete
  end

  it "deduplicates after scrubbing without changing later groups or scans" do
    links = ["bad\xff", "bad\xfe", "ok", "ok"]
    Deadfinder.output["first"] = links
    Deadfinder.output["empty"] = [] of String
    Deadfinder.output["last"] = ["ok"]
    2.times do
      json = JSON.parse(report_for("json"))
      json["first"].as_a.map(&.as_s).should eq ["bad�", "ok"]
      json["empty"].as_a.should be_empty
      json["last"].as_a.map(&.as_s).should eq ["ok"]
    end
    links.should eq ["bad\xff", "bad\xfe", "ok", "ok"]
  end

  describe "dead_targets in the output" do
    it "is absent from JSON when nothing is dead" do
      json = JSON.parse(report_for("json"))
      json.as_h.has_key?("dead_targets").should be_false
    end

    it "appears in JSON alongside the per-target keys" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      Deadfinder.dead_targets["http://gone.test"] = "404"

      json = JSON.parse(report_for("json"))
      json["dead_targets"]["http://gone.test"].as_s.should eq "404"
      json["http://example.com"].as_a.map(&.as_s).should eq ["http://example.com/dead"]
    end

    it "appears in JSON next to dead_links when coverage is on" do
      Deadfinder.dead_targets["http://gone.test"] = "error"

      json = JSON.parse(report_for("json", coverage: true))
      json["dead_targets"]["http://gone.test"].as_s.should eq "error"
      json["dead_links"].should_not be_nil
      json["coverage"].should_not be_nil
    end

    it "appears in YAML" do
      Deadfinder.dead_targets["http://gone.test"] = "500"

      yaml = YAML.parse(report_for("yaml"))
      yaml["dead_targets"]["http://gone.test"].as_s.should eq "500"
    end

    it "is absent from YAML when nothing is dead" do
      YAML.parse(report_for("yaml")).as_h.has_key?(YAML::Any.new("dead_targets")).should be_false
    end

    it "appears in TOML as its own table" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      Deadfinder.dead_targets["http://gone.test"] = "404"

      toml = report_for("toml")
      toml.should contain "[dead_targets]"
      toml.should contain "\"http://gone.test\" = \"404\""
      # The table header must come after the bare top-level pairs, or the
      # dead-link entries would be parsed as part of the table.
      toml.index("\"http://example.com\"").not_nil!.should be < toml.index("[dead_targets]").not_nil!
    end

    it "is absent from TOML when nothing is dead" do
      report_for("toml").should_not contain "[dead_targets]"
    end

    it "appears in CSV as its own section" do
      Deadfinder.dead_targets["http://gone.test"] = "error"

      rows = CSV.parse(report_for("csv"))
      rows.any? { |r| r.includes?("Dead Targets") }.should be_true
      rows.should contain ["target", "status"]
      rows.should contain ["http://gone.test", "error"]
    end

    it "is absent from CSV when nothing is dead" do
      CSV.parse(report_for("csv")).any? { |r| r.includes?("Dead Targets") }.should be_false
    end

    it "appears in SARIF under the DEAD_TARGET rule" do
      Deadfinder.dead_targets["http://gone.test"] = "404"

      sarif = JSON.parse(report_for("sarif"))
      run = sarif["runs"].as_a.first
      rules = run["tool"]["driver"]["rules"].as_a.map { |r| r["id"].as_s }
      rules.should contain "DEAD_TARGET"
      results = run["results"].as_a
      results.map { |r| r["ruleId"].as_s }.should contain "DEAD_TARGET"
    end

    it "refreshes every SARIF message, location and source between groups" do
      targets = %w(https://one.test https://two.test)
      targets.each_with_index do |page, index|
        Deadfinder.dead_targets[page] = (404 + index).to_s
        Deadfinder.output[page] = [page + "/broken"]
      end
      results = JSON.parse(report_for("sarif"))["runs"][0]["results"].as_a
      targets.each_with_index do |page, index|
        results[index]["message"]["text"].as_s.should eq "Dead target: #{page} (#{404 + index})"
        results[index]["locations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s.should eq page
        link = results[index + 2]
        link["locations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s.should eq page + "/broken"
        link["relatedLocations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s.should eq page
        link["message"]["text"].as_s.should eq "Dead link detected: #{page}/broken (found on #{page})"
      end
    end

    it "keeps streamed SARIF rule indices and related locations in order" do
      target = "https://example.test"
      Deadfinder.dead_targets[target] = "404"
      Deadfinder.output[target] = [target + "/1", target + "/2"]
      report = report_for("sarif", coverage: true)
      report.should eq report_for("sarif")
      results = JSON.parse(report)["runs"][0]["results"].as_a
      results.map(&.["ruleIndex"].as_i).should eq [1, 0, 0]
      results.last["relatedLocations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s.should eq target
    end

    it "declares no DEAD_TARGET rule in SARIF when nothing is dead" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]

      sarif = JSON.parse(report_for("sarif"))
      rules = sarif["runs"].as_a.first["tool"]["driver"]["rules"].as_a.map { |r| r["id"].as_s }
      rules.should contain "DEAD_LINK"
      rules.should_not contain "DEAD_TARGET"
    end
  end

  it "preserves nonstandard numeric status labels" do
    Deadfinder.record_dead_target("http://odd.test", 999, default_test_options)
    Deadfinder.calculate_coverage.summary.overall_status_counts.should eq({"999" => 1})
  end

  describe "dead targets in coverage accounting" do
    it "counts a dead target as one tested-and-dead unit" do
      Deadfinder.dead_targets["http://gone.test"] = "404"

      coverage = Deadfinder.calculate_coverage

      coverage.targets["http://gone.test"].total_tested.should eq 1
      coverage.targets["http://gone.test"].dead_links.should eq 1
      coverage.targets["http://gone.test"].dead_link_percentage.should eq 100.0
      coverage.targets["http://gone.test"].status_counts["404"].should eq 1
      coverage.summary.total_tested.should eq 1
      coverage.summary.total_dead.should eq 1
      coverage.summary.overall_status_counts["404"].should eq 1
    end

    it "merges with the link counts of a target that is dead but still served links" do
      Deadfinder.coverage_data["http://gone.test"] = Deadfinder::TargetCoverage.new(
        total: 3, dead: 1, status_counts: {"200" => 2, "404" => 1}
      )
      Deadfinder.dead_targets["http://gone.test"] = "404"

      coverage = Deadfinder.calculate_coverage

      coverage.targets["http://gone.test"].total_tested.should eq 4
      coverage.targets["http://gone.test"].dead_links.should eq 2
      coverage.targets["http://gone.test"].status_counts["404"].should eq 2
    end

    it "emits a coverage block even when only the targets were dead" do
      Deadfinder.dead_targets["http://gone.test"] = "error"

      json = JSON.parse(report_for("json", coverage: true))
      json["coverage"]["summary"]["total_tested"].as_i.should eq 1
    end

    it "keeps public coverage snapshots independent for healthy pages" do
      counts = {"200" => 2}
      Deadfinder.coverage_data["page"] = Deadfinder::TargetCoverage.new(2, 0, counts)
      snapshot = Deadfinder.calculate_coverage
      counts["200"] = 3
      snapshot.targets["page"].status_counts["200"].should eq 2
      snapshot.targets["page"].status_counts.clear
      counts["200"].should eq 3
    end

    it "isolates the merged histogram from both the scan and later reports" do
      target = "http://gone.test"
      counts = {"404" => 1}
      Deadfinder.coverage_data[target] = Deadfinder::TargetCoverage.new(1, 1, counts)
      Deadfinder.record_dead_target(target, 404, default_test_options)
      Deadfinder.calculate_coverage.targets[target].status_counts.clear
      counts.should eq({"404" => 1})
      Deadfinder.calculate_coverage.targets[target].status_counts.should eq({"404" => 2})
    end

    it "leaves the module-level coverage_data untouched" do
      Deadfinder.dead_targets["http://gone.test"] = "404"
      Deadfinder.calculate_coverage
      Deadfinder.coverage_data.should be_empty
    end
  end

  describe "dead-link percentage field names" do
    it "exposes correctly named accessors on the coverage structs" do
      Deadfinder.coverage_data["http://example.com"] = Deadfinder::TargetCoverage.new(total: 10, dead: 3)

      coverage = Deadfinder.calculate_coverage

      coverage.targets["http://example.com"].dead_link_percentage.should eq 30.0
      coverage.summary.overall_dead_link_percentage.should eq 30.0
    end

    it "emits both the new and the deprecated key in JSON" do
      Deadfinder.coverage_data["http://example.com"] = Deadfinder::TargetCoverage.new(total: 4, dead: 1)

      json = JSON.parse(report_for("json", coverage: true))
      target = json["coverage"]["targets"]["http://example.com"]
      target["dead_link_percentage"].as_f.should eq 25.0
      target["coverage_percentage"].as_f.should eq 25.0

      summary = json["coverage"]["summary"]
      summary["overall_dead_link_percentage"].as_f.should eq 25.0
      summary["overall_coverage_percentage"].as_f.should eq 25.0
    end

    it "emits both keys in YAML" do
      Deadfinder.coverage_data["http://example.com"] = Deadfinder::TargetCoverage.new(total: 4, dead: 1)

      yaml = YAML.parse(report_for("yaml", coverage: true))
      target = yaml["coverage"]["targets"]["http://example.com"]
      target["dead_link_percentage"].as_f.should eq 25.0
      target["coverage_percentage"].as_f.should eq 25.0
      yaml["coverage"]["summary"]["overall_dead_link_percentage"].as_f.should eq 25.0
    end

    it "emits both keys in TOML" do
      Deadfinder.coverage_data["http://example.com"] = Deadfinder::TargetCoverage.new(total: 4, dead: 1)

      toml = report_for("toml", coverage: true)
      toml.should contain "dead_link_percentage = 25.0"
      toml.should contain "coverage_percentage = 25.0"
      toml.should contain "overall_dead_link_percentage = 25.0"
      toml.should contain "overall_coverage_percentage = 25.0"
    end

    it "appends the new CSV columns after the existing ones" do
      Deadfinder.coverage_data["http://example.com"] = Deadfinder::TargetCoverage.new(total: 4, dead: 1)

      rows = CSV.parse(report_for("csv", coverage: true))
      rows.should contain ["target", "total_tested", "dead_links", "coverage_percentage", "dead_link_percentage"]
      rows.should contain ["http://example.com", "4", "1", "25.0%", "25.0%"]
      rows.should contain ["total_tested", "total_dead", "overall_coverage_percentage", "overall_dead_link_percentage"]
    end
  end

  describe "-o - streams the report to STDOUT" do
    %w(json sarif csv yaml yml toml).each do |format|
      it "streams the same #{format} bytes as a file, with a final newline" do
        Deadfinder.output["https://example.test"] = ["https://example.test/한글", "https://example.test/한글"]
        Deadfinder.coverage_data["https://example.test"] = Deadfinder::TargetCoverage.new(1, 1, {"404" => 1})
        expected = report_for(format, coverage: true)
        sink = IO::Memory.new
        Deadfinder.report_sink = sink
        options = default_test_options
        options.output = "-"
        options.output_format = format
        options.coverage = true
        Deadfinder.gen_output(options)
        sink.to_s.should eq(expected.chomp + "\n")
      end
    end

    it "restores line buffering after writing a report" do
      file = File.tempfile("deadfinder-sink")
      file.flush_on_newline = true
      Deadfinder.report_sink = file
      options = default_test_options
      options.output = "-"
      Deadfinder.gen_output(options)
      file.flush_on_newline?.should be_true
      File.read(file.path).should eq "{}\n"
    ensure
      Deadfinder.reset_report_sink
      file.try &.delete
    end

    it "tolerates a closed report pipe in every format" do
      Deadfinder.output["https://example.test"] = ["https://example.test/" + ("x" * 65536)]
      sink = IO::Memory.new
      sink.close
      Deadfinder.report_sink = sink
      options = default_test_options
      options.output = "-"
      %w(json yaml csv toml sarif).each do |format|
        options.output_format = format
        Deadfinder.gen_output(options)
        Deadfinder.io_failed?.should be_false
      end
    end

    it "writes the report to the report sink instead of a file named `-`" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      sink = IO::Memory.new
      Deadfinder.report_sink = sink

      options = default_test_options
      options.output = "-"
      options.output_format = "json"

      tmpdir = File.join(Dir.tempdir, "deadfinder_stdout_#{Time.utc.to_unix_ns}")
      Dir.mkdir_p(tmpdir)
      begin
        Dir.cd(tmpdir) { Deadfinder.gen_output(options) }
        # The whole point of the change: `-` is a stream, not a filename.
        File.exists?(File.join(tmpdir, "-")).should be_false
      ensure
        FileUtils.rm_rf(tmpdir)
        Deadfinder.reset_report_sink
      end

      parsed = JSON.parse(sink.to_s)
      parsed["http://example.com"].as_a.map(&.as_s).should eq ["http://example.com/dead"]
    end

    it "terminates the streamed report with a newline so `| jq` sees a full line" do
      Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
      sink = IO::Memory.new
      Deadfinder.report_sink = sink

      options = default_test_options
      options.output = "-"
      options.output_format = "json"

      begin
        Deadfinder.gen_output(options)
      ensure
        Deadfinder.reset_report_sink
      end

      sink.to_s.ends_with?('\n').should be_true
    end

    it "still writes to a normal path when one is given" do
      tempfile = File.tempfile("deadfinder_normal_path", ".json")
      sink = IO::Memory.new
      Deadfinder.report_sink = sink
      begin
        Deadfinder.output["http://example.com"] = ["http://example.com/dead"]
        options = default_test_options
        options.output = tempfile.path
        options.output_format = "json"

        Deadfinder.gen_output(options)

        sink.to_s.should be_empty
        JSON.parse(File.read(tempfile.path))["http://example.com"].as_a.size.should eq 1
      ensure
        Deadfinder.reset_report_sink
        tempfile.delete
      end
    end

    it "moves log output to STDERR so it cannot interleave with the report" do
      options = Deadfinder::Options.new
      options.output = "-"

      Deadfinder::Logger.apply_options(options)

      Deadfinder::Logger.sink.should be STDERR
    end

    it "leaves log output on STDOUT for a normal output path" do
      options = Deadfinder::Options.new
      options.output = "/tmp/whatever.json"

      Deadfinder::Logger.apply_options(options)

      Deadfinder::Logger.sink.should be STDOUT
    end
  end
end

# Renders the accumulated module state through `gen_output` in `format` and
# returns the file content, so each case above asserts on real emitted bytes
# rather than on an intermediate structure.
private def report_for(format : String, coverage : Bool = false) : String
  tempfile = File.tempfile("deadfinder_reporting", ".#{format}")
  begin
    options = default_test_options
    options.output = tempfile.path
    options.output_format = format
    options.coverage = coverage
    Deadfinder.gen_output(options)
    File.read(tempfile.path)
  ensure
    tempfile.delete
  end
end
