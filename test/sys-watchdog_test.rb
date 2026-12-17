# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"

load File.expand_path("../bin/sys-watchdog", __dir__)

class SysWatchdogTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("sys-watchdog-test")
    @state = File.join(@tmp, "state.json")
    @log = File.join(@tmp, "watchdog.log")
    @sent = []
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def make_runner(overrides = {})
    defaults = {
      home: @tmp,
      host: "e14",
      user: "ericboehs",
      total_ram_gb: 64.0,
      state_file: @state,
      log_file: @log,
      self_pid: 99_999,
      now: 1_700_000_000,
      sender: ->(payload) { @sent << payload; true },
      collectors: {
        processes: -> { [] },
        swap_gb: -> { 0.5 },
        battery: -> { nil },
        disk: -> { { used_pct: 50, free_gb: 200.0, mount: "/" } },
        wals: -> { [] }
      }
    }
    SysWatchdog::Runner.new(defaults.merge(overrides))
  end

  def test_parse_etime
    assert_equal 45, SysWatchdog.parse_etime("00:45")
    assert_equal 627, SysWatchdog.parse_etime("10:27")
    assert_equal 3661, SysWatchdog.parse_etime("01:01:01")
    assert_equal 90_061, SysWatchdog.parse_etime("1-01:01:01")
  end

  def test_parse_swap_and_battery
    assert_in_delta 10.5, SysWatchdog.parse_swap_gb("total = 16384.00M  used = 10752.00M  free = 5632.00M"), 0.01
    assert_nil SysWatchdog.parse_battery("Now drawing from 'AC Power'\n")

    batt = SysWatchdog.parse_battery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t18%; discharging; 0:45 remaining")
    assert_equal({ on_ac: true, pct: 18, discharging: true, charging: false }, batt)
  end

  def test_runaway_ram_requires_two_hits_respects_allowlist_and_sends_recovery
    big_git = { pid: 59_926, ppid: 42_255, pgid: 42_255, rss_gb: 28.5, pcpu: 185.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "git grep -zlF -f - --untracked" }
    big_omlx = { pid: 1234, ppid: 1, pgid: 1234, rss_gb: 24.0, pcpu: 5.0, etime_s: 5000, etime: "01:23:20", user: "ericboehs", cmd: "/opt/omlx/omlx-server --port 8000" }

    # Tick 1: streak=1, no alert yet; allowlisted omlx ignored
    r1 = make_runner(now: 1000, collectors: { processes: -> { [big_git, big_omlx] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal ["ram:59926"], r1[:anomalies].keys
    assert_empty @sent

    # Tick 2: streak=2, alerts once (local e14 omits `from`)
    make_runner(now: 1060, collectors: { processes: -> { [big_git, big_omlx] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal 1, @sent.length
    assert_equal "Earl", @sent[0][:to]
    assert_nil @sent[0][:from]
    assert_includes @sent[0][:message], "[sys-watchdog@e14] 1 alert(s), 0 resolved"
    assert_includes @sent[0][:message], "PID 59926"
    assert_includes @sent[0][:message], "kill -TERM -- -42255"

    # Tick 3: same value inside cooldown -> suppressed
    make_runner(now: 1120, collectors: { processes: -> { [big_git] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal 1, @sent.length

    # Tick 4: value doubles -> re-alerts
    doubled = big_git.merge(rss_gb: 58.0)
    make_runner(now: 1180, collectors: { processes: -> { [doubled] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal 2, @sent.length
    assert_includes @sent[1][:message], "escalated/repeat"

    # Tick 5: PID exits -> recovery notice
    make_runner(now: 1240, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal 3, @sent.length
    assert_includes @sent[2][:message], "resolved ram:"
  end

  def test_orphan_shell_cluster_and_remote_from_header
    orphans = (1..6).map do |i|
      { pid: 1000 + i, ppid: 1, pgid: 1000 + i, rss_gb: 0.01, pcpu: 99.0, etime_s: 90, etime: "01:30", user: "Eric.Boehs", cmd: "sh -c while :; do :; done" }
    end
    gui_app = { pid: 2550, ppid: 1, pgid: 2550, rss_gb: 0.2, pcpu: 85.0, etime_s: 9000, etime: "02:30:00", user: "Eric.Boehs", cmd: "/Applications/Slack.app/Contents/MacOS/Slack" }
    sys_daemon = { pid: 807, ppid: 1, pgid: 807, rss_gb: 0.6, pcpu: 294.0, etime_s: 9000, etime: "02:30:00", user: "Eric.Boehs", cmd: "/System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd" }

    # GUI .app bundles and macOS /System/Library daemons with ppid=1 must not trigger orphan_cpu
    gui_only = make_runner(now: 1000, collectors: { processes: -> { [gui_app, sys_daemon] }, swap_gb: -> { 0.0 }, battery: -> { nil }, disk: -> { nil }, wals: -> { [] } }).run
    assert_empty gui_only[:anomalies]

    cols = { processes: -> { orphans }, swap_gb: -> { 0.0 }, battery: -> { nil }, disk: -> { nil }, wals: -> { [] } }

    make_runner(host: "gfew", now: 1000, collectors: cols).run
    make_runner(host: "gfew", now: 1060, collectors: cols).run
    assert_equal 1, @sent.length
    assert_equal "sys-watchdog@gfew", @sent[0][:from]
    assert_includes @sent[0][:message], "6 orphaned busy processes"
  end

  def test_ac_battery_drain_alerts_immediately_when_low
    low_batt = { on_ac: true, pct: 15, discharging: true, charging: false }
    make_runner(host: "gfew", now: 1000, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { low_batt }, wals: -> { [] } }).run
    assert_equal 1, @sent.length
    assert_includes @sent[0][:message], "now ac_drain:"
    assert_includes @sent[0][:message], "15%"
  end

  def test_large_wal_and_swap_detection
    cols = {
      processes: -> { [] },
      swap_gb: -> { 11.2 },
      battery: -> { nil },
      wals: -> { [{ path: "/Users/ericboehs/.cache/qmd/index.sqlite-wal", gb: 4.1 }] }
    }
    make_runner(now: 1000, collectors: cols).run
    make_runner(now: 1060, collectors: cols).run
    assert_equal 1, @sent.length
    assert_includes @sent[0][:message], "today swap:"
    assert_includes @sent[0][:message], "today wal:"
    assert_includes @sent[0][:message], "4.10 GB"
  end

  def test_delivery_failure_retries_next_tick
    big = [{ pid: 42, ppid: 10, pgid: 10, rss_gb: 15.0, pcpu: 10.0, etime_s: 200, etime: "03:20", user: "ericboehs", cmd: "badproc" }]
    cols = { processes: -> { big }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    failing = ->(_) { false }

    make_runner(now: 1000, sender: failing, collectors: cols).run
    make_runner(now: 1060, sender: failing, collectors: cols).run
    assert_empty @sent

    # Now delivery succeeds on next tick
    make_runner(now: 1120, collectors: cols).run
    assert_equal 1, @sent.length
  end

  def test_parse_meminfo_df_and_remote_linux_snapshot
    raw = <<~SNAP
      ===SW:WHOAMI===
      agent
      ===SW:MEMINFO===
      MemTotal:       32640644 kB
      SwapTotal:      25182204 kB
      SwapFree:       10485760 kB
      ===SW:DF===
      Filesystem     1024-blocks       Used Available Capacity  Mounted on
      /dev/nvme0n1p2   453824960  435671962  12582912      96% /
      ===SW:PS===
            1     0     1   14432   0.0 140-16:59:06 root  /usr/lib/systemd/systemd
        20001     1 20001 9437184 180.0      12:30 agent /home/agent/.cargo/bin/rustc --crate-name big
      ===SW:WALS===
      2147483648\t/home/agent/.local/state/botsun/db.sqlite-wal
    SNAP

    snap = SysWatchdog.parse_remote_snapshot(raw)
    assert_equal "agent", snap[:user]
    assert_in_delta 31.13, snap[:ram_gb], 0.05
    assert_in_delta 14.02, snap[:swap_gb], 0.05
    assert_equal 96, snap[:disk][:used_pct]
    assert_in_delta 12.0, snap[:disk][:free_gb], 0.05
    assert_equal 1, snap[:processes].length
    assert_equal 20_001, snap[:processes].first[:pid]
    assert_equal 1, snap[:wals].length

    # Remote runner uses local_delivery=true on e14, separate state-coop.json, and from=sys-watchdog@coop
    r1 = SysWatchdog::Runner.for_remote("coop", snap, home: @tmp, now: 1000, sender: ->(p) { @sent << p; true })
    assert_equal true, r1.config[:local_delivery]
    assert_equal File.join(@tmp, ".local/state/sys-watchdog/state-coop.json"), r1.config[:state_file]
    r1.run
    assert_empty @sent

    r2 = SysWatchdog::Runner.for_remote("coop", snap, home: @tmp, now: 1060, sender: ->(p) { @sent << p; true })
    r2.run
    assert_equal 1, @sent.length
    assert_equal "sys-watchdog@coop", @sent[0][:from]
    assert_includes @sent[0][:message], "[sys-watchdog@coop]"
    assert_includes @sent[0][:message], "now ram:"
    assert_includes @sent[0][:message], "today swap:"
    assert_includes @sent[0][:message], "now disk:"
    assert_includes @sent[0][:message], "today wal:"
  end
end
