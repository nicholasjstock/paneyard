require "rails_helper"

# queue_run's files: what is refused, saying the number and the limit, and the
# runner's writing of what is not.
RSpec.describe Orchestrator::BriefFiles do
  def refused(files, message)
    expect { described_class.validate!(files) }.to raise_error(described_class::Invalid, message)
  end

  it "takes text under plain relative names, one directory deep at most" do
    files = { "brief.md" => "a", "inputs/run-146.md" => "é", "A_1/b.2" => "" }

    expect(described_class.validate!(files)).to eq(files)
    expect(described_class.validate!(nil)).to eq({})
    expect(described_class.listing(files).second).to eq(name: "inputs/run-146.md", bytes: 2)
  end

  it "refuses any other name" do
    [ "", "/etc/passwd", "../up.md", "a/../b", ".hidden", "a/.hidden", ".a/b", "a/b/c.md", "a/", "a b.md", "a\\b", "~x", "a\nb", "é.md" ].each do |name|
      refused({ name => "x" }, /files name #{Regexp.escape(name.inspect)} must be a relative file name/)
    end
    refused({ "a" => "x", "a/b" => "y" }, /both a file and the directory of "a\/b"/)
  end

  it "refuses anything that is not text" do
    refused([ "a" ], /files must be an object/)
    refused({ "a" => 1 }, /its content is not a string/)
    refused({ "a" => "\xFF".b }, /not valid UTF-8/)
  end

  it "takes exactly the limits and refuses one past each, saying the number and the limit" do
    at_limits = (1..50).to_h { |i| [ "f#{i}", i <= 5 ? "é" * 200_000 : "" ] }
    expect(described_class.validate!(at_limits).size).to eq(50)

    refused((1..51).to_h { |i| [ "f#{i}", "" ] }, "files has 51 files; the limit is 50")
    refused({ "big" => "x" * 200_001 }, 'files "big" is 200001 characters; the limit is 200000 each')
    refused(at_limits.merge("f6" => "x"), "files are 1000001 characters in all; the limit is 1000000")
  end

  describe "Runner::Scratch.write_brief" do
    let(:root) { Dir.mktmpdir("brief") }

    after { FileUtils.rm_rf(root) }

    it "replaces the folder, without following a link left in its place" do
      elsewhere = File.join(root, "elsewhere").tap { Dir.mkdir(it) }
      File.write(File.join(elsewhere, "kept"), "kept")
      scratch = Orchestrator::Runner::Scratch.create!(root, "run-1")
      File.symlink(elsewhere, File.join(scratch, "brief"))

      dir = Orchestrator::Runner::Scratch.write_brief(root, "run-1", { "inputs/a.md" => "A" })

      expect(dir).to eq(File.join(scratch, "brief"))
      expect(File.symlink?(dir)).to be(false)
      expect(File.read(File.join(dir, "inputs/a.md"))).to eq("A")
      expect(Dir.children(elsewhere)).to eq([ "kept" ])
      expect { Orchestrator::Runner::Scratch.write_brief(root, "run-1", { "../x" => "" }) }.to raise_error(Orchestrator::Runner::Error, /outside/)
    end
  end
end
