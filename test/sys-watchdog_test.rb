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
        thermal: -> { nil },
        wals: -> { [] }
      }
    }
    # Deep-merge the collectors: a test passing its own `collectors:` must not
    # drop the default stubs and fall through to the live `df`/`notifyutil`.
    collectors = defaults[:collectors].merge(overrides[:collectors] || {})
    SysWatchdog::Runner.new(defaults.merge(overrides).merge(collectors: collectors))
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

    # Tick 5: PID exits -> one clean tick isn't enough (2 required to resolve, so flapping
    # near the threshold doesn't alternate resolved/alert and reset the cooldown)
    make_runner(now: 1240, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
    assert_equal 2, @sent.length

    # Tick 6: second consecutive clean tick -> recovery notice
    make_runner(now: 1300, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }).run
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

  def test_steady_ac_battery_does_not_re_alert_until_it_drops_further
    pct = 80
    batt = -> { { on_ac: true, pct: pct, discharging: true, charging: false } }
    cols = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: batt, wals: -> { [] } }

    make_runner(now: 1000, collectors: cols).run
    make_runner(now: 1060, collectors: cols).run
    assert_equal 1, @sent.length, "first sustained drain alerts once"

    # Holding at the same level well past the 1h cooldown: no repeat.
    [5000, 9000, 20_000].each { |t| make_runner(now: t, collectors: cols).run }
    assert_equal 1, @sent.length, "a steady battery must not re-alert"

    # It drops further after the cooldown: alert again.
    pct = 74
    make_runner(now: 20_060, collectors: cols).run
    assert_equal 2, @sent.length
    assert_includes @sent.last[:message], "74%"

    # Crossing into the low-battery (now) band alerts even inside the cooldown.
    pct = 18
    make_runner(now: 20_120, collectors: cols).run
    assert_equal 3, @sent.length
    assert_includes @sent.last[:message], "now (escalated/repeat) ac_drain:"
  end

  def test_battery_holding_charge_on_ac_never_alerts
    holding = { on_ac: true, pct: 80, discharging: false, charging: false }
    cols = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { holding }, wals: -> { [] } }
    make_runner(now: 1000, collectors: cols).run
    holding = { on_ac: true, pct: 77, discharging: false, charging: false }
    cols[:battery] = -> { holding }
    [1400, 1460, 1520, 9000].each { |t| make_runner(now: t, collectors: cols).run }
    assert_empty @sent
  end

  def test_steady_or_shrinking_swap_does_not_re_alert
    swap = 11.0
    cols = { processes: -> { [] }, swap_gb: -> { swap }, battery: -> { nil }, wals: -> { [] } }
    make_runner(now: 1000, collectors: cols).run
    make_runner(now: 1060, collectors: cols).run
    assert_equal 1, @sent.length

    # Past the cooldown: steady, shrinking, or a small rise stays quiet.
    [[9000, 11.0], [13_000, 10.3], [17_000, 12.5]].each do |t, gb|
      swap = gb
      make_runner(now: t, collectors: cols).run
    end
    assert_equal 1, @sent.length, "steady/shrinking/+<2 GB swap must not re-alert"

    # Grows by 2 GB or more past the cooldown: alert again.
    swap = 13.2
    make_runner(now: 21_000, collectors: cols).run
    assert_equal 2, @sent.length
    assert_includes @sent.last[:message], "13.2 GB"

    # Doubling alerts even inside the cooldown.
    swap = 26.5
    make_runner(now: 21_060, collectors: cols).run
    assert_equal 3, @sent.length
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

  def test_redact_cmd_scrubs_credential_shapes_and_strips_to_ascii
    assert_equal "curl -H Authorization: Bearer [REDACTED]",
                 SysWatchdog.redact_cmd("curl -H Authorization: Bearer abc123XYZ")
    assert_equal "somecmd FOO=[REDACTED]", SysWatchdog.redact_cmd("somecmd FOO=secret arg")
    assert_equal "curl https://[REDACTED]@example.com/x",
                 SysWatchdog.redact_cmd("curl https://user:hunter2@example.com/x")
    assert_equal "gh auth login --with-token [REDACTED]",
                 SysWatchdog.redact_cmd("gh auth login --with-token ghp_FAKE")

    # Flags shaped like `--host=foo.com` are not env-assignment-shaped (anchored on a
    # leading word char, not `-`), so they're left alone.
    assert_equal "mycmd --host=foo.com", SysWatchdog.redact_cmd("mycmd --host=foo.com")

    # Non-printable / non-ASCII bytes are stripped.
    assert_equal "weirdcmd argwithbell", SysWatchdog.redact_cmd("weird\xE2\x98\x83cmd arg\twith\abell".dup.force_encoding("UTF-8"))
  end

  def test_redact_cmd_scrubs_dash_flag_short_flag_and_header_credential_shapes
    # Values with no credential-prefix (e.g. no `ghp_`) must still be redacted when the
    # flag/key/header name itself is credential-shaped.
    assert_equal "mycmd --token=[REDACTED]", SysWatchdog.redact_cmd("mycmd --token=placeholderA")
    assert_equal "mycmd --password=[REDACTED]", SysWatchdog.redact_cmd("mycmd --password=placeholderB")
    assert_equal "mycmd --token [REDACTED]", SysWatchdog.redact_cmd("mycmd --token placeholderC")
    assert_equal "curl -p [REDACTED]", SysWatchdog.redact_cmd("curl -p placeholderD example.com")
    assert_equal "curl -u [REDACTED]",
                 SysWatchdog.redact_cmd("curl -u someuser:placeholderE example.com") # gitleaks:allow (fake credential for the redaction test)
    assert_equal "curl -H X-Api-Key: [REDACTED]", SysWatchdog.redact_cmd("curl -H X-Api-Key: placeholderF")
    assert_equal "curl -H Authorization: token [REDACTED]",
                 SysWatchdog.redact_cmd("curl -H Authorization: token placeholderG")
    assert_equal "mycmd MY-KEY=[REDACTED]", SysWatchdog.redact_cmd("mycmd MY-KEY=placeholderH")

    # Still not credential-shaped (key has no dash and no credential keyword) --
    # unaffected by the widened dash/keyword matching above.
    assert_equal "mycmd --host=foo.com", SysWatchdog.redact_cmd("mycmd --host=foo.com")
  end

  def test_redact_compact_authorization_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("curl -H Authorization:Bearer placeholder")
  end

  def test_redact_schemeless_authorization_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("curl -H Authorization: placeholder")
  end

  def test_redact_glued_user_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("curl -uplaceholder")
  end

  def test_redact_glued_password_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("tool -pplaceholder")
  end

  def test_build_tools_with_long_word_options_are_shown
    ["xcodebuild -project Botsun.xcodeproj -scheme Botsun -parallel-testing-enabled NO",
     "/usr/bin/swift-frontend -frontend -c -primary-file a.swift",
     "clang -pthread -c a.c"].each { |cmd| assert_equal cmd, SysWatchdog.redact_cmd(cmd) }
  end

  def test_glued_fake_password_stays_hidden_for_other_programs
    ["mysql -pplaceholder", "/opt/homebrew/bin/mysqldump -uroot -pplaceholder db", "psql -Uplaceholder",
     "sshpass -pplaceholder ssh host", "sudo mysql -pplaceholder", "unknown -project placeholder",
     "/tmp/xcodebuild/mysql -pplaceholder"].each { |cmd| assert_equal "[REDACTED]", SysWatchdog.redact_cmd(cmd) }
  end

  def test_fake_script_run_by_swift_frontend_stays_hidden
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("swift-frontend -frontend -interpret a.swift -- -pplaceholder")
  end

  def test_shown_build_tool_still_hides_a_fake_token
    assert_equal "xcodebuild -project A.xcodeproj --token [REDACTED]",
                 SysWatchdog.redact_cmd("xcodebuild -project A.xcodeproj --token placeholder")
  end

  def test_thermal_alert_names_a_build_tool
    rows = SysWatchdog.parse_ps("95 1 123 1024 95 05:00 ericboehs /usr/bin/xcodebuild -project Botsun.xcodeproj")
    runner = make_runner(thermal_min_s: 0, collectors: { processes: -> { rows }, thermal: -> { 2 } })
    assert_includes runner.evaluate({})[:anomalies].fetch("thermal")[:summary], "`xcodebuild` 95%"
  end

  def test_redact_separated_assignment_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("tool --token= placeholder")
  end

  def test_redact_quoted_spaces_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("tool --token 'placeholder one two'")
  end

  def test_fake_flattened_ps_value_stops_at_redaction
    rows = SysWatchdog.parse_ps("777 1 777 12582912 5.0 05:00 ericboehs tool --token placeholder one two\n")
    result = make_runner(collectors: { processes: -> { rows } }).run
    summary = result[:anomalies].fetch("ram:777")[:summary]
    assert_includes summary, "`tool --token [REDACTED]`"
    refute_match(/placeholder|one two/, [summary, @sent, File.read(@state)].join)
  end

  def test_fake_redacted_thermal_processes_keep_pids
    rows = SysWatchdog.parse_ps([95, 90, 75].map { |cpu| "#{cpu} 1 123 1024 #{cpu} 05:00 ericboehs ssh -p2222" }.join("\n"))
    runner = make_runner(thermal_min_s: 0, collectors: { processes: -> { rows }, thermal: -> { 2 } })
    summary = runner.evaluate({})[:anomalies].fetch("thermal")[:summary]
    [95, 90, 75].each { |pid| assert_includes summary, "PID #{pid}" }
    refute_includes summary, "2222"
  end

  def test_redact_query_in_fake_command
    assert_equal "[REDACTED]", SysWatchdog.redact_cmd("curl https://example.test/?access_token=placeholder")
  end

  def test_untrusted_cmd_label
    assert_equal "cmd (untrusted): `foo bar`", SysWatchdog.untrusted_cmd("foo bar")
  end

  def test_parse_ps_redacts_before_cutting_a_long_command
    cmd = "tool #{'x' * 150} https://someuser:fakevalue123@example.test/path"
    procs = SysWatchdog.parse_ps("123 1 123 1024 1.0 01:00 eric #{cmd}\n")
    shown = procs.first[:cmd_display]
    refute_includes shown, "fakeva"
    assert_operator shown.length, :<=, 180
  end

  def test_ram_alert_summary_redacts_and_labels_cmd_as_untrusted
    secret_proc = {
      pid: 777, ppid: 1, pgid: 777, rss_gb: 12.0, pcpu: 5.0, etime_s: 300, etime: "05:00",
      user: "ericboehs", cmd: "curl -H Authorization: Bearer abc123XYZ",
      cmd_display: SysWatchdog.redact_cmd("curl -H Authorization: Bearer abc123XYZ")
    }
    cols = { processes: -> { [secret_proc] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    r = make_runner(now: 1000, collectors: cols)
    res = r.run
    summary = res[:anomalies]["ram:777"][:summary]
    assert_includes summary, "cmd (untrusted): `curl -H Authorization: Bearer [REDACTED]`"
    refute_includes summary, "abc123XYZ"
  end

  def test_allowlist_matches_argv0_basename_only
    # A command that merely mentions an allowlisted word in a path argument (not argv[0])
    # must NOT be allowlisted -- only argv[0]'s basename counts.
    not_allowlisted = { pid: 1, ppid: 10, pgid: 1, rss_gb: 20.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "rsync -a /Users/ericboehs/Music /backup", cmd_display: "rsync -a /Users/ericboehs/Music /backup" }
    # argv[0]'s basename matches an allowlist entry.
    allowlisted = { pid: 2, ppid: 10, pgid: 2, rss_gb: 20.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "/Applications/Music.app/Contents/MacOS/Music --flag", cmd_display: "/Applications/Music.app/Contents/MacOS/Music --flag" }

    cols = { processes: -> { [not_allowlisted, allowlisted] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    r1 = make_runner(now: 1000, collectors: cols).run
    assert_equal ["ram:1"], r1[:anomalies].keys
  end

  def test_state_and_log_files_are_written_0600
    runner = make_runner(now: 1000, collectors: { processes: -> { [] }, swap_gb: -> { 0.5 }, battery: -> { nil }, wals: -> { [] } })
    runner.run
    runner.log_line("touch") # force the log file into existence even on a healthy tick

    assert_equal 0o600, File.stat(@state).mode & 0o777
    assert_equal 0o600, File.stat(@log).mode & 0o777
  end

  def test_log_line_caps_large_log_files
    FileUtils.mkdir_p(File.dirname(@log))
    File.write(@log, ("x" * 1024 + "\n") * 6_000) # ~6 MB
    assert_operator File.size(@log), :>, 5 * 1024 * 1024

    runner = make_runner(now: 1000, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } })
    runner.log_line("hello")

    assert_operator File.size(@log), :<, 2 * 1024 * 1024
    assert_includes File.read(@log), "hello"
  end

  def test_recovery_requires_two_clean_ticks_and_survives_failed_delivery
    big = [{ pid: 55, ppid: 10, pgid: 10, rss_gb: 15.0, pcpu: 10.0, etime_s: 200, etime: "03:20", user: "ericboehs", cmd: "badproc", cmd_display: "badproc" }]
    cols = { processes: -> { big }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    empty = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }

    make_runner(now: 1000, collectors: cols).run # streak 1, no alert
    make_runner(now: 1060, collectors: cols).run # streak 2, alerts
    assert_equal 1, @sent.length

    # Tick 3: first clean tick -- not enough to resolve yet, no message sent at all
    make_runner(now: 1120, collectors: empty).run
    assert_equal 1, @sent.length

    # Tick 4: second clean tick -- recovery is due, but delivery fails -> entry stays
    # pending (not dropped), so the next tick retries it instead of losing it silently.
    failing = ->(_) { false }
    make_runner(now: 1180, sender: failing, collectors: empty).run
    assert_equal 1, @sent.length
    state = JSON.parse(File.read(@state))
    assert state["items"]["ram:55"], "recovery entry must survive a failed delivery, not be dropped"

    # Tick 5: delivery finally succeeds -> recovery sent and entry is removed
    make_runner(now: 1240, collectors: empty).run
    assert_equal 2, @sent.length
    assert_includes @sent[1][:message], "resolved ram:"
    state = JSON.parse(File.read(@state))
    refute state["items"].key?("ram:55")
  end

  def test_clean_tick_drops_a_stale_non_alerting_streak
    big = [{ pid: 321, ppid: 10, pgid: 10, rss_gb: 15.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "badproc", cmd_display: "badproc" }]
    cols = { processes: -> { big }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    empty = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }

    make_runner(now: 1000, collectors: cols).run   # streak 1, not enough to alert (hits_required=2)
    assert_empty @sent
    make_runner(now: 1060, collectors: empty).run   # clean tick -- the blip didn't continue
    assert_empty @sent

    # A brand-new, unrelated single hit much later. If the stale streak=1 entry from the
    # first tick had survived the clean tick instead of being dropped, this would combine
    # with it to reach hits_required=2 and alert immediately.
    make_runner(now: 1900, collectors: cols).run
    assert_empty @sent
    state = JSON.parse(File.read(@state))
    assert_equal 1, state["items"]["ram:321"]["streak"], "stale streak must not survive a clean tick"
  end

  def test_deliver_popen3_bounds_a_partial_line_with_no_trailing_newline_by_the_deadline
    # A child that writes a partial reply (no `\n`) and then hangs must not be able to
    # block past deliver_deadline_s waiting for a newline that never arrives.
    runner = make_runner(now: 1000, sender: nil, deliver_deadline_s: 0.2)
    started = Time.now
    reply_line, _err, status, timed_out =
      runner.send(:deliver_popen3, ["sh", "-c", "printf 'partial'; sleep 2"], {}, "{}")
    elapsed = Time.now - started

    assert timed_out
    assert_nil reply_line
    refute status&.success?
    assert_operator elapsed, :<, 1.0
  end

  def test_capture2_deadline_escalates_to_kill_for_a_child_that_ignores_term
    started = Time.now
    out, _err, status, timed_out =
      SysWatchdog.capture2_deadline(["sh", "-c", "trap '' TERM; sleep 10"], deadline_s: 0.2)
    elapsed = Time.now - started

    assert timed_out
    assert_equal "", out
    refute status&.success?
    # Bounded by the ~2s TERM->KILL escalation window, not the child's full sleep.
    assert_operator elapsed, :<, 4.0
  end

  def test_save_state_ignores_a_planted_tmp_symlink
    victim = File.join(@tmp, "victim.txt")
    File.write(victim, "victim-untouched\n")
    File.chmod(0o644, victim)
    File.symlink(victim, "#{@state}.tmp.#{Process.pid}")

    runner = make_runner(now: 1000, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } })
    runner.send(:save_state, { "items" => {}, "battery" => {} })

    assert_equal "victim-untouched\n", File.read(victim)
    assert_equal 0o600, File.stat(@state).mode & 0o777
    assert_equal 0o644, File.stat(victim).mode & 0o777
  end

  def test_log_line_refuses_to_follow_a_symlinked_log_file
    victim = File.join(@tmp, "victim.log")
    File.write(victim, "victim-untouched\n")
    FileUtils.rm_f(@log)
    File.symlink(victim, @log)

    runner = make_runner(now: 1000, collectors: { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } })
    runner.log_line("hello") # log_line rescues internally; must not follow the symlink

    assert_equal "victim-untouched\n", File.read(victim)
  end

  def test_valid_host_re_rejects_hosts_starting_with_a_dash
    assert SysWatchdog::VALID_HOST_RE.match?("coop")
    assert SysWatchdog::VALID_HOST_RE.match?("e14.local")
    refute SysWatchdog::VALID_HOST_RE.match?("-v")
    refute SysWatchdog::VALID_HOST_RE.match?("-oProxyCommand=evil")
  end

  def test_deliver_rejects_invalid_target_host
    runner = make_runner(now: 1000, target_host: "-oProxyCommand=evil", local_delivery: false, sender: nil)
    refute runner.send(:deliver, "hello")
    assert_includes File.read(@log), "invalid target host"
  end

  def test_fetch_remote_snapshot_rejects_invalid_host
    assert_nil SysWatchdog.fetch_remote_snapshot("-oProxyCommand=evil")
    assert_nil SysWatchdog.fetch_remote_snapshot("bad host; rm -rf")
  end

  def test_capture2_deadline_term_kills_a_hung_child
    started = Time.now
    out, _err, status, timed_out = SysWatchdog.capture2_deadline(["sleep", "5"], deadline_s: 0.2)
    elapsed = Time.now - started

    assert timed_out
    assert_equal "", out
    refute status&.success?
    assert_operator elapsed, :<, 3.0
  end

  def test_deliver_popen3_times_out_without_a_reply_and_kills_the_child
    runner = make_runner(now: 1000, sender: nil, deliver_deadline_s: 0.2)
    started = Time.now
    reply_line, _err, status, timed_out = runner.send(:deliver_popen3, ["sh", "-c", "sleep 5"], {}, "{}")
    elapsed = Time.now - started

    assert timed_out
    assert_nil reply_line
    refute status&.success?
    assert_operator elapsed, :<, 3.0
  end

  def test_status_remote_normalises_host_like_for_remote
    snap = { user: "agent", ram_gb: 16.0, swap_gb: 0.0, disk: nil, processes: [], wals: [] }
    SysWatchdog::Runner.for_remote("CoOp", snap, home: @tmp, now: 1000, sender: ->(_p) { true }).run

    status_runner = SysWatchdog::Runner.new(host: SysWatchdog.normalize_host("CoOp"), remote: "CoOp", home: @tmp)
    state = status_runner.load_state
    refute_equal({ "items" => {}, "battery" => {} }, state)
  end

  def test_tart_vm_is_allowlisted_for_ram_and_cpu
    vm = { pid: 42_102, ppid: 1, pgid: 42_102, rss_gb: 15.0, pcpu: 300.0, etime_s: 20_000, etime: "05:33:20", user: "ericboehs",
           cmd: "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine" }
    vm[:cmd_display] = vm[:cmd]
    cols = { processes: -> { [vm] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    make_runner(now: 1000, collectors: cols).run
    res = make_runner(now: 1060, collectors: cols).run
    assert_empty res[:anomalies]
    assert_empty @sent
  end

  def test_tart_allowlist_is_exact_not_a_substring_match
    # "tart" (substring) used to also allowlist any argv[0] basename merely containing
    # it: restart, kickstart, or the macOS StartupDiskWidgetExtension. "=tart" must
    # match only the literal name, while the real tart VM process stays allowlisted.
    restart = { pid: 1, ppid: 10, pgid: 1, rss_gb: 20.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "restart", cmd_display: "restart" }
    widget = { pid: 2, ppid: 10, pgid: 2, rss_gb: 20.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs",
               cmd: "/System/Library/CoreServices/StartupDiskWidgetExtension", cmd_display: "/System/Library/CoreServices/StartupDiskWidgetExtension" }
    tart = { pid: 3, ppid: 10, pgid: 3, rss_gb: 20.0, pcpu: 5.0, etime_s: 300, etime: "05:00", user: "ericboehs", cmd: "tart run myvm", cmd_display: "tart run myvm" }

    cols = { processes: -> { [restart, widget, tart] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] } }
    r1 = make_runner(now: 1000, collectors: cols).run
    assert_equal %w[ram:1 ram:2].sort, r1[:anomalies].keys.sort
  end

  def test_parse_thermal_level
    assert_equal 2, SysWatchdog.parse_thermal_level("com.apple.system.thermalpressurelevel 2\n")
    assert_nil SysWatchdog.parse_thermal_level("")
    assert_equal "heavy", SysWatchdog.thermal_name(2)
  end

  def test_cmd_display_name_prefers_the_app_bundle_over_the_first_space
    assert_equal "Google Chrome.app", SysWatchdog.cmd_display_name("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome --type=renderer")
    assert_equal "WebContent", SysWatchdog.cmd_display_name("/x/WebContent --flag")
  end

  def test_thermal_alerts_after_ten_minutes_heavy_and_resets_when_it_cools
    level = 2
    hot = { pid: 71_285, ppid: 1, pgid: 71_285, rss_gb: 2.0, pcpu: 120.0, etime_s: 60, etime: "01:00", user: "ericboehs", cmd: "/x/WebContent" }
    hot[:cmd_display] = hot[:cmd]
    cols = { processes: -> { [hot] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] }, thermal: -> { level } }

    (0..9).each { |i| make_runner(now: 1000 + (i * 60), collectors: cols).run }
    assert_empty @sent, "9 minutes of heavy must not alert"

    res = make_runner(now: 1600, collectors: cols).run
    assert res[:anomalies].key?("thermal")
    assert_equal 1, @sent.length
    assert_match(/thermal pressure heavy for 10m/, @sent.last.to_s)
    assert_match(/`WebContent` 120%/, @sent.last.to_s)

    # A dip below heavy resets the timer; two clean ticks resolve the alert.
    level = 1
    make_runner(now: 1660, collectors: cols).run
    make_runner(now: 1720, collectors: cols).run
    assert_match(/resolved/i, @sent.last.to_s)

    level = 2
    res = make_runner(now: 1780, collectors: cols).run
    refute res[:anomalies].key?("thermal"), "timer restarts after cooling down"
  end

  def test_thermal_unavailable_is_ignored
    cols = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] }, thermal: -> { nil } }
    res = make_runner(now: 1000, collectors: cols).run
    assert_empty res[:anomalies]
  end

  def test_a_failed_thermal_probe_does_not_reset_the_heavy_since_timer
    # A single nil reading mid-streak (a flaky notifyutil call) must not restart the
    # 10-minute clock: update_thermal_state must carry heavy_since forward unchanged.
    level = 2
    hot = { pid: 71_285, ppid: 1, pgid: 71_285, rss_gb: 2.0, pcpu: 120.0, etime_s: 60, etime: "01:00", user: "ericboehs", cmd: "/x/WebContent" }
    hot[:cmd_display] = hot[:cmd]
    cols = { processes: -> { [hot] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] }, thermal: -> { level } }

    (0..4).each { |i| make_runner(now: 1000 + (i * 60), collectors: cols).run } # 5 ticks heavy

    level = nil # one failed probe
    make_runner(now: 1300, collectors: cols).run

    level = 2 # back to heavy for the remaining 5 ticks
    (5..9).each { |i| make_runner(now: 1000 + (i * 60), collectors: cols).run }
    res = make_runner(now: 1600, collectors: cols).run

    assert res[:anomalies].key?("thermal"), "heavy_since must survive the failed probe, not restart"
  end

  def test_a_long_thermal_probe_outage_restarts_the_heavy_since_timer
    level = 2
    hot = { pid: 71_285, ppid: 1, pgid: 71_285, rss_gb: 2.0, pcpu: 120.0, etime_s: 60, etime: "01:00", user: "ericboehs", cmd: "/x/WebContent" }
    hot[:cmd_display] = hot[:cmd]
    cols = { processes: -> { [hot] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] }, thermal: -> { level } }

    (0..4).each { |i| make_runner(now: 1000 + (i * 60), collectors: cols).run } # 5 ticks heavy

    level = nil # hours of failed probes
    (0..120).each { |i| make_runner(now: 1300 + (i * 60), collectors: cols).run }

    level = 2
    res1 = make_runner(now: 9000, collectors: cols).run
    res2 = make_runner(now: 9060, collectors: cols).run
    refute res1[:anomalies].key?("thermal"), "the first heavy reading after an outage starts a new streak"
    refute res2[:anomalies].key?("thermal")
    assert_empty @sent
  end

  def test_thermal_alert_resolved_by_two_failed_probes_does_not_re_alert_at_once
    level = 2
    hot = { pid: 71_285, ppid: 1, pgid: 71_285, rss_gb: 2.0, pcpu: 120.0, etime_s: 60, etime: "01:00", user: "ericboehs", cmd: "/x/WebContent" }
    hot[:cmd_display] = hot[:cmd]
    cols = { processes: -> { [hot] }, swap_gb: -> { 0.0 }, battery: -> { nil }, wals: -> { [] }, thermal: -> { level } }

    (0..10).each { |i| make_runner(now: 1000 + (i * 60), collectors: cols).run }
    assert_equal 1, @sent.length

    level = nil
    make_runner(now: 1660, collectors: cols).run
    make_runner(now: 1720, collectors: cols).run
    assert_equal 2, @sent.length
    assert_match(/resolved thermal/, @sent.last.to_s)

    level = 2
    res = make_runner(now: 1780, collectors: cols).run
    refute res[:anomalies].key?("thermal"), "a resolved alert restarts its 10-minute clock"
    assert_equal 2, @sent.length
  end

  def test_weak_charger_alerts_after_holding_well_below_the_ac_peak
    batt = { on_ac: true, pct: 90, discharging: false, charging: false }
    cols = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { batt }, wals: -> { [] } }
    make_runner(now: 1000, collectors: cols).run

    batt = { on_ac: true, pct: 79, discharging: false, charging: false } # 11 below peak
    [1060, 2000, 2800].each { |t| make_runner(now: t, collectors: cols).run }
    assert_empty @sent, "under 30 minutes below the peak stays quiet"

    [2860, 2920].each { |t| make_runner(now: t, collectors: cols).run }
    assert_equal 1, @sent.length
    assert_includes @sent.last[:message], "ac_drain:"
    assert_includes @sent.last[:message], "79%"
  end

  def test_weak_charger_clock_clears_once_it_charges
    batt = { on_ac: true, pct: 90, discharging: false, charging: false }
    cols = { processes: -> { [] }, swap_gb: -> { 0.0 }, battery: -> { batt }, wals: -> { [] } }
    make_runner(now: 1000, collectors: cols).run
    batt = { on_ac: true, pct: 79, discharging: false, charging: false }
    make_runner(now: 1060, collectors: cols).run
    batt = { on_ac: true, pct: 80, discharging: false, charging: true }
    make_runner(now: 1500, collectors: cols).run
    batt = { on_ac: true, pct: 79, discharging: false, charging: false }
    [2860, 2920].each { |t| make_runner(now: t, collectors: cols).run }
    assert_empty @sent, "charging restarts the weak-charger clock"
  end

  def test_backticks_in_untrusted_names_cannot_close_the_code_span
    assert_equal "cmd (untrusted): `rm ' -rf'`", SysWatchdog.untrusted_cmd("rm ` -rf`")
    assert_equal "ev'il", SysWatchdog.cmd_display_name("/x/ev`il --flag")
    assert_equal "A'pp.app", SysWatchdog.cmd_display_name("/Applications/A`pp.app/Contents/MacOS/x")
  end
end
