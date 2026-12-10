# frozen_string_literal: true

# Tests for bin/triage-deck. Run: ruby test/triage-deck_test.rb
#
# Fake `slk`, `ssh` and `teems` scripts on PATH print canned decks (synthetic data only), so no
# network and no real accounts are touched.

require 'minitest/autorun'
require 'json'
require 'open3'
require 'tmpdir'
require 'fileutils'

SCRIPT = File.expand_path('../bin/triage-deck', __dir__)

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
  def fake(name, out: '', code: 0, sleep_s: 0)
    path = File.join(@bin, name)
    File.write(path, <<~SH)
      #!/bin/sh
      echo "#{name} $*" >> #{@log}
      #{sleep_s.positive? ? "sleep #{sleep_s}" : ''}
      cat <<'JSON'
      #{out}
      JSON
      exit #{code}
    SH
    File.chmod(0o755, path)
  end

  # ssh runs its last argument (the remote command) through a fake zsh that runs fake teems.
  def fake_teems(chats:, mail:)
    fake('ssh-teems-chats', out: chats)
    fake('ssh-teems-mail', out: mail)
    File.write(File.join(@bin, 'ssh'), <<~SH)
      #!/bin/sh
      echo "ssh $*" >> #{@log}
      for last; do :; done
      case "$last" in
        *chats*) exec #{@bin}/ssh-teems-chats ;;
        *mail*) exec #{@bin}/ssh-teems-mail ;;
      esac
      exit 9
    SH
    File.chmod(0o755, File.join(@bin, 'ssh'))
  end

  def run_deck(*args)
    env = { 'PATH' => "#{@bin}:/usr/bin:/bin", 'HOME' => @dir }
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
    assert_equal %w[slack-2 teams-1 outlook-1 slack-1], got['items'].map { _1['id'] }
    assert_equal '2 Slack, 1 Teams, 1 Outlook', got['subtitle']
  end

  def test_teems_runs_over_ssh_on_gfew_with_the_workspace_and_read_only_flags
    fake('slk', out: deck)
    fake_teems(chats: deck, mail: deck)
    run_deck
    calls = File.read(@log)

    assert_match(/^slk unread --deck$/, calls)
    assert_match(/^ssh -o BatchMode=yes -o ClearAllForwardings=yes gfew zsh -lc .*teems.*chats.*--unread.*--deck.*--workspace.*VA/, calls)
    assert_match(/^ssh .*teems.*mail.*list.*--unread.*--deck/, calls)
    refute_match(/[\s\\](read|mark|archive|trash)\b/i, calls)
  end

  def test_a_failed_source_is_named_and_the_rest_still_post
    fake('slk', out: 'boom', code: 3)
    fake_teems(chats: deck(item('teams-1', 'teams', '2026-12-09T10:00:00Z')), mail: 'not json')
    got, err, status = run_deck

    assert status.success?
    assert_equal %w[teams-1], got['items'].map { _1['id'] }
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

    assert_equal %w[ok-2 ok-1], got['items'].map { _1['id'] }
    refute by_id['ok-1'].key?('workspace')
    refute by_id['ok-1'].key?('avatarData')
    refute by_id['ok-1'].key?('url')
    assert_equal 'acme', by_id['ok-2']['workspace']
    assert_equal AVATAR, by_id['ok-2']['avatarData']
  end

  def test_caps_at_the_limit_and_dedupes_ids
    items = (1..30).map { |n| item("s-#{n}", 'slack', "17960#{format('%05d', n)}.000100") }
    fake('slk', out: deck(*items, items.first))
    got, err, = run_deck('--no-teams', '--no-outlook')

    assert_equal 25, got['items'].size
    assert_equal 's-30', got['items'].first['id']
    assert_match(/5 older items left out/, err)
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
    assert_equal %w[s-1], JSON.parse(File.read(out_file))['items'].map { _1['id'] }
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

    assert_equal %w[teams-9], got['items'].map { _1['id'] }
    assert_match(/^teems chats --unread --deck --workspace Acme Corp$/, File.read(@log))
  end
end
