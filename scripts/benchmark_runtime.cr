# Run with crystal run scripts/benchmark_runtime.cr --release
# Measures scheduling and state retained across scans without external requests.
require "webmock"
require "../src/deadfinder"

def measure_runtime(name : String, &)
  yield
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

jobs = (1..50).to_a
measure_runtime("Ready queues") do
  count = 0
  500.times { Deadfinder.each_concurrently(jobs, 50) { |_| count += 1 } }
  raise "job count" unless count == 25000
end

options = Deadfinder::Options.new
options.silent = true
options.retries = 0
options.coverage = true
Deadfinder::Logger.silent = true
target = "https://example.test/"
html = jobs.join { |i| %(<a href="/page/#{i}">link</a>) }
WebMock.stub(:get, target).to_return(body: html)
jobs.each { |i| Deadfinder.status_cache["#{target}page/#{i}"] = 200 }
measure_runtime("Warm pages") do
  Deadfinder.coverage_data.clear
  200.times { Deadfinder.run_with_target(target, options) }
  raise "warm coverage" unless Deadfinder.coverage_data[target].total == 10000
end

options.http_method = "get"
options.check_anchors = true
fragment_page = "#{target}anchors"
WebMock.stub(:get, fragment_page).to_return(body: %(<a href="/doc#part">part</a>))
doc = WebMock.stub(:get, "#{target}doc").to_return(body: %(<div id="part"></div>), headers: {"Content-Type" => "text/html"})
measure_runtime("GET with anchors") do
  200.times do
    Deadfinder.reset_state
    Deadfinder.run_with_target(fragment_page, options)
    raise "anchor coverage" unless Deadfinder.coverage_data[fragment_page].dead == 0
  end
end
puts "Document GETs per scan  #{doc.calls / (8 * 200)}"

Deadfinder.reset_state
100000.times { |i| Deadfinder.status_cache["#{target}page/#{i}"] = 200 }
Deadfinder.reset_state
measure_runtime("Small resets after large run") do
  100.times do
    Deadfinder.status_cache[target] = 200
    Deadfinder.reset_state
  end
end
