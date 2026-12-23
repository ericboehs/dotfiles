# frozen_string_literal: true
require 'json'
require 'tmpdir'
require 'time'
require 'open3'
require 'minitest/autorun'

class UsageTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    # Explicit nils so a colour- or theme-shaped variable already set in the caller's
    # own shell (NO_COLOR, COLORFGBG, COLORTERM, PI_USAGE_THEME) can't leak into a run
    # and change its outcome; every test that cares sets exactly the ones it needs.
    @env = { 'HOME' => @dir, 'PI_USAGE_CONFIG' => "#{@dir}/missing", 'PI_AGENT_DIR' => '~',
             'PI_CODING_AGENT_DIR' => "#{@dir}/other", 'PATH' => "#{@dir}:#{ENV['PATH']}", 'PI_USAGE_CACHED' => nil,
             'NO_COLOR' => nil, 'COLORFGBG' => nil, 'COLORTERM' => nil, 'PI_USAGE_THEME' => nil }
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

  def fixture(cache, *args)
    File.write("#{@dir}/usage-cache.json", JSON.generate(cache))
    out, err, status = usage('--cached', *args)
    assert status.success?, err
    out
  end

  # Colour needs a terminal: run it on a pseudo-TTY and read everything it prints.
  def tty_usage(*args)
    require 'pty'
    out = +''
    PTY.spawn(@env, RbConfig.ruby, File.expand_path('../bin/pi-usage', __dir__), *args) do |r, _w, pid|
      begin
        r.each_char { |c| out << c }
      rescue Errno::EIO
        nil
      end
      Process.wait(pid)
    end
    out
  end

  def entry(value, **fields)
    { value: value, fetchedAt: Time.now.to_i * 1000 }.merge(fields)
  end

  def test_grid_snapshot_from_origin_master
    @cache['codex-window'] = entry('1/5H: 10% 2/7D: 60%')
    assert_equal <<~GRID, fixture(@cache, '--grid', '--no-reset')
      PROVIDER  5H       7D       SPEND  AGE
      --------------------------------------
      openai    10% ↑10  60% ↓31  ·      0s
      baseten   ·        ·        $5     1h
    GRID
  end

  def test_window_bars
    reset = (Time.now + 9000).to_i * 1000 # half of a five-hour window left
    out = fixture({
      'codex-window' => entry('5H: 20%', resetMs: reset),
      'grok-window' => entry('5H: 60%', resetMs: reset),
      'opencode-go-window' => entry('5H: 0%', resetMs: reset),
      'copilot-window' => entry('5H: 100%', resetMs: reset),
      'claude-window' => entry('5H: 25%')
    })
    assert_match(/openai +5h  ████▒▒▒▒▒│░{10} +20% ↑30/, out)
    assert_match(/xai +5h  █{9}┃██░{8} +60% ↓10/, out)
    assert_match(/opencode +5h  ▒{9}│░{10} +0% ↑50/, out)
    assert_match(/github +5h  █{9}┃█{10} +100% ↓50/, out)
    assert_match(/anthropic +5h  █{5}░{15} +25%$/, out)
  end

  def test_nexus_iso_resets_and_sub_percent
    session = (Time.now + 9000).utc.iso8601
    monthly = (Time.now + 15 * 86_400).utc.iso8601
    out = fixture({ 'fireworks-nexus-window' => entry('5H: <1% 1M: <1%',
      commandText: "Session: <1% · resets #{session}\nMonthly: <1% · resets #{monthly}") })
    assert_match(/nexus +5h  ▒{9}│░{10} +<1%/, out)
    assert_match(/^ +1m  ▒+│░+ +<1%/, out)
    assert_equal 2, out.lines.size
  end

  def test_risk_keeps_only_yellow_and_red
    @cache['codex-window'] = entry('5H: 0% 7D: 60%')
    @cache['grok-window'] = entry('7D: 95%')
    @cache['claude-window'] = entry('5H: 10%')
    out = fixture(@cache, '--risk')
    assert_match(/openai +7d .*60%/, out)
    assert_match(/xai +7d .*95%/, out)
    refute_match(/5h|anthropic|baseten|SPEND/, out)
    assert_includes out, '2 more windows on pace · spend $5.00 this month (pi-usage for all)'
    assert_equal "all on pace\n", fixture(@cache, '--risk', '-p', 'claude-window')
  end

  def test_risk_uses_structured_clock_over_rounded_chip_pace
    at = (Time.now + 4 * 3600).utc.iso8601
    cache = { 'codex-window' => entry('4/5H: 30%', windows: [{ resets_at: at }],
                                      fetchedAt: (Time.now.to_i - 36_000) * 1000) }
    out = fixture(cache, '--risk')
    assert_match(/openai +5h  ███┃██░{14} +30% ↓10 .*\(10h old\)/, out)
    assert_includes out, '0 more windows on pace'
    out = fixture(cache, '--no-age', '--no-pace', '--no-reset')
    assert_match(/30%\n\z/, out)
  end

  def test_spend_bars_and_stale_age
    @cache['openai-api-usage'] = entry('$10.00')
    @cache['cursor-usage'] = entry('$10 / $200 (5%)', resetDate: '2030-01-02')
    out = fixture(@cache)
    assert_match(/SPEND  this month +\$25.00/, out)
    assert_match(/openai-api +█{20} +\$10.00/, out)
    assert_match(/baseten +█{10}░{10} +\$5.00  \(1h old\)/, out)
    assert_match(/cursor +█░{19} +\$10.00  of \$200 · Jan 2/, out)
  end

  def test_claude_families_and_width
    at = (Time.now + 86_400).utc.iso8601
    cache = %w[opus sonnet very-long-family-name-that-would-overflow].each_with_index.to_h do |name, i|
      ["claude-window:#{name}", entry("5H: 10% 7D: #{i}%", windows: [{}, { resets_at: at }])]
    end
    out = fixture(cache)
    assert_equal 1, out.scan('anthropic').size
    assert_equal 1, out.scan('5h').size
    assert_includes out, 'opus · '
    assert_includes out, 'sonnet · '
    assert_operator out.lines(chomp: true).map(&:size).max, :<=, 80
  end

  def test_no_color_overrides_config
    File.write(@env['PI_USAGE_CONFIG'], JSON.generate(color: true))
    @env['NO_COLOR'] = '1'
    @cache['codex-window'] = entry('5H: 60%')
    out = fixture(@cache)
    assert_includes out, '█'
    refute_includes out, "\e["
  end

  def test_empty_no_color_does_not_disable_colour
    # NO_COLOR='' (as some tools export it rather than unsetting it) must not count,
    # per https://no-color.org -- only non-empty disables colour.
    @env['NO_COLOR'] = ''
    @cache['codex-window'] = entry('5H: 60%')
    File.write("#{@dir}/usage-cache.json", JSON.generate(@cache))
    out = tty_usage('--cached')
    assert_includes out, "\e["
  end

  def test_unknown_pi_usage_theme_value_still_queries_the_terminal
    # A value that isn't "light" or "dark" (unset, "auto", "Dark") must fall through
    # to asking the terminal, same as if the variable weren't set at all, instead of
    # silently taking the COLORFGBG guess.
    @env['PI_USAGE_THEME'] = 'Dark'
    @cache['codex-window'] = entry('5H: 60%')
    File.write("#{@dir}/usage-cache.json", JSON.generate(@cache))
    out = tty_usage('--cached')
    # No terminal answers in the test PTY, so the COLORFGBG fallback still applies,
    # but through terminal_theme's "else" branch (same byte sequence as no override).
    assert_includes out, "\e[48;5;235m "
  end

  def test_osc11_query_has_one_overall_deadline
    # A slow trickle of bytes used to reset IO.select's own 0.15s wait every time one
    # arrived, so a reply dribbling in slower than that could stall the query
    # indefinitely. With one ~1s deadline for the whole exchange, pi-usage must give
    # up and finish well under that even while bytes keep dribbling in. The bytes
    # must arrive faster than the old 0.15s per-read wait (every 0.1s here) and keep
    # coming well past the 2.5s bound (4s), or the old code passes this too.
    @cache['codex-window'] = entry('5H: 60%')
    File.write("#{@dir}/usage-cache.json", JSON.generate(@cache))
    started = Time.now
    out = +''
    require 'pty'
    PTY.spawn(@env, RbConfig.ruby, File.expand_path('../bin/pi-usage', __dir__), '--cached') do |r, w, pid|
      feeder = Thread.new do
        40.times do
          sleep 0.1
          w.write('x')
        rescue IOError, Errno::EIO
          break
        end
      end
      begin
        r.each_char { |c| out << c }
      rescue Errno::EIO
        nil
      end
      Process.wait(pid)
      feeder.kill
      feeder.join
    end
    elapsed = Time.now - started
    assert_operator elapsed, :<, 2.5, 'a slow trickle of bytes must not keep extending the deadline'
    assert_includes out, '█'
  end

  def test_vivid_pace_colours_and_a_thin_now_line
    File.write(@env['PI_USAGE_CONFIG'], JSON.generate(color: true))
    @env['COLORTERM'] = 'truecolor'
    reset = (Time.now + 1800).to_i * 1000 # 90% of a five-hour window gone
    soon = (Time.now + 16_200).to_i * 1000 # 10% gone
    File.write("#{@dir}/usage-cache.json", JSON.generate({
      'codex-window' => entry('5H: 85%', resetMs: reset),
      'grok-window' => entry('5H: 30%', resetMs: soon),
      'opencode-go-window' => entry('5H: 10%', resetMs: reset)
    }))
    out = tty_usage('--cached')
    lime = '38;2;128;168;52'
    red = '38;2;208;74;74'
    green = '38;2;63;160;99'
    assert_includes out.lines.find { |l| l.include?('openai') }, "\e[#{lime}m█"
    assert_includes out.lines.find { |l| l.include?('xai') }, "\e[#{red}m█"
    assert_includes out.lines.find { |l| l.include?('opencode') }, "\e[#{green}m█"
    assert_includes out, "\e[39;48;2;208;74;74m▕", 'now inside the fill sits on the fill colour'

    refute_includes out, '─'
    assert_includes out, "\e[48;5;235m ", 'the unused part is a faint band (dark theme when the terminal says nothing)'
    assert_includes out, "\e[1;48;5;239m▕", "now past the fill ends the stronger band"
    assert_includes out, "\e[48;5;239m ", 'up to now the band is a step stronger'
    refute_match(/[┃▒░]|38;5;245/, out)
    grid = tty_usage('--cached', '--grid')
    assert_includes grid, "\e[#{lime}m85%"
    assert_includes grid, "\e[#{red}m30%"
    @env['COLORTERM'] = nil
    assert_includes tty_usage('--cached'), "\e[38;5;167m█"
    @env['PI_USAGE_THEME'] = 'light'
    assert_includes tty_usage('--cached'), "\e[48;5;254m "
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
