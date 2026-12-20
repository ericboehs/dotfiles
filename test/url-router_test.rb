# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"

class UrlRouterTest < Minitest::Test
  REPO_ROOT = File.expand_path("..", __dir__)
  SRC = File.join(REPO_ROOT, "tools/url-router/main.swift")
  CONFIG = File.join(REPO_ROOT, ".config/url-router/rules.txt")
  OPEN_ON_REMOTE = File.join(REPO_ROOT, "bin/open-on-remote")

  # Compiled once, from the current main.swift, rather than whatever happens to
  # be installed at ~/Applications/URL Router.app — a stale build would pass or
  # fail no matter what the source says. Skip only when swiftc itself is
  # missing (Linux, CI); any other build failure is a real test failure.
  SWIFTC = begin
    path = `command -v swiftc 2>/dev/null`.strip
    path.empty? ? nil : path
  end

  if SWIFTC
    BUILD_DIR = Dir.mktmpdir("url-router-test-")
    BINARY = File.join(BUILD_DIR, "url-router")
    _build_out, BUILD_ERROR, build_status = Open3.capture3(
      SWIFTC, "-O", "-framework", "AppKit", SRC, "-o", BINARY
    )
    BUILD_OK = build_status.success?
    Minitest.after_run { FileUtils.remove_entry(BUILD_DIR) }
  else
    BINARY = nil
    BUILD_OK = false
    BUILD_ERROR = nil
  end

  def run_binary(*args)
    skip "swiftc not found; can't compile tools/url-router/main.swift for tests" unless SWIFTC
    assert BUILD_OK, "tools/url-router/main.swift failed to compile:\n#{BUILD_ERROR}"
    Open3.capture3(BINARY, *args)
  end

  def match(url, config: CONFIG)
    out, err, st = run_binary("--match", "--config", config, url)
    assert st.success?, "url-router --match failed: #{err}"
    out.strip
  end

  # --- helpers for bin/open-on-remote's test-only env overrides ---

  def write_stub(dir, name, body)
    path = File.join(dir, name)
    File.write(path, body)
    File.chmod(0o755, path)
    path
  end

  # Records every invocation's argv (one per line) and stdin under $STUB_LOG_DIR,
  # numbered in call order, so tests can assert on exact ssh/pbcopy/osascript/open
  # invocations without touching the real binaries, the clipboard, or Notification
  # Center.
  RECORDER_PREAMBLE = <<~'SH'
    #!/bin/bash
    n_file="$STUB_LOG_DIR/.n"
    n=0
    [ -f "$n_file" ] && n=$(cat "$n_file")
    n=$((n + 1))
    echo "$n" > "$n_file"
    printf '%s\n' "$@" > "$STUB_LOG_DIR/argv.$n"
    cat > "$STUB_LOG_DIR/stdin.$n"
  SH

  def stub_recorder(dir, name, tail = "exit \"${STUB_EXIT_CODE:-0}\"\n")
    write_stub(dir, name, RECORDER_PREAMBLE + tail)
  end

  def logged_calls(log_dir)
    n = File.read(File.join(log_dir, ".n")).strip.to_i
    (1..n).map do |i|
      {
        argv: File.read(File.join(log_dir, "argv.#{i}")).lines(chomp: true),
        stdin: File.read(File.join(log_dir, "stdin.#{i}"))
      }
    end
  rescue Errno::ENOENT
    []
  end

  def run_open_on_remote(url, env = {}, extra_args = [])
    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, "log")
      Dir.mkdir(log_dir)
      base_env = {
        "URL_ROUTER_REMOTE_HOST" => "work-mac",
        "URL_ROUTER_SSH_BIN" => stub_recorder(dir, "ssh"),
        "URL_ROUTER_PBCOPY_BIN" => stub_recorder(dir, "pbcopy"),
        "URL_ROUTER_OSASCRIPT_BIN" => stub_recorder(dir, "osascript"),
        "URL_ROUTER_OPEN_BIN" => stub_recorder(dir, "open"),
        "URL_ROUTER_SOCK_DIR" => File.join(dir, "sock"),
        "STUB_LOG_DIR" => log_dir
      }
      out, err, st = Open3.capture3(base_env.merge(env), OPEN_ON_REMOTE, *extra_args, url)
      yield out, err, st, log_dir
    end
  end

  def test_routes_va_sharepoint_and_internal_va_to_remote
    sharepoint = "https://dvagov.sharepoint.com/:w:/r/sites/EEResponseTeam/_layouts/15/Doc.aspx?sourcedoc=%7B4C69532E-3554-4956-A43A-ED1C4471925A%7D&file=ContainerizationPhase2_EI_Milestones_20261207%20Copy.docx&action=default&mobileredirect=true&wdwpf=doclib-c"
    assert_equal "remote", match(sharepoint)
    assert_equal "remote", match("https://yourit.va.gov/va?id=sc_cat_item")
    assert_equal "remote", match("https://vicbdc.prod.va.gov/admin")
    assert_equal "remote", match("https://hrt424.dynatrace-managed.com/e/abc#problems")
    assert_equal "remote", match("https://outlook.office365.com/owa/?ItemID=abc")
    assert_equal "remote-msteams", match("https://teams.microsoft.com/l/message/19:abc@thread.v2/1797602814889")
    assert_equal "remote-msteams", match("https://teams.microsoft.com/l/chat/19%3Ameeting_NTQyY2RlM2MtYjllNC00MGIwLTg1ODktNDljOTNhYzVhNjQx%40thread.v2/conversations?context=%7B%22contextType%22%3A%22chat%22%7D")
    assert_equal "remote-msteams", match("https://teams.microsoft.com/l/channel/19:abc@thread.tacv2/General")
    assert_equal "remote-msteams", match("https://teams.microsoft.com/v2/")
  end

  def test_teams_meeting_links_route_to_msteams_and_rewrite
    meet = "https://teams.microsoft.com/meet/260315734540902?p=sameGwZC7odkKDwrYG"
    join = "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0?context=%7b%7d"
    launcher = "https://teams.microsoft.com/dl/launcher/launcher.html?url=%2F_%23%2Fl%2Fmeetup-join%2F19%3Aabc%40thread.v2%2F0"
    chat = "https://teams.microsoft.com/l/chat/19%3Ameeting_NTQyY2RlM2MtYjllNC00MGIwLTg1ODktNDljOTNhYzVhNjQx%40thread.v2/conversations?context=%7B%22contextType%22%3A%22chat%22%7D"

    assert_equal "msteams", match(meet)
    assert_equal "msteams", match(join)
    assert_equal "msteams", match(launcher)

    out, err, st = run_binary("--rewrite-msteams", meet)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/meet/260315734540902?p=sameGwZC7odkKDwrYG", out.strip

    out, err, st = run_binary("--rewrite-msteams", launcher)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/l/meetup-join/19:abc@thread.v2/0", out.strip

    out, err, st = run_binary("--rewrite-msteams", chat)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/l/chat/19%3Ameeting_NTQyY2RlM2MtYjllNC00MGIwLTg1ODktNDljOTNhYzVhNjQx%40thread.v2/conversations?context=%7B%22contextType%22%3A%22chat%22%7D", out.strip
  end

  def test_path_matching_normalizes_dot_segments_and_only_checks_url_query_item
    # /meet/../l/chat resolves to /l/chat, which isn't the msteams-local /meet
    # prefix — it falls through to the remote-msteams catch-all instead.
    assert_equal "remote-msteams", match("https://teams.microsoft.com/meet/../l/chat/19:abc@thread.v2")

    # A decoy `x=/meet/` query param must not be enough to match the /meet
    # prefix; only the `url` query item (as /dl/launcher actually uses) counts.
    decoy = "https://teams.microsoft.com/dl/launcher/launcher.html" \
            "?x=%2Fmeet%2F&url=%2F_%23%2Fl%2Fchat%2F19%3Aabc%40thread.v2"
    assert_equal "remote-msteams", match(decoy)

    # The real /dl/launcher wrapping still works.
    launcher = "https://teams.microsoft.com/dl/launcher/launcher.html?url=%2F_%23%2Fl%2Fmeetup-join%2F19%3Aabc%40thread.v2%2F0"
    assert_equal "msteams", match(launcher)
  end

  def test_keeps_public_va_ghe_and_general_web_local
    assert_equal "local", match("https://www.va.gov/records/")
    assert_equal "local", match("https://va.gov/")
    assert_equal "local", match("https://api.va.gov/services")
    assert_equal "local", match("https://va.ghe.com/software/eert-ifams/pull/20")
    assert_equal "local", match("https://github.com/ericboehs/dotfiles")
    assert_equal "local", match("https://news.ycombinator.com/item?id=123")
  end

  def test_custom_config_directives_first_match_wins_and_comments
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "rules.txt")
      File.write(cfg, <<~TXT)
        # comment line
        remote-host work-mac
        !public.internal.test   # inline comment
        *.internal.test
        exact.example.org
      TXT
      out, err, st = run_binary("--remote-host", "--config", cfg)
      assert st.success?, err
      assert_equal "work-mac", out.strip

      assert_equal "local", match("https://public.internal.test/a", config: cfg)
      assert_equal "remote", match("https://secret.internal.test/a", config: cfg)
      assert_equal "remote", match("https://deep.sub.internal.test/a", config: cfg)
      assert_equal "local", match("https://internal.test/a", config: cfg)
      assert_equal "remote", match("https://EXACT.EXAMPLE.ORG/x", config: cfg)
    end
  end

  def test_remote_host_directive_rejects_values_that_look_like_ssh_options
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "rules.txt")
      File.write(cfg, "remote-host -oProxyCommand=whoami\n")
      out, err, st = run_binary("--remote-host", "--config", cfg)
      assert st.success?, err
      assert_equal "", out.strip, "a remote-host value starting with - must be rejected"
    end
  end

  def test_open_on_remote_validation
    _out, err, st = Open3.capture3(OPEN_ON_REMOTE, "--host", "work-mac", "file:///etc/passwd")
    refute st.success?
    assert_includes err, "invalid URL"

    _out, err, st = Open3.capture3(OPEN_ON_REMOTE, "--host", "work-mac", "javascript:alert(1)")
    refute st.success?
    assert_includes err, "invalid URL"

    _out, err, st = Open3.capture3({ "URL_ROUTER_REMOTE_HOST" => "" }, OPEN_ON_REMOTE, "https://example.com")
    refute st.success?
    assert_includes err, "no remote host set"
  end

  def test_open_on_remote_rejects_host_that_looks_like_an_ssh_option
    run_open_on_remote("https://example.com", {}, ["--host", "-oProxyCommand=whoami"]) do |_out, err, st, _log|
      refute st.success?
      assert_includes err, "refusing suspicious remote host"
    end
  end

  def test_open_on_remote_sends_every_rejection_through_clipboard_and_notify_fallback
    [
      ["javascript:alert(1)", {}, []],
      ["https://example.com", { "URL_ROUTER_REMOTE_HOST" => "" }, []],
      ["https://example.com", {}, ["--host", "-oProxyCommand=whoami"]]
    ].each do |url, env, extra_args|
      run_open_on_remote(url, env, extra_args) do |_out, _err, st, log_dir|
        refute st.success?
        calls = logged_calls(log_dir)
        pbcopy_calls = calls.select { |c| c[:argv].join.strip.empty? } # our stub pbcopy takes no args
        assert_operator calls.length, :>=, 2, "expected pbcopy and osascript to both run"
        assert pbcopy_calls.any? { |c| c[:stdin] == url }, "URL was not copied to the clipboard"
      end
    end
  end

  def test_open_on_remote_notification_survives_special_characters_in_the_reason
    # A reason holding a control character, a quote, a backslash and `#{` (now
    # reachable via `invalid URL: e.message` echoing the clicked URL) used to be
    # interpolated straight into the AppleScript source (`msg.inspect`), which
    # could break the generated script and lose the notification entirely. The
    # fix passes the message as a plain argv item to a fixed, generic script
    # instead, so nothing about its content can ever matter to the script text.
    tricky_host = "-oProxyCommand=whoami\t\"quote\"\\backslash\#{injected}"
    run_open_on_remote("https://example.com", {}, ["--host", tricky_host]) do |_out, err, st, log_dir|
      refute st.success?
      expected_reason = "refusing suspicious remote host #{tricky_host.inspect}"
      assert_includes err, expected_reason

      calls = logged_calls(log_dir)
      osascript_call = calls.find { |c| c[:argv].include?("end run") }
      refute_nil osascript_call, "osascript was not invoked"
      assert_equal(
        [
          "-e", "on run argv",
          "-e", 'display notification (item 1 of argv) with title "URL Router"',
          "-e", "end run",
          "#{expected_reason} \u2014 URL copied to clipboard."
        ],
        osascript_call[:argv],
        "the tricky reason must only ever appear as a trailing argv item, never embedded in the -e script text"
      )
    end
  end

  def test_open_on_remote_passes_url_only_over_stdin_with_keepalive_options
    run_open_on_remote("https://example.com/a?b=c&d=e") do |_out, _err, st, log_dir|
      assert st.success?
      calls = logged_calls(log_dir)
      ssh_call = calls.first
      refute_nil ssh_call
      assert_includes ssh_call[:argv], "ServerAliveInterval=3"
      assert_includes ssh_call[:argv], "ServerAliveCountMax=2"
      assert_includes ssh_call[:argv], "work-mac"
      refute(ssh_call[:argv].any? { |a| a.include?("example.com") }, "URL leaked into argv instead of stdin")
      assert_equal "https://example.com/a?b=c&d=e\n", ssh_call[:stdin]
    end
  end

  def test_open_on_remote_focuses_screen_sharing_only_after_success
    run_open_on_remote("https://example.com") do |_out, _err, st, log_dir|
      assert st.success?
      open_calls = logged_calls(log_dir).select { |c| c[:argv].any? { |a| a.include?("Screen Sharing.app") } }
      assert_equal 1, open_calls.length
    end

    run_open_on_remote("https://example.com", "STUB_EXIT_CODE" => "1") do |_out, _err, st, log_dir|
      refute st.success?
      open_calls = logged_calls(log_dir).select { |c| c[:argv].any? { |a| a.include?("Screen Sharing.app") } }
      assert_equal 0, open_calls.length, "Screen Sharing must not be raised before ssh has succeeded"
    end
  end

  def test_open_on_remote_retries_with_dash_s_none_after_a_hung_control_master
    hang_ssh = <<~'SH'
      #!/bin/bash
      n_file="$STUB_LOG_DIR/.n"
      n=0
      [ -f "$n_file" ] && n=$(cat "$n_file")
      n=$((n + 1))
      echo "$n" > "$n_file"
      printf '%s\n' "$@" > "$STUB_LOG_DIR/argv.$n"
      cat > "$STUB_LOG_DIR/stdin.$n"
      case " $* " in
        *" -O exit "*) exit 0 ;;
        *" -S none "*) exit 0 ;;
        *) exec sleep 30 ;; # exec so TERM/KILL on this pid actually stops the sleep
      esac
    SH

    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, "log")
      Dir.mkdir(log_dir)
      ssh_stub = write_stub(dir, "ssh", hang_ssh)
      env = {
        "URL_ROUTER_REMOTE_HOST" => "work-mac",
        "URL_ROUTER_REMOTE_TIMEOUT" => "0", # hard limit = timeout_s + 5 = 5s
        "URL_ROUTER_SSH_BIN" => ssh_stub,
        "URL_ROUTER_PBCOPY_BIN" => stub_recorder(dir, "pbcopy"),
        "URL_ROUTER_OSASCRIPT_BIN" => stub_recorder(dir, "osascript"),
        "URL_ROUTER_OPEN_BIN" => stub_recorder(dir, "open"),
        "URL_ROUTER_SOCK_DIR" => File.join(dir, "sock"),
        "STUB_LOG_DIR" => log_dir
      }

      started = Time.now
      out, err, st = Open3.capture3(env, OPEN_ON_REMOTE, "https://example.com")
      elapsed = Time.now - started

      assert st.success?, "expected the -S none retry to succeed: #{err}\n#{out}"
      assert_operator elapsed, :<, 15, "hard limit should kill the hung ssh in ~5s, not run to completion"

      calls = logged_calls(log_dir)
      assert_operator calls.length, :>=, 3, "expected: hung attempt, ControlMaster teardown, -S none retry"
      assert_includes calls[0][:argv], "ControlMaster=auto"
      assert_includes calls[1][:argv], "-O"
      assert_includes calls[1][:argv], "exit"
      assert_equal "work-mac", calls[1][:argv].last
      assert_includes calls[2][:argv], "none"
    end
  end

  def test_open_on_remote_sock_dir_hijack_guard
    Dir.mktmpdir do |dir|
      elsewhere = File.join(dir, "elsewhere")
      Dir.mkdir(elsewhere)
      sock_dir = File.join(dir, "sock")
      File.symlink(elsewhere, sock_dir)

      env = { "URL_ROUTER_SOCK_DIR" => sock_dir }
      run_open_on_remote("https://example.com", env) do |_out, err, st, _log|
        refute st.success?
        assert_includes err, "refusing to use"
      end
    end
  end
  def test_open_on_remote_kills_the_whole_ssh_group_and_bounds_the_teardown
    # The hung ssh and its -O exit both leave a child holding stderr open, as a
    # ProxyCommand helper would; only a process-group kill lets the click finish.
    hang_ssh = <<~'SH'
      #!/bin/bash
      n_file="$STUB_LOG_DIR/.n"
      n=0
      [ -f "$n_file" ] && n=$(cat "$n_file")
      n=$((n + 1))
      echo "$n" > "$n_file"
      printf '%s\n' "$@" > "$STUB_LOG_DIR/argv.$n"
      cat > "$STUB_LOG_DIR/stdin.$n"
      case " $* " in
        *" -S none "*) exit 0 ;;
        *) sleep 60 & wait ;;
      esac
    SH

    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, "log")
      Dir.mkdir(log_dir)
      env = {
        "URL_ROUTER_REMOTE_HOST" => "work-mac",
        "URL_ROUTER_REMOTE_TIMEOUT" => "0",
        "URL_ROUTER_SSH_BIN" => write_stub(dir, "ssh", hang_ssh),
        "URL_ROUTER_PBCOPY_BIN" => stub_recorder(dir, "pbcopy"),
        "URL_ROUTER_OSASCRIPT_BIN" => stub_recorder(dir, "osascript"),
        "URL_ROUTER_OPEN_BIN" => stub_recorder(dir, "open"),
        "URL_ROUTER_SOCK_DIR" => File.join(dir, "sock"),
        "STUB_LOG_DIR" => log_dir
      }

      started = Time.now
      _out, err, st = Open3.capture3(env, OPEN_ON_REMOTE, "https://example.com")
      elapsed = Time.now - started

      assert st.success?, "expected the -S none retry to succeed: #{err}"
      assert_operator elapsed, :<, 25, "a child holding the pipe must not outlive the hard limit"
    end
  end

  def test_open_on_remote_success_does_not_hang_on_a_lingering_grandchild
    # The direct ssh child exits 0 almost immediately, but backgrounds a
    # grandchild (standing in for a ProxyCommand helper) that inherits stdout/
    # stderr and keeps them open well past that -- reading the pipes to EOF
    # must not block the already-confirmed success forever.
    hang_after_success_ssh = <<~'SH'
      #!/bin/bash
      n_file="$STUB_LOG_DIR/.n"
      n=0
      [ -f "$n_file" ] && n=$(cat "$n_file")
      n=$((n + 1))
      echo "$n" > "$n_file"
      printf '%s\n' "$@" > "$STUB_LOG_DIR/argv.$n"
      cat > "$STUB_LOG_DIR/stdin.$n"
      ( sleep 60 ) &
      disown 2>/dev/null || true
      exit 0
    SH

    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, "log")
      Dir.mkdir(log_dir)
      env = {
        "URL_ROUTER_REMOTE_HOST" => "work-mac",
        "URL_ROUTER_REMOTE_TIMEOUT" => "0", # hard limit = timeout_s + 5 = 5s
        "URL_ROUTER_SSH_BIN" => write_stub(dir, "ssh", hang_after_success_ssh),
        "URL_ROUTER_PBCOPY_BIN" => stub_recorder(dir, "pbcopy"),
        "URL_ROUTER_OSASCRIPT_BIN" => stub_recorder(dir, "osascript"),
        "URL_ROUTER_OPEN_BIN" => stub_recorder(dir, "open"),
        "URL_ROUTER_SOCK_DIR" => File.join(dir, "sock"),
        "STUB_LOG_DIR" => log_dir
      }

      started = Time.now
      _out, err, st = Open3.capture3(env, OPEN_ON_REMOTE, "https://example.com")
      elapsed = Time.now - started

      assert st.success?, "ssh really did succeed; a lingering grandchild must not turn that into a failure: #{err}"
      assert_operator elapsed, :<, 15, "a grandchild holding the pipe must not hang the already-confirmed success path"
    end
  end

  def test_open_on_remote_falls_back_when_ssh_cannot_run
    Dir.mktmpdir do |dir|
      env = { "URL_ROUTER_SSH_BIN" => File.join(dir, "no-such-ssh") }
      run_open_on_remote("https://example.com/x", env) do |_out, err, st, log_dir|
        refute st.success?
        assert_includes err, "could not run"
        assert(logged_calls(log_dir).any? { |c| c[:stdin] == "https://example.com/x" }, "URL was not copied")
      end
    end
  end
end
