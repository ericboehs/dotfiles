# frozen_string_literal: true

# Tests for bin/triage-deck. Run: ruby test/triage-deck_test.rb
#
# Fake `slk`, `ssh`, `zsh` and `teems` scripts on PATH print canned decks (synthetic data only), so no
# network and no real accounts are touched.

require 'minitest/autorun'
require 'json'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'stringio'

SCRIPT = File.expand_path('../bin/triage-deck', __dir__)
load SCRIPT

class TriageDeckTest < Minitest::Test
  AVATAR = 'data:image/png;base64,iVBORw0KGgo='

  def setup
    @dir = Dir.mktmpdir
    @bin = File.join(@dir, 'bin')
    FileUtils.mkdir_p(@bin)
    @log = File.join(@dir, 'calls.log')
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def deck(*items)
    JSON.generate('type' => 'triage-deck', 'items' => items)
  end

  def item(id, source, at, **extra)
    { 'id' => id, 'source' => source, 'title' => "#{id} title", 'at' => at }.merge(extra.transform_keys(&:to_s))
  end

  # A fake command: logs its argv, then prints out (or exits code).
  def fake(name, out: '', code: 0, sleep_s: 0, ignore_term: false)
    path = File.join(@bin, name)
    File.write(path, <<~SH)
      #!/bin/sh
      echo "#{name} $*" >> #{@log}
      #{ignore_term ? "trap '' TERM" : ''}
      #{sleep_s.positive? ? "sleep #{sleep_s}" : ''}
      cat <<'JSON'
      #{out}
      JSON
      exit #{code}
    SH
    File.chmod(0o755, path)
  end

  # ssh runs its last argument (the remote command) through a fake zsh that runs fake teems.
  def fake_teems(chats:, mail:, banner: nil)
    File.write(File.join(@dir, 'chats.json'), chats)
    File.write(File.join(@dir, 'mail.json'), mail)
    script('ssh', <<~SH)
      echo "ssh $*" >> #{@log}
      for last; do :; done
      exec sh -c "$last"
    SH
    script('zsh', <<~SH)
      for arg; do echo "zsh-arg $arg"; done >> #{@log}
      #{banner ? "echo '#{banner}'" : ''}
      [ "$1" = -lc ] || exit 8
      exec sh -c "$2"
    SH
    script('teems', <<~SH)
      for arg; do echo "teems-arg $arg"; done >> #{@log}
      case "$1" in
        chats) cat #{@dir}/chats.json ;;
        mail) cat #{@dir}/mail.json ;;
        *) exit 9 ;;
      esac
    SH
  end

  def script(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!/bin/sh\n#{body}")
    File.chmod(0o755, path)
  end

  def run_deck(*args, env: {})
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'HOME' => @dir }.merge(env)
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT, '--stdout', *args)
    [status.success? ? JSON.parse(out) : out, err, status]
  end

  def test_merges_all_three_sources_newest_first
    fake('slk', out: deck(item('slack-1', 'slack', '1796000000.000100'), item('slack-2', 'slack', '1796000300.000100')))
    fake_teems(chats: deck(item('teams-1', 'teams', Time.at(1_796_000_200).utc.iso8601)),
               mail: deck(item('outlook-1', 'outlook', Time.at(1_796_000_100).utc.iso8601)))
    got, err, status = run_deck

    assert status.success?, err
    assert_equal 'triage-deck', got['type']
    assert_equal(%w[slack-2 teams-1 outlook-1 slack-1], got['items'].map { _1['id'] })
    assert_equal '2 Slack, 1 Teams, 1 Outlook', got['subtitle']
  end

  def test_teems_runs_over_ssh_on_gfew_with_the_workspace_and_read_only_flags
    fake('slk', out: deck)
    fake_teems(chats: deck, mail: deck)
    run_deck
    calls = File.read(@log)

    assert_match(/^slk unread --deck$/, calls)
    assert_match(/^ssh -o BatchMode=yes -o ClearAllForwardings=yes -o ConnectTimeout=10 gfew zsh -lc .*teems.*chats.*--unread.*--deck.*--workspace.*VA/, calls)
    assert_match(/^ssh .*teems.*mail.*list.*--unread.*--deck/, calls)
    refute_match(/[\s\\](read|mark|archive|trash)\b/i, calls)
  end

  def test_a_failed_source_is_named_and_the_rest_still_post
    fake('slk', out: 'boom', code: 3)
    fake_teems(chats: deck(item('teams-1', 'teams', '2026-12-09T10:00:00Z')), mail: 'not json')
    got, err, status = run_deck

    assert status.success?
    assert_equal(%w[teams-1], got['items'].map { _1['id'] })
    assert_equal '1 Teams; Slack unavailable; Outlook unavailable', got['subtitle']
    assert_match(/Slack unavailable \(exit 3/, err)
    assert_match(/Outlook unavailable \(output was not JSON\)/, err)
  end

  def test_items_the_canvas_would_refuse_are_dropped_or_trimmed
    bad = [
      item('x' * 41, 'slack', '1796000000.1'),
      { 'id' => 'no-title', 'source' => 'slack' },
      item('ok-1', 'slack', '1796000000.2', workspace: 'bad/name', avatarData: 'data:text/html;base64,AA==', url: 'http://x.example.com'),
      item('ok-2', 'slack', '1796000000.3', workspace: 'acme', avatarData: AVATAR, url: 'https://acme.example.com/a')
    ]
    fake('slk', out: deck(*bad))
    got, = run_deck('--no-teams', '--no-outlook')
    by_id = got['items'].to_h { [_1['id'], _1] }

    assert_equal(['ok-2', 'ok-1', 'x' * 40], got['items'].map { _1['id'] })
    refute by_id['ok-1'].key?('workspace')
    refute by_id['ok-1'].key?('avatarData')
    refute by_id['ok-1'].key?('url')
    assert_equal 'acme', by_id['ok-2']['workspace']
    assert_equal AVATAR, by_id['ok-2']['avatarData']
  end

  %w[short_first long_first].each do |order|
    define_method("test_fake_clipped_collision_#{order}") do
      ids = ['x' * 39, 'x' * 39 + '😀']
      ids.reverse! if order == 'long_first'
      fake('slk', out: deck(*ids.map { |id| item(id, 'slack', '1796000000.000100') }))
      out, err, status = run_deck('--no-teams', '--no-outlook')
      refute status.success?
      assert_empty out
      assert_includes err, 'conflicting card IDs'
    end
  end

  def test_caps_at_the_limit_and_dedupes_ids
    items = (1..30).map { |n| item("s-#{n}", 'slack', "17960#{format('%05d', n)}.000100") }
    fake('slk', out: deck(*items, items.first))
    got, err, = run_deck('--no-teams', '--no-outlook')

    assert_equal 25, got['items'].size
    assert_equal 's-30', got['items'].first['id']
    assert_match(/5 older items left out/, err)
  end

  def test_a_large_deck_drops_the_oldest_bodies_to_fit_the_canvas
    items = (1..25).map do |n|
      item("s-#{n}", 'slack', "17960#{format('%05d', n)}.000100").merge('body' => 'b' * 30_000)
    end
    fake('slk', out: deck(*items))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_operator JSON.generate(got).bytesize, :<=, 240 * 1024
    assert_equal 25, got['items'].size
    assert got['items'].first.key?('body')
    refute got['items'].last.key?('body')
  end

  def test_empty_everywhere_says_nothing_unread
    fake('slk', out: deck)
    fake_teems(chats: deck, mail: deck)
    got, = run_deck

    assert_empty got['items']
    assert_equal '0 Slack, 0 Teams, 0 Outlook', got['subtitle']
  end

  def test_no_sources_says_nothing_unread
    got, = run_deck('--no-slack', '--no-teams', '--no-outlook')

    assert_equal 'Nothing unread', got['subtitle']
  end

  def test_writes_a_private_file_and_prints_its_path
    fake('slk', out: deck(item('s-1', 'slack', '1796000000.1')))
    out_file = File.join(@dir, 'cache', 'deck.json')
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'HOME' => @dir }
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT, '--no-teams', '--no-outlook', '--out', out_file)

    assert status.success?, err
    assert_equal out_file, out.strip
    assert_equal 0o600, File.stat(out_file).mode & 0o777
    assert_equal(%w[s-1], JSON.parse(File.read(out_file))['items'].map { _1['id'] })
  end

  def test_rejects_a_bad_workspace_or_host
    _, err, status = run_deck('--workspace', 'a/b')

    assert_equal 2, status.exitstatus
    assert_match(/bad --workspace/, err)
    _, err, status = run_deck('--teams-host', '-oProxyCommand=x')

    assert_equal 2, status.exitstatus
    assert_match(/bad --teams-host/, err)
  end

  def test_local_teams_host_runs_teems_directly
    fake('teems', out: deck(item('teams-9', 'teams', '2026-12-09T10:00:00Z')))
    got, = run_deck('--no-slack', '--teams-host', 'local', '--workspace', 'Acme Corp')

    assert_equal(%w[teams-9], got['items'].map { _1['id'] })
    assert_match(/^teems chats --unread --deck --workspace Acme Corp$/, File.read(@log))
  end

  def test_a_workspace_with_a_space_reaches_remote_teems_as_one_argument
    fake_teems(chats: deck(item('teams-1', 'teams', '2026-12-09T10:00:00Z')), mail: deck)
    got, err, status = run_deck('--no-slack', '--workspace', 'Acme Corp')
    calls = File.read(@log).lines.map(&:chomp)

    assert status.success?, err
    assert_equal(%w[teams-1], got['items'].map { _1['id'] })
    assert_includes calls, 'zsh-arg -lc'
    assert_includes calls, 'zsh-arg teems chats --unread --deck --workspace Acme\\ Corp'
    assert_includes calls, 'teems-arg Acme Corp'
    refute_includes calls, 'teems-arg Acme'
    refute_includes calls, 'teems-arg Corp'
  end

  def test_login_shell_noise_before_the_json_is_skipped
    fake_teems(chats: deck(item('teams-1', 'teams', '2026-12-09T10:00:00Z')), mail: deck, banner: 'Last login: Wed Dec 9 on ttys001')
    got, err, status = run_deck('--no-slack')

    assert status.success?, err
    assert_equal(%w[teams-1], got['items'].map { _1['id'] })
    assert_equal '1 Teams, 0 Outlook', got['subtitle']
  end

  def test_a_source_that_hangs_times_out_after_the_env_timeout
    fake('slk', out: deck(item('s-1', 'slack', '1796000000.1')), sleep_s: 5)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got, err, status = run_deck('--no-teams', '--no-outlook', env: { 'TRIAGE_DECK_TIMEOUT' => '1' })
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert status.success?, err
    assert_operator took, :<, 4
    assert_empty got['items']
    assert_equal 'Slack unavailable', got['subtitle']
    assert_match(/Slack unavailable \(timed out after 1s\)/, err)
    refute_match(/IOError|terminated with exception/, err)
  end

  def test_a_source_that_ignores_term_is_killed
    fake('slk', out: deck, sleep_s: 8, ignore_term: true)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got, err, status = run_deck('--no-teams', '--no-outlook', env: { 'TRIAGE_DECK_TIMEOUT' => '1' })
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert status.success?, err
    assert_operator took, :<, 6
    assert_equal 'Slack unavailable', got['subtitle']
    assert_match(/Slack unavailable \(timed out after 1s\)/, err)
    refute_match(/IOError|terminated with exception/, err)
  end

  def cli_for(out_file)
    cli = TriageDeck::CLI.new(['--out', out_file], out: StringIO.new, err: StringIO.new, env: {})
    cli.parse!
    cli
  end

  def test_a_symlink_at_the_temp_path_is_never_followed
    out_file = File.join(@dir, 'deck.json')
    victim = File.join(@dir, 'victim')
    File.write(victim, 'keep me')
    planted = "#{out_file}.planted.tmp"
    File.symlink(victim, planted)
    cli = cli_for(out_file)
    cli.define_singleton_method(:temp_path) { planted }

    assert_raises(Errno::EEXIST) { cli.write('{"items":[]}') }
    assert_equal 'keep me', File.read(victim)
    assert File.symlink?(planted)
    refute File.exist?(out_file)
  end

  def test_an_existing_file_at_the_temp_path_is_never_written
    out_file = File.join(@dir, 'deck.json')
    planted = "#{out_file}.planted.tmp"
    File.write(planted, 'theirs')
    File.chmod(0o644, planted)
    cli = cli_for(out_file)
    cli.define_singleton_method(:temp_path) { planted }

    assert_raises(Errno::EEXIST) { cli.write('{"items":[]}') }
    assert_equal 'theirs', File.read(planted)
    assert_equal 0o644, File.stat(planted).mode & 0o777
    refute File.exist?(out_file)
  end

  def test_an_existing_default_dir_is_made_private
    fake('slk', out: deck(item('s-1', 'slack', '1796000000.1')))
    cache = File.join(@dir, '.cache', 'triage-deck')
    FileUtils.mkdir_p(cache)
    File.chmod(0o755, cache)
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'HOME' => @dir }
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT, '--no-teams', '--no-outlook')

    assert status.success?, err
    assert_equal File.join(cache, 'deck.json'), out.strip
    assert_equal 0o700, File.stat(cache).mode & 0o777
    assert_equal 0o600, File.stat(File.join(cache, 'deck.json')).mode & 0o777
  end

  def test_a_write_error_is_reported_and_leaves_no_temp_file
    fake('slk', out: deck)
    out_dir = File.join(@dir, 'is-a-dir')
    FileUtils.mkdir_p(File.join(out_dir, 'inside'))
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'HOME' => @dir }
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT, '--no-teams', '--no-outlook', '--out', out_dir)

    assert_equal 1, status.exitstatus
    assert_empty out
    assert_match(/\Atriage-deck: cannot write #{Regexp.escape(out_dir)} \(/, err)
    refute_match(/\.rb:\d+|from /, err)
    assert_empty Dir.glob(File.join(@dir, '*.tmp'))
  end

  def test_an_internal_argument_error_is_not_a_usage_error
    cli = TriageDeck::CLI.new(%w[--stdout --no-slack --no-teams --no-outlook], out: StringIO.new, err: StringIO.new, env: {})
    cli.define_singleton_method(:merge) { |_results| raise ArgumentError, 'internal bug' }

    error = assert_raises(ArgumentError) { cli.run }
    assert_equal 'internal bug', error.message
  end

  def test_a_workspace_starting_with_a_dash_is_refused
    _, err, status = run_deck('--workspace=-x')

    assert_equal 2, status.exitstatus
    assert_match(/bad --workspace "-x"/, err)
  end

  def test_id_does_not_split_a_surrogate_pair_at_the_canvas_limit
    fake('slk', out: deck(item("#{'a' * 39}😀", 'slack', '1796000000.1')))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_equal ['a' * 39], got['items'].map { _1['id'] }
  end

  def test_prompt_fits_the_canvas_utf16_limit
    got = one_item(reply: { 'draftPrompt' => '😀' * 1901 })

    assert_equal '😀' * 1900, got.dig('reply', 'draftPrompt')
  end

  def test_direct_values_over_the_utf16_limit_are_dropped_not_retargeted
    direct = { 'op' => 'mail.read', 'id' => '😀' * 80 }
    good = { 'label' => 'Read', 'direct' => direct }
    bad = good.merge('direct' => direct.merge('id' => "#{direct['id']}x"))

    assert_equal [good], one_item(actions: [bad, good])['actions']
  end

  def test_lookup_fields_respect_the_canvas_utf16_limit
    got = one_item(handle: '😀' * 81, login: '😀' * 80)

    refute got.key?('handle')
    assert_equal '😀' * 80, got['login']
  end

  def test_url_respects_the_canvas_utf16_limit
    refute one_item(url: "https://example.test/#{'😀' * 1000}").key?('url')
  end

  def test_a_long_id_is_cut_to_40
    fake('slk', out: deck(item("#{'y' * 40}z", 'slack', '1796000000.1')))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_equal(['y' * 40], got['items'].map { _1['id'] })
  end

  def test_jpg_and_uppercase_avatars_are_kept
    jpg = 'data:image/jpg;base64,/9j/4AAQ'
    upper = 'data:image/JPEG;base64,/9j/4AAQ'
    fake('slk', out: deck(item('a-1', 'slack', '1796000000.2', avatarData: jpg), item('a-2', 'slack', '1796000000.1', avatarData: upper)))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_equal([jpg, upper], got['items'].map { _1['avatarData'] })
  end

  def test_an_epoch_in_milliseconds_sorts_by_its_time
    fake('slk', out: deck(item('ts', 'slack', '1796000100.000100'), item('ms', 'slack', '1796000200000'),
                          item('iso', 'slack', Time.at(1_796_000_300).utc.iso8601), item('ms-num', 'slack', 1_796_000_150_000)))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_equal(%w[iso ms ms-num ts], got['items'].map { _1['id'] })
    assert_equal '1796000150000', got['items'][2]['at']
  end

  def test_equal_stamps_sort_by_id
    fake('slk', out: deck(item('b-2', 'slack', '1796000000.1'), item('b-3', 'slack', '1796000000.1'), item('b-1', 'slack', '1796000000.1')))
    got, = run_deck('--no-teams', '--no-outlook')

    assert_equal(%w[b-1 b-2 b-3], got['items'].map { _1['id'] })
  end

  def one_item(**extra)
    fake('slk', out: deck(item('i-1', 'slack', '1796000000.1', **extra)))
    got, err, status = run_deck('--no-teams', '--no-outlook')
    assert status.success?, err
    assert_equal 1, got['items'].size
    got['items'].first
  end

  def test_fields_outside_the_canvas_schema_are_left_out
    got = one_item(onclick: 'x', style: 'color:red', userId: 'U012ABCDEF', from: 'Ada')

    assert_equal %w[at from id source title userId], got.keys.sort
  end

  def test_label_fields_of_the_wrong_type_are_dropped
    got = one_item(from: 5, host: [], account: {}, badge: true, to: 1, mailbox: nil, folder: 'INBOX', workspace: 7)

    assert_equal %w[at folder id source title], got.keys.sort
    assert_equal 'INBOX', got['folder']
  end

  def test_a_message_id_the_canvas_would_refuse_is_dropped
    assert_equal '<a1@example.com>', one_item(messageId: '<a1@example.com>')['messageId']
    refute one_item(messageId: 'no-at-sign').key?('messageId')
    refute one_item(messageId: '<a1@example.com').key?('messageId')
    refute one_item(messageId: 42).key?('messageId')
  end

  def test_unread_must_be_true_or_false
    assert_equal false, one_item(unread: false)['unread']
    refute one_item(unread: 'yes').key?('unread')
  end

  def test_summary_and_body_are_cut_to_the_canvas_caps
    got = one_item(summary: 's' * 20_000, body: 'b' * 70_000, bodyHtml: 3)

    assert_equal 16 * 1024, got['summary'].bytesize
    assert_equal 64 * 1024, got['body'].bytesize
    refute got.key?('bodyHtml')
    refute one_item(summary: ['x']).key?('summary')
  end

  def test_producer_actions_and_reply_are_kept
    actions = [
      { 'label' => 'Mark read', 'direct' => { 'op' => 'slack.read', 'workspace' => 'acme', 'channel' => 'C0123ABCD' } },
      { 'label' => 'Archive', 'direct' => { 'op' => 'outlook.archive', 'id' => 'AAMkAD12' }, 'role' => 'archive' },
      { 'label' => 'Trash', 'direct' => { 'op' => 'mail.trash', 'account' => 'acme', 'id' => '42' } },
      { 'label' => 'Draft reply', 'prompt' => 'Draft a reply via slk to channel C0123ABCD.', 'style' => 'primary' }
    ]
    reply = { 'placeholder' => 'Reply in #eng', 'draftPrompt' => 'Draft it.', 'sendPrompt' => 'Send this: {text}',
              'direct' => { 'op' => 'mail.reply', 'account' => 'acme', 'id' => '42' } }
    got = one_item(actions: actions, reply: reply, messageId: '<m1@example.com>')

    assert_equal actions, got['actions']
    assert_equal reply.merge('direct' => reply['direct'].merge('messageId' => '<m1@example.com>')), got['reply']
  end

  def test_actions_the_canvas_would_refuse_are_dropped
    good = { 'label' => 'Mark read', 'direct' => { 'op' => 'slack.read', 'workspace' => 'acme', 'channel' => 'C0123ABCD' } }
    bad = [
      'Archive',
      { 'direct' => { 'op' => 'mail.read', 'account' => 'acme', 'id' => '1' } },
      { 'label' => 7, 'prompt' => 'p' },
      { 'label' => 'Run', 'direct' => { 'op' => 'shell.exec', 'cmd' => 'rm' } },
      { 'label' => 'Reply', 'direct' => { 'op' => 'slack.reply', 'workspace' => 'acme', 'channel' => 'C0123ABCD' } },
      { 'label' => 'Say', 'direct' => { 'op' => 'mail.read', 'account' => 'acme', 'id' => '1', 'text' => 'hi' } },
      { 'label' => 'Deep', 'direct' => { 'op' => 'mail.read', 'id' => { 'a' => 1 } } },
      { 'label' => 'Key', 'direct' => { 'op' => 'mail.read', 'bad-key' => '1' } },
      { 'label' => 'Long', 'direct' => { 'op' => 'mail.read', 'id' => 'x' * 161 } },
      { 'label' => 'Prompt', 'prompt' => 5 },
      { 'label' => 'Huge', 'prompt' => 'p' * (16 * 1024 + 1) },
      { 'label' => 'Empty', 'prompt' => '  ' }
    ]
    got = one_item(actions: [*bad, good, { 'label' => 'Draft', 'prompt' => 'q' * 5000, 'role' => 'nuke', 'style' => 'loud' }])

    assert_equal [good, { 'label' => 'Draft', 'prompt' => 'q' * 3800 }], got['actions']
    refute one_item(actions: 'Archive').key?('actions')
    assert_equal 8, one_item(actions: [good] * 10)['actions'].size
  end

  def test_a_reply_the_canvas_would_refuse_is_trimmed_or_dropped
    slack = one_item(reply: { 'sendPrompt' => 'Send: {text}', 'direct' => { 'op' => 'slack.reply', 'workspace' => 'acme', 'channel' => 'C1' } })
    assert_equal({ 'sendPrompt' => 'Send: {text}' }, slack['reply'])
    no_id = one_item(reply: { 'draftPrompt' => 'Draft.', 'direct' => { 'op' => 'mail.reply', 'account' => 'acme', 'id' => '4' } })
    assert_equal({ 'draftPrompt' => 'Draft.' }, no_id['reply'])
    typed = one_item(reply: { 'placeholder' => 9, 'draftPrompt' => ['x'], 'sendPrompt' => 'p' * 5000 })
    assert_equal({ 'sendPrompt' => 'p' * 3800 }, typed['reply'])
    refute one_item(reply: 'Reply').key?('reply')
    refute one_item(reply: { 'placeholder' => 3 }).key?('reply')
  end
end
