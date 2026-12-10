require "../spec_helper"
require "stumpy_png"
require "file_utils"

describe Deadfinder::Visualizer do
  describe ".generate" do
    it "returns early when total_tested is zero" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 0,
          total_dead: 0,
          overall_coverage_percentage: 0.0,
          overall_status_counts: {} of String => Int32
        )
      )
      output_path = File.tempname("viz_test", ".png")
      Deadfinder::Visualizer.generate(data, output_path)
      File.exists?(output_path).should be_false
    end

    it "creates a valid 500x300 PNG with green bars for 2xx status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 0,
          overall_coverage_percentage: 0.0,
          overall_status_counts: {"200" => 5, "204" => 5}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        File.exists?(output_path).should be_true

        canvas = StumpyPNG.read(output_path)
        canvas.width.should eq 500
        canvas.height.should eq 300

        green = StumpyPNG::RGBA.from_rgb8(0, 255, 0)
        canvas[250, 125].should eq green
        canvas[250, 160].should eq green
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "draws orange bars for 3xx status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 10,
          overall_coverage_percentage: 100.0,
          overall_status_counts: {"301" => 10}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        orange = StumpyPNG::RGBA.from_rgb8(255, 165, 0)
        orange_found = (110..180).any? { |y| canvas[250, y] == orange }
        orange_found.should be_true
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "draws red bars for 4xx status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 10,
          overall_coverage_percentage: 100.0,
          overall_status_counts: {"404" => 10}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        red = StumpyPNG::RGBA.from_rgb8(255, 0, 0)
        red_found = (110..180).any? { |y| canvas[250, y] == red }
        red_found.should be_true
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "draws purple bars for 5xx status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 10,
          overall_coverage_percentage: 100.0,
          overall_status_counts: {"500" => 10}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        purple = StumpyPNG::RGBA.from_rgb8(128, 0, 128)
        purple_found = (110..180).any? { |y| canvas[250, y] == purple }
        purple_found.should be_true
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "draws gray bars for error/unknown status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 10,
          overall_coverage_percentage: 100.0,
          overall_status_counts: {"error" => 10}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        gray = StumpyPNG::RGBA.from_rgb8(128, 128, 128)
        gray_found = (110..180).any? { |y| canvas[250, y] == gray }
        gray_found.should be_true
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "creates PNG with mixed status codes" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 100,
          total_dead: 60,
          overall_coverage_percentage: 60.0,
          overall_status_counts: {
            "200" => 40, "301" => 20, "404" => 20, "500" => 10, "error" => 10,
          }
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        File.exists?(output_path).should be_true

        canvas = StumpyPNG.read(output_path)
        canvas.width.should eq 500
        canvas.height.should eq 300
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "draws outline with semi-transparent black" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 5,
          overall_coverage_percentage: 50.0,
          overall_status_counts: {"200" => 5, "404" => 5}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        outline = StumpyPNG::RGBA.new(0_u16, 0_u16, 0_u16, 32768_u16)
        # Top line center
        canvas[250, 100].should eq outline
        # Bottom line center
        canvas[250, 190].should eq outline
        # Left line center
        canvas[10, 145].should eq outline
        # Right line center
        canvas[490, 145].should eq outline
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "rounds each corner on the outer side of its centre" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 0,
          overall_coverage_percentage: 0.0,
          overall_status_counts: {"200" => 10}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        outline = StumpyPNG::RGBA.new(0_u16, 0_u16, 0_u16, 32768_u16)
        # Corner centres sit r=10 inside the frame (10,100)-(490,190), and
        # {sx, sy} points from each centre towards its frame corner. The arc
        # belongs strictly in that quadrant; a mirrored one lands in the
        # opposite quadrant, inside the plot. Neither quadrant holds a border.
        {
          {20, 110, -1, -1}, {480, 110, 1, -1},
          {20, 180, -1, 1}, {480, 180, 1, 1},
        }.each do |(cx, cy, sx, sy)|
          outer = inner = 0
          (1..10).each do |dx|
            (1..10).each do |dy|
              outer += 1 if canvas[cx + sx * dx, cy + sy * dy] == outline
              inner += 1 if canvas[cx - sx * dx, cy - sy * dy] == outline
            end
          end
          outer.should be > 0
          inner.should eq 0
        end
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "fills the whole bar when status proportions require rounding" do
      statuses = {"200" => 1, "301" => 1, "404" => 1}
      summary = Deadfinder::CoverageSummary.new(3, 1, 33.33, statuses)
      data = Deadfinder::CoverageResult.new({} of String => Deadfinder::CoverageTarget, summary)
      path = File.tempname("deadfinder-rounding", ".png")

      Deadfinder::Visualizer.generate(data, path)

      canvas = StumpyPNG.read(path)
      canvas[250, 179].alpha.should eq UInt16::MAX
    ensure
      File.delete?(path) if path
    end

    it "skips zero-height bars" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10_000,
          total_dead: 0,
          overall_coverage_percentage: 0.0,
          overall_status_counts: {"200" => 1}
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        canvas = StumpyPNG.read(output_path)

        # With 1/10000 * 70 = 0.007, height rounds to 0 so no green bars
        green = StumpyPNG::RGBA.from_rgb8(0, 255, 0)
        green_found = (110..180).any? { |y| canvas[250, y] == green }
        green_found.should be_false
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "handles empty status counts" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 0,
          overall_coverage_percentage: 0.0,
          overall_status_counts: {} of String => Int32
        )
      )
      output_path = File.tempname("viz_test", ".png")
      begin
        Deadfinder::Visualizer.generate(data, output_path)
        File.exists?(output_path).should be_true
        canvas = StumpyPNG.read(output_path)
        canvas.width.should eq 500
        canvas.height.should eq 300
      ensure
        FileUtils.rm_rf(output_path)
      end
    end

    it "does not crash when the output path is not writable" do
      data = Deadfinder::CoverageResult.new(
        targets: {} of String => Deadfinder::CoverageTarget,
        summary: Deadfinder::CoverageSummary.new(
          total_tested: 10,
          total_dead: 5,
          overall_coverage_percentage: 50.0,
          overall_status_counts: {"200" => 5, "404" => 5}
        )
      )
      # Parent directory does not exist -> StumpyPNG.write raises IO::Error,
      # which must be handled gracefully rather than crashing the run.
      bad_path = File.join(Dir.tempdir, "deadfinder_no_such_dir_#{Time.utc.to_unix_ns}", "viz.png")
      Deadfinder.reset_state
      begin
        Deadfinder::Visualizer.generate(data, bad_path)
        File.exists?(bad_path).should be_false
        # Same rule as an unwritable report: the CLI exits 1 on this.
        Deadfinder.io_failed?.should be_true
      ensure
        Deadfinder.reset_state
      end
    end
  end
end
