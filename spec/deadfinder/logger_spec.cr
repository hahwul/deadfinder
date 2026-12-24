require "../spec_helper"

private class DisconnectedLog < IO
  getter writes = 0

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @writes += 1
    raise IO::Error.from_os_error("broken pipe", Errno::EPIPE)
  end
end

describe Deadfinder::Logger do
  before_each do
    Deadfinder::Logger.silent = false
    Deadfinder::Logger.verbose = false
    Deadfinder::Logger.debug = false
  end

  it "stops writing after EPIPE until the sink changes" do
    original = Deadfinder::Logger.sink
    pipe = DisconnectedLog.new
    Deadfinder::Logger.sink = pipe
    Deadfinder::Logger.buffered { Deadfinder::Logger.info "first" }
    Deadfinder::Logger.info "again"
    pipe.writes.should eq 1
    new_sink = IO::Memory.new
    Deadfinder::Logger.sink = new_sink
    Deadfinder::Logger.info "ready"
    new_sink.to_s.should contain "ready"
  ensure
    Deadfinder::Logger.sink = original if original
  end

  describe ".apply_options" do
    it "sets silent mode when options has silent" do
      options = Deadfinder::Options.new
      options.silent = true
      options.verbose = false
      options.debug = false
      Deadfinder::Logger.apply_options(options)
      Deadfinder::Logger.silent?.should be_true
    end

    it "sets verbose mode when options has verbose" do
      options = Deadfinder::Options.new
      options.silent = false
      options.verbose = true
      options.debug = false
      Deadfinder::Logger.apply_options(options)
      Deadfinder::Logger.verbose?.should be_true
    end

    it "sets debug mode when options has debug" do
      options = Deadfinder::Options.new
      options.silent = false
      options.verbose = false
      options.debug = true
      Deadfinder::Logger.apply_options(options)
      Deadfinder::Logger.debug?.should be_true
    end

    it "sets multiple modes simultaneously" do
      options = Deadfinder::Options.new
      options.silent = true
      options.verbose = true
      options.debug = true
      Deadfinder::Logger.apply_options(options)
      Deadfinder::Logger.silent?.should be_true
      Deadfinder::Logger.verbose?.should be_true
      Deadfinder::Logger.debug?.should be_true
    end
  end

  describe ".silent?" do
    it "returns false by default" do
      Deadfinder::Logger.silent?.should be_false
    end
  end

  describe ".silent=" do
    it "sets and unsets silent mode" do
      Deadfinder::Logger.silent = true
      Deadfinder::Logger.silent?.should be_true
      Deadfinder::Logger.silent = false
      Deadfinder::Logger.silent?.should be_false
    end
  end

  describe ".verbose?" do
    it "returns false by default" do
      Deadfinder::Logger.verbose?.should be_false
    end
  end

  describe ".verbose=" do
    it "sets and unsets verbose mode" do
      Deadfinder::Logger.verbose = true
      Deadfinder::Logger.verbose?.should be_true
      Deadfinder::Logger.verbose = false
      Deadfinder::Logger.verbose?.should be_false
    end
  end

  describe ".debug?" do
    it "returns false by default" do
      Deadfinder::Logger.debug?.should be_false
    end
  end

  describe ".debug=" do
    it "sets and unsets debug mode" do
      Deadfinder::Logger.debug = true
      Deadfinder::Logger.debug?.should be_true
      Deadfinder::Logger.debug = false
      Deadfinder::Logger.debug?.should be_false
    end
  end

  describe "target output buffering" do
    it "collects a fiber's lines in its sink instead of writing them out" do
      sink = IO::Memory.new
      Deadfinder::Logger.with_buffer(sink) do
        Deadfinder::Logger.target "Fetching http://buffered.test"
        Deadfinder::Logger.sub_info "Discovered 1 URLs, currently checking them. [anchor:1]"
        Deadfinder::Logger.found "[404] http://buffered.test/gone"
        Deadfinder::Logger.sub_complete "Task completed"
      end

      text = sink.to_s
      text.should contain "Fetching http://buffered.test"
      text.should contain "Discovered 1 URLs"
      text.should contain "[404] http://buffered.test/gone"
      text.should contain "Task completed"
      text.lines.size.should eq 4
    end

    it "keeps concurrently logged blocks from interleaving" do
      sinks = [IO::Memory.new, IO::Memory.new]
      done = Channel(Nil).new

      sinks.each_with_index do |sink, i|
        spawn do
          Deadfinder::Logger.with_buffer(sink) do
            3.times do |n|
              Deadfinder::Logger.found "[404] http://t#{i}.test/#{n}"
              # Hand control to the other "target" mid-block: this is exactly
              # the point at which unbuffered output used to shred.
              Fiber.yield
            end
          end
          done.send(nil)
        end
      end
      2.times { done.receive }

      sinks.each_with_index do |sink, i|
        lines = sink.to_s.lines
        lines.size.should eq 3
        lines.all?(&.includes?("http://t#{i}.test/")).should be_true
      end
    end

    it "hands the sink to fibers spawned on the target's behalf" do
      sink = IO::Memory.new
      done = Channel(Nil).new

      Deadfinder::Logger.with_buffer(sink) do
        inherited = Deadfinder::Logger.current_buffer
        spawn do
          Deadfinder::Logger.with_buffer(inherited) do
            Deadfinder::Logger.found "[404] http://worker.test/gone"
          end
          done.send(nil)
        end
        done.receive
      end

      sink.to_s.should contain "http://worker.test/gone"
    end

    it "emits identical bytes for direct and buffered lines" do
      original = Deadfinder::Logger.sink
      direct = IO::Memory.new
      Deadfinder::Logger.sink = direct
      Deadfinder::Logger.target "example"
      Deadfinder::Logger.found "missing"
      buffered = IO::Memory.new
      Deadfinder::Logger.sink = buffered
      Deadfinder::Logger.buffered do
        Deadfinder::Logger.target "example"
        Deadfinder::Logger.found "missing"
      end
      buffered.to_s.should eq direct.to_s
      buffered.to_s.lines.size.should eq 2
    ensure
      Deadfinder::Logger.sink = original if original
    end

    it "restores the parent buffer when a nested scope fails" do
      outer = IO::Memory.new
      inner = IO::Memory.new
      Deadfinder::Logger.silent = false
      Deadfinder::Logger.with_buffer(outer) do
        expect_raises(Exception, "interrupted") do
          Deadfinder::Logger.with_buffer(inner) do
            Deadfinder::Logger.info "inner"
            raise "interrupted"
          end
        end
        Deadfinder::Logger.info "outer"
      end
      outer.to_s.should contain "outer"
      outer.to_s.should_not contain "inner"
      inner.to_s.should contain "inner"
      Deadfinder::Logger.current_buffer.should be_nil
    end

    it "releases the sink again on the way out" do
      Deadfinder::Logger.current_buffer.should be_nil
      Deadfinder::Logger.with_buffer(IO::Memory.new) do
        Deadfinder::Logger.current_buffer.should_not be_nil
      end
      Deadfinder::Logger.current_buffer.should be_nil
    end

    it "passes straight through when no sink is bound" do
      # A nil sink is what keeps single-target runs streaming line by line
      # instead of arriving in one burst at the end.
      Deadfinder::Logger.with_buffer(nil) { Deadfinder::Logger.current_buffer }.should be_nil
    end

    it "buffers and then flushes without leaving the sink bound" do
      Deadfinder::Logger.silent = true
      Deadfinder::Logger.buffered do
        Deadfinder::Logger.current_buffer.should_not be_nil
        Deadfinder::Logger.target "Fetching http://flushed.test"
      end
      Deadfinder::Logger.current_buffer.should be_nil
    end
  end

  it "skips debug formatting unless the message can be logged" do
    calls = 0
    Deadfinder::Logger.debug { (calls += 1).to_s }
    Deadfinder::Logger.silent = true
    Deadfinder::Logger.debug = true
    Deadfinder::Logger.debug { (calls += 1).to_s }
    calls.should eq 0
  end

  describe "output suppression in silent mode" do
    it "does not output when silent" do
      Deadfinder::Logger.silent = true
      # These should not raise and should produce no visible output
      Deadfinder::Logger.info("test")
      Deadfinder::Logger.error("test")
      Deadfinder::Logger.target("test")
      Deadfinder::Logger.sub_info("test")
      Deadfinder::Logger.sub_complete("test")
      Deadfinder::Logger.found("test")
    end
  end
end
