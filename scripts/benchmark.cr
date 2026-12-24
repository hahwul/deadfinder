# Run with crystal run scripts/benchmark.cr --release. Uses only synthetic data
# and WebMock. GC allocation totals exclude native allocations (e.g. Lexbor).
require "webmock"
require "../src/deadfinder"

def measure(name : String, &)
  yield # warm up
  times = [] of Float64
  allocations = [] of UInt64
  7.times do
    GC.collect
    before = GC.stats.total_bytes
    times << Time.measure { yield }.total_milliseconds
    allocations << GC.stats.total_bytes - before
  end
  puts "#{name}  #{times.sort[3].round(2)} ms  #{allocations.sort[3]} bytes (medians)"
end

options = Deadfinder::Options.new
options.silent = true
Deadfinder::Logger.silent = true
options.coverage = true
options.retries = 0
options.match = "^/(page|img)"
target = "https://example.test"
input = String.build do |io|
  50000.times { |i| io.puts "#{target}/page/#{i % 5000}" }
end
measure("Duplicate input") do
  raise "input count" unless Deadfinder.read_targets(IO::Memory.new(input), 0).size == 5000
end

html = String.build do |io|
  5000.times do |i|
    io << %(<a href="/page/#{i}">x</a><img srcset="/img/#{i} 1x, /img/shared 2x">)
    Deadfinder.status_cache["#{target}/page/#{i}"] = 200
    Deadfinder.status_cache["#{target}/img/#{i}"] = 404
  end
end
Deadfinder.status_cache["#{target}/img/shared"] = 200
WebMock.stub(:get, target).to_return(body: html)
measure("Cached page") do
  Deadfinder.output.clear
  Deadfinder.coverage_data.clear
  Deadfinder.run_with_target(target, options)
  raise "missing links" unless Deadfinder.output[target].size == 5000 && Deadfinder.coverage_data[target].total == 10001
end

Deadfinder.reset_state
10000.times do |i|
  key = "#{target}/page/#{i}"
  Deadfinder.output[key] = ["#{key}/one", "#{key}/two", "#{key}/one"]
  Deadfinder.coverage_data[key] = Deadfinder::TargetCoverage.new(4, 2, {"200" => 2, "404" => 2})
end
measure("Coverage") { raise "coverage" unless Deadfinder.calculate_coverage.summary.total_tested == 40000 }
measure("No report") { Deadfinder.gen_output(options) }
options.output = File::NULL
%w(json csv toml).each do |format|
  options.output_format = format
  measure(format) { Deadfinder.gen_output(options) }
end

options.output_format = "sarif"
measure("SARIF") { Deadfinder.gen_output(options) }

Deadfinder.reset_state
options.output = ""
options.check_anchors = true
options.match = ""
anchors = String.build do |io|
  5000.times do |i|
    io << %(<a href="#section-#{i}">link</a><div id="section-#{i}"></div>)
    io << %(<a href="/shared#part-#{i}">shared</a>)
  end
end
WebMock.reset
WebMock.stub(:get, target).to_return(body: anchors)
WebMock.stub(:get, "#{target}/shared").to_return(body: "<html></html>", headers: HTTP::Headers{"Content-Type" => "text/html"})
Deadfinder.status_cache["#{target}/shared"] = 200
measure("Anchors") do
  Deadfinder.output.clear
  Deadfinder.coverage_data.clear
  Deadfinder.run_with_target(target, options)
  raise "anchor count" unless Deadfinder.output[target].size == 5000 && Deadfinder.coverage_data[target].total == 10000
end

paths = Array.new(10000) { |i| URI.parse("#{target}/page/#{i}?view=full") }
measure("Request paths") do
  paths.each { |uri| Deadfinder::HttpClient.request_path(uri, options) }
end

Deadfinder.reset_state
invalid = "example.test/no-scheme\n" * 50000
measure("Invalid input") do
  raise "input count" unless Deadfinder.read_targets(IO::Memory.new(invalid), 0).empty?
end

WebMock.reset
WebMock.stub(:get, target).to_return(body: "no links here")
options.check_anchors = false
measure("Plain pages") { 500.times { Deadfinder.run_with_target(target, options) } }

WebMock.reset
sitemap = String.build do |io|
  10000.times { io.puts "#{target}/only" }
end
WebMock.stub(:get, target).to_return(body: sitemap)
WebMock.stub(:get, "#{target}/only").to_return(body: "")
measure("Text sitemap (duplicates)") do
  Deadfinder.reset_state
  Deadfinder.run_sitemap(target, options)
  raise "bad sitemap" unless Deadfinder.dead_targets.empty?
end

WebMock.reset
unique_sitemap = String.build do |io|
  10000.times { |i| io.puts "#{target}/page/#{i}" }
end
WebMock.stub(:get, target).to_return(body: unique_sitemap)
WebMock.stub(:get, "#{target}/page/0").to_return(status: 404)
options.limit = 1
measure("Text sitemap (unique, limit 1)") do
  Deadfinder.reset_state
  Deadfinder.run_sitemap(target, options)
  raise "wrong sitemap limit" unless Deadfinder.dead_targets == {"#{target}/page/0" => "404"}
end
options.limit = 0

Deadfinder.reset_state
10000.times { |i| Deadfinder.dead_targets["#{target}/#{i}"] = "404" }
options.output = File::NULL
options.output_format = "json"
measure("Dead targets") { Deadfinder.gen_output(options) }

File.open(File::NULL, "w") do |sink|
  Deadfinder::Logger.sink = sink
  Deadfinder::Logger.silent = false
  measure("Buffered logs") do
    Deadfinder::Logger.buffered do
      10000.times { Deadfinder::Logger.found "[404] https://example.test/missing" }
    end
  end
ensure
  Deadfinder::Logger.reset_sink
end
