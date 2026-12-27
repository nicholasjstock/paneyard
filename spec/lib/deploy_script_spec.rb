require "spec_helper"
require "digest"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "script/deploy" do
  let(:script) { File.expand_path("../../script/deploy", __dir__) }
  let(:root) { Dir.mktmpdir("paneyard-deploy-spec") }
  let(:bin) { File.join(root, "bin") }
  let(:log) { File.join(root, "calls.log") }
  let(:plugins) { File.join(root, "installations") }
  let(:files) { { ".ruby-version" => "ruby-4.0.9\n", "Gemfile" => "gem\n", "Gemfile.lock" => "lock\n", "script/build_plugin_runtime" => "build\n" } }
  let(:tag) { "runtime-#{Digest::SHA256.hexdigest(files.values.join)}" }

  def stub(name, body)
    path = File.join(bin, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
  end

  before do
    FileUtils.mkdir_p([ bin, File.join(plugins, "paneyard-abc") ])
    %w[old1 old2 old3 old4].each_with_index do |name, i|
      dir = File.join(plugins, "paneyard-abc", name)
      FileUtils.mkdir_p(dir)
      File.utime(Time.now - (10 - i) * 3600, Time.now - (10 - i) * 3600, dir)
    end
    files.each { |path, text| File.write(File.join(root, path.tr("/", "_")), text) }
    stub("gh", <<~SH)
      echo "gh $*" >> #{log}
      case "$1" in
        api) cat "#{root}/$(echo "$4" | sed 's#.*/contents/##; s#?ref=.*##' | tr / _)" ;;
        release) [ "$3" = "#{tag}" ] && [ ! -e #{root}/unpublished ] ;;
      esac
    SH
    stub("herdr", %(echo "herdr $*" >> #{log}; exit ${HERDR_RC:-0}))
    stub("ssh", %(echo "ssh $*" >> #{log}; [ "$ssh_down" = 1 ] && exit 255; [ "$*" = "-o BatchMode=yes -o ConnectTimeout=20 macbook true" ] && exit 0; cat >> #{log}; exit ${SSH_RC:-0}))
    stub("lsof", %([ "$(basename "$3")" = old1 ] && echo 1; exit 0))
    stub("curl", %(echo '{"result":{"content":[{"text":"{\\"workspaces\\":[{\\"name\\":\\"w\\"}],\\"runs\\":[]}"}]}}'))
  end

  after { FileUtils.rm_rf(root) }

  def deploy(env = {})
    Open3.capture2e({ "PATH" => "#{bin}:#{ENV['PATH']}", "PANEYARD_DEPLOY_SLEEP" => "0", "PANEYARD_DEPLOY_RELEASE_TRIES" => "3",
      "PANEYARD_DEPLOY_JOB_TRIES" => "3", "PANEYARD_DEPLOY_PLUGINS_DIR" => plugins,
      "PANEYARD_DEPLOY_STATE_URL" => File.join(root, "no-url") }.merge(env), script)
  end

  it "installs and restarts here and on the MacBook, pruning all but the two newest and any in use" do
    out, status = deploy
    expect(status).to be_success, out
    calls = File.read(log)
    expect(calls).to include("gh release view #{tag} -R nicholasjstock/paneyard")
    expect(calls).to include("herdr plugin install nicholasjstock/paneyard --ref main --yes\nherdr plugin action invoke restart --plugin paneyard")
    expect(calls).to include("zsh -lic \"sh -s\"")
    expect(calls.scan("herdr plugin install nicholasjstock/paneyard --ref main --yes").size).to eq(2)
    expect(Dir.children(File.join(plugins, "paneyard-abc")).sort).to eq(%w[old1 old3 old4])
  end

  it "can run twice for the same commit" do
    2.times { _, status = deploy; expect(status).to be_success }
  end

  it "fails when the install fails, without contacting the MacBook" do
    out, status = deploy("HERDR_RC" => "3")
    expect(status).not_to be_success
    expect(out).to include("installing here failed (exit 3)")
    expect(File.read(log)).not_to include("ssh")
  end

  it "fails saying so when the MacBook is not reachable" do
    out, status = deploy("ssh_down" => "1")
    expect(status).not_to be_success
    expect(out).to include("the MacBook is not reachable")
  end

  it "fails when the MacBook install fails" do
    out, status = deploy("SSH_RC" => "5")
    expect(status).not_to be_success
    expect(out).to include("on the MacBook failed (exit 5)")
  end

  it "gives up when the runtime release never appears" do
    FileUtils.touch(File.join(root, "unpublished"))
    out, status = deploy
    expect(status).not_to be_success
    expect(out).to include("is not published after 3 tries")
    expect(File.read(log)).not_to include("herdr")
  end

  it "waits for running jobs and gives up with a plain message" do
    File.write(File.join(root, "url"), "http://127.0.0.1:1")
    stub("curl", %(echo '{"result":{"content":[{"text":"{\\"workspaces\\":[{\\"name\\":\\"w\\"}],\\"runs\\":[{\\"runId\\":\\"run-1\\",\\"status\\":\\"running\\"}]}"}]}}'))
    out, status = deploy("PANEYARD_DEPLOY_STATE_URL" => File.join(root, "url"))
    expect(status).not_to be_success
    expect(out).to include("waiting for running jobs to end: run-1")
    expect(out).to include("gave up: jobs are still running")
    expect(File.exist?(log)).to be(false)
  end
end
