# frozen_string_literal: true
require 'json'
require 'tmpdir'
require 'open3'
require 'minitest/autorun'

class UsageTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @env = { 'HOME' => @dir, 'PI_USAGE_CONFIG' => "#{@dir}/missing", 'PI_AGENT_DIR' => '~',
             'PI_CODING_AGENT_DIR' => "#{@dir}/other", 'PATH' => "#{@dir}:#{ENV['PATH']}", 'PI_USAGE_CACHED' => nil }
    @cache = { 'baseten-usage' => { 'value' => '$5', 'fetchedAt' => Time.now.to_i * 1000 - 4_000_000 } }
    File.write("#{@dir}/usage-cache.json", JSON.generate(@cache))
    File.write("#{@dir}/pi-usage-refresh", <<~'RUBY')
      #!/usr/bin/env ruby
      require 'json'
      File.write(File.join(ENV.fetch('HOME'), 'called'), 'yes')
      mode = ARGV.include?('--refresh') ? 'force' : 'stale'
      puts JSON.generate(version: 1, mode: mode, complete: false, drivers: { 'baseten-usage' => 'pending' })
    RUBY
    File.chmod(0o700, "#{@dir}/pi-usage-refresh")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def usage(*args)
    Open3.capture3(@env, RbConfig.ruby, File.expand_path('../bin/pi-usage', __dir__), *args)
  end

  def test_cached
    refute_includes usage('--cached').first, '↻'
    assert_equal 2, usage('--cached', '--refresh').last.exitstatus
    @env['PI_USAGE_CACHED'] = '1'
    assert_equal @cache, JSON.parse(usage('--json', '--refresh').first)
    refute File.exist?("#{@dir}/called")
  end

  def test_default_and_force
    assert_includes usage.first, '↻baseten'
    assert_includes usage('--refresh').first, '↻baseten'
  end

  def test_marks_folded_claude_variant
    @cache['claude-window:opus'] = { 'value' => '1/5H: 10%', 'fetchedAt' => Time.now.to_i * 1000 - 600_000 }
    File.write("#{@dir}/usage-cache.json", JSON.generate(@cache))
    File.write("#{@dir}/pi-usage-refresh", <<~'HELPER')
      #!/usr/bin/env ruby
      require 'json'
      puts JSON.generate(version: 1, mode: 'stale', complete: true,
                         drivers: { 'baseten-usage' => 'fresh', 'claude-window' => 'skipped' },
                         reasons: { 'claude-window' => 'token-expiring' })
    HELPER
    out = usage.first
    assert_includes out, '↻anthropic'
    refute_includes out, '↻baseten'
  end

  def test_json
    assert_equal @cache, JSON.parse(usage('--json').first)
    assert File.exist?("#{@dir}/called")
  end
end
