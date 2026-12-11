require "rails_helper"

# The samples are the operator's screen from 2026-12-11 and what claude
# 2.1.345 showed and printed in a throwaway HOME (paths replaced).
RSpec.describe Orchestrator::Runner::ClaudeConfigError do
  let(:operator_screen) { file_fixture("claude_config_error_screen.txt").read }
  let(:real_screen) { file_fixture("claude_config_error_screen_2.1.345.txt").read }

  describe ".screen?" do
    it "recognises the prompt on both sample screens" do
      expect(described_class.screen?(operator_screen)).to be(true)
      expect(described_class.screen?(real_screen)).to be(true)
    end

    it "needs the title and one of the details together" do
      expect(described_class.screen?("Configuration error\nsomething else")).to be(false)
      expect(described_class.screen?("this string isn't valid JSON")).to be(false)
      expect(described_class.screen?("Configuration error\nfoo.json is corrupted\n1. Exit and fix manually\n" \
                                     "2. Reset to default configuration\nesc to cancel")).to be(true)
    end

    it "does not take claude's other startup screens for it" do
      expect(described_class.screen?("Settings Error\nFiles with errors are skipped entirely\nContinue without these settings")).to be(false)
      expect(described_class.screen?("Do you trust the files in this folder?\n> 1. Yes, proceed")).to be(false)
      expect(described_class.screen?(nil)).to be(false)
    end
  end

  it "takes the prompt only when the pane ends with it, not words in a conversation or the scrollback" do
    expect(described_class.screen?("#{real_screen}\n$ ")).to be(false)
    conversation = "#{real_screen}\n\n#{'─' * 20}\n❯ \n#{'─' * 20}\n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n"
    expect(described_class.screen?(conversation)).to be(false)
    expect(described_class.screen?("$ claude\n#{operator_screen}")).to be(true)
  end

  describe ".headless?" do
    let(:result) { JSON.parse(file_fixture("claude_config_error_headless_2.1.345.jsonl").read.lines.first) }

    it "recognises claude -p's startup failure from its result event or its stderr" do
      expect(described_class.headless?(result_event: result)).to be(true)
      expect(described_class.headless?(stderr: file_fixture("claude_config_error_headless_2.1.345.stderr").read)).to be(true)
    end

    it "does not take another startup failure or a settings.json error for it" do
      expect(described_class.headless?(result_event: result.merge("startup_failure_reason" => "auth_failed"))).to be(false)
      expect(described_class.headless?(result_event: result.merge("invalid_config_file" => { "path" => "/p/.claude/settings.json" }))).to be(false)
      expect(described_class.headless?(stderr: "Error: Invalid API key")).to be(false)
      expect(described_class.headless?).to be(false)
    end
  end

  it "leaves the prompt with Escape alone: no key that confirms, moves or picks an option" do
    expect(described_class::EXIT_KEYS).to eq([ "esc" ])
  end
end
