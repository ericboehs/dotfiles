# frozen_string_literal: true

# Tests for bin/gh-watch. Run: ruby test/gh-watch_test.rb
#
# The script runs as a subprocess against a TCPServer fake of the GitHub REST
# and GraphQL APIs (GHWATCH_TEST_API_BASE, loopback only), with a fake `gh` on
# PATH for the token and GHWATCH_TEST_NOW for the clock.

require 'minitest/autorun'
require 'json'
require 'open3'
require 'socket'
require 'tmpdir'
require 'fileutils'
require 'time'

SCRIPT = File.expand_path('../bin/gh-watch', __dir__)
load SCRIPT

NOW = Time.utc(2026, 11, 19, 12, 0, 0)
TOKEN = 'test-token-abc123' # what the fake `gh auth token` prints
FAKE_TOKEN = 'ghwatch-test-token' # what gh-watch sends to a test API base
SHA_A = 'a' * 40
SHA_B = 'b' * 40

def ago(seconds)
  (NOW - seconds).utc.iso8601
end

# A tiny HTTP/1.1 server: one request per connection, routed by a block.
class FakeGitHub
  Request = Struct.new(:http_method, :target, :headers, :body, keyword_init: true) do
    def path
      target.split('?').first
    end

    def json
      JSON.parse(body)
    end
  end

  attr_reader :requests, :port

  def initialize(&router)
    @router = router
    @requests = []
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @thread = Thread.new { loop { handle(@server.accept) } }
  end

  def base
    "http://127.0.0.1:#{@port}"
  end

  def stop
    @thread.kill
    @server.close
  end

  def graphql_requests
    @requests.select { |r| r.path == '/graphql' }
  end

  def main_queries
    graphql_requests.select { |r| r.json['query'].include?('closed: pullRequests') }
  end

  def detail_queries
    graphql_requests.select { |r| r.json['query'].include?('p0: pullRequest(') }
  end

  private

  def handle(sock)
    line = sock.gets or return
    method, target, = line.split
    headers = {}
    while (h = sock.gets) && h != "\r\n"
      k, v = h.split(':', 2)
      headers[k.strip.downcase] = v.strip
    end
    body = headers['content-length'] ? sock.read(headers['content-length'].to_i) : ''
    req = Request.new(http_method: method, target: target, headers: headers, body: body)
    @requests << req
    status, extra, payload = @router.call(req)
    payload = payload.is_a?(String) ? payload : JSON.generate(payload)
    head = ["HTTP/1.1 #{status} X", 'Content-Type: application/json', "Content-Length: #{payload.bytesize}",
            'Connection: close']
    (extra || {}).each { |k, v| head << "#{k}: #{v}" }
    sock.write("#{head.join("\r\n")}\r\n\r\n#{payload}")
  rescue StandardError => e
    warn "fake server: #{e.class}: #{e.message}"
  ensure
    sock&.close
  end
end

module Fixtures
  module_function

  def author(login, type = 'User')
    login && { '__typename' => type, 'login' => login }
  end

  def conn(nodes, more: false)
    { 'pageInfo' => { 'hasPreviousPage' => more, 'startCursor' => more ? 'CUR' : nil }, 'nodes' => nodes }
  end

  def pr(number:, author: 'alice', head: SHA_A, rollup: nil, created: ago(86_400), updated: ago(30),
         head_author: 'alice', committed: ago(86_400), comments: [], reviews: [], threads: [], base: 'main',
         author_type: 'User', comments_more: false)
    {
      'number' => number, 'title' => "PR #{number}\ttitle", 'createdAt' => created, 'updatedAt' => updated,
      'state' => 'OPEN', 'baseRefName' => base, 'headRefOid' => head, 'author' => author(author, author_type),
      'commits' => { 'nodes' => [{ 'commit' => {
        'oid' => head, 'committedDate' => committed,
        'author' => { 'user' => head_author && { 'login' => head_author } },
        'statusCheckRollup' => rollup && { 'state' => rollup }
      } }] },
      'reviews' => conn(reviews), 'comments' => conn(comments, more: comments_more), 'reviewThreads' => conn(threads)
    }
  end

  def comment(id, who, at, body = 'hello', type: 'User')
    { 'databaseId' => id.to_i, 'fullDatabaseId' => id.to_s, 'author' => author(who, type), 'createdAt' => at,
      'body' => body }
  end

  def review(id, who, state, at, body = '')
    { 'databaseId' => id.to_i, 'fullDatabaseId' => id.to_s, 'state' => state, 'author' => author(who),
      'submittedAt' => at, 'body' => body }
  end

  def thread(*comments)
    { 'id' => 'T_1', 'comments' => conn(comments) }
  end

  def inline(id, who, at, path, body, review: nil)
    comment(id, who, at, body).merge('path' => path, 'pullRequestReview' => review && { 'databaseId' => review })
  end

  def closed(number:, state:, closed_at:, by: 'bob', updated: closed_at)
    { 'number' => number, 'title' => "Closed #{number}", 'state' => state, 'closedAt' => closed_at,
      'mergedAt' => state == 'MERGED' ? closed_at : nil, 'updatedAt' => updated, 'baseRefName' => 'main',
      'author' => author('alice'), 'mergedBy' => state == 'MERGED' ? author(by) : nil,
      'timelineItems' => { 'nodes' => state == 'MERGED' ? [] : [{ 'actor' => author(by) }] } }
  end

  def graphql(open: [], closed: [])
    { 'data' => {
      'repository' => {
        'open' => { 'pageInfo' => { 'hasNextPage' => false, 'endCursor' => nil }, 'nodes' => open },
        'closed' => { 'pageInfo' => { 'hasNextPage' => false, 'endCursor' => nil }, 'nodes' => closed }
      },
      'rateLimit' => { 'cost' => 3, 'remaining' => 4997, 'limit' => 5000, 'resetAt' => ago(-3600) }
    } }
  end
end

class GhWatchTest < Minitest::Test
  include Fixtures

  def setup
    @tmp = Dir.mktmpdir('gh-watch-test')
    @state_dir = File.join(@tmp, 'state')
    FileUtils.mkdir_p(@state_dir)
    @bin = File.join(@tmp, 'bin')
    FileUtils.mkdir_p(@bin)
    @gh_log = File.join(@tmp, 'gh.log')
    File.write(File.join(@bin, 'gh'), <<~SH)
      #!/bin/sh
      echo "$* ent=${GH_ENTERPRISE_TOKEN:-}" >> #{@gh_log}
      if [ "$1 $2 $3" = "auth status --hostname" ]; then
        case "$4" in github.com|ghe.example.com) exit 0 ;; esac
      fi
      if [ "$1 $2 $3" = "auth token --hostname" ]; then
        if [ "$4" = "github.com" ]; then echo #{TOKEN}; exit 0; fi
        if [ "$4" = "ghe.example.com" ] && [ -n "${GH_ENTERPRISE_TOKEN:-}" ]; then echo "$GH_ENTERPRISE_TOKEN"; exit 0; fi
      fi
      echo "not logged in" >&2; exit 1
    SH
    File.chmod(0o755, File.join(@bin, 'gh'))
    @etag = 'W/"e1"'
    @gql = graphql
    @routes = {}
  end

  def teardown
    @server&.stop
    FileUtils.rm_rf(@tmp)
  end

  def server
    @server ||= FakeGitHub.new do |req|
      custom = @routes.find { |pattern, _| req.target.match?(pattern) || "#{req.http_method} #{req.path}" == pattern }
      if custom
        custom[1].call(req)
      elsif req.path == '/repos/acme/widgets/pulls'
        req.headers['if-none-match'] == @etag ? [304, {}, ''] : [200, { 'ETag' => @etag }, [{ 'number' => 1 }]]
      elsif req.path == '/repos/acme/widgets/issues' && req.target.match?(/per_page=1(&|\z)/)
        [200, { 'ETag' => 'W/"i1"' }, []]
      elsif req.path == '/graphql'
        [200, {}, req.json['query'].include?('p0: pullRequest(') ? details_for(req) : @gql]
      elsif req.path == '/user'
        [200, {}, { 'login' => 'octocat' }]
      else
        [404, {}, { 'message' => 'Not Found' }]
      end
    end
  end

  # The nested reviews/comments query, answered from the open PRs in @gql.
  def details_for(req)
    open = @gql.dig('data', 'repository', 'open', 'nodes')
    repo = {}
    req.json['variables'].each do |k, v|
      next unless (m = k.match(/\An(\d+)\z/))

      node = open.find { |p| p['number'] == v }
      repo["p#{m[1]}"] = node&.slice('number', 'state', 'baseRefName', 'author', 'reviews', 'comments', 'reviewThreads')
    end
    { 'data' => { 'repository' => repo, 'rateLimit' => { 'cost' => 1, 'remaining' => 4996 } } }
  end

  def write_state(state)
    File.write(File.join(@state_dir, 'state.json'), JSON.generate(state))
  end

  def base_state(extra = {})
    { 'version' => 1, 'host' => 'github.com', 'repo' => 'acme/widgets', 'since' => ago(300),
      'last_full' => ago(120), 'etag' => 'W/"old"', 'me' => 'octocat', 'prs' => {} }.merge(extra)
  end

  def run_watch(*args, env: {})
    full_env = {
      'PATH' => "#{@bin}:#{ENV.fetch('PATH')}", 'GHWATCH_TEST_API_BASE' => server.base, 'GHWATCH_TEST_NOW' => NOW.iso8601,
      'WATCHER_STATE_DIR' => @state_dir, 'WATCHER_REPO' => 'acme/widgets', 'WATCHER_HOST' => 'github.com',
      'WATCHER_ME' => 'octocat', 'WATCHER_CWD' => nil, 'GH_TOKEN' => nil, 'GITHUB_TOKEN' => nil,
      'GH_ENTERPRISE_TOKEN' => nil, 'GITHUB_ENTERPRISE_TOKEN' => nil, 'GHWATCH_TEST_TOKEN' => nil
    }.merge(env)
    args = ['--jsonl'] if args.empty?
    out, err, st = Open3.capture3(full_env, RbConfig.ruby, SCRIPT, *args)
    @err = err
    @status = st.exitstatus
    @out = out
    args.include?('--jsonl') ? out.lines.map { |l| JSON.parse(l) } : []
  end

  def next_state
    JSON.parse(File.read(File.join(@state_dir, 'state.json.next')))
  end

  def by_id(events)
    events.to_h { |e| [e['id'], e] }
  end

  # ---- first sight, change check, refresh ------------------------------

  def test_first_sight_records_heads_and_emits_nothing_old
    @gql = graphql(open: [pr(number: 5, rollup: 'FAILURE', author: 'octocat'),
                          pr(number: 6, created: ago(600), author: 'bob')])
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal(['gh:opened:6'], events.map { |e| e['id'] })
    assert_equal 'info', events.first['kind']
    st = next_state
    assert_equal SHA_A, st['prs']['5']['head']
    assert_equal 'failure', st['prs']['5']['ci']
    assert_equal NOW.iso8601, st['since']
    assert_equal 'octocat', st['me']
    assert_equal "Bearer #{FAKE_TOKEN}", server.requests.first.headers['authorization']
  end

  def test_304_skips_graphql_and_holds_since
    write_state(base_state('etag' => @etag))
    assert_empty run_watch
    assert_equal 0, @status, @err
    assert_empty server.graphql_requests
    assert_equal ago(300), next_state['since'], 'no query read anything'
    assert_equal ago(120), next_state['last_full']
  end

  def test_200_runs_graphql
    write_state(base_state)
    run_watch
    assert_equal 1, server.graphql_requests.size
    assert_equal @etag, next_state['etag']
    assert_equal NOW.iso8601, next_state['since']
    assert_equal ago(120), next_state['last_full'], 'last_full marks the five-minute refresh only'
  end

  def test_pending_ci_bypasses_304
    write_state(base_state('etag' => @etag,
                           'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'pending', 'head_at' => ago(200) } }))
    @gql = graphql(open: [pr(number: 5, rollup: 'SUCCESS')])
    events = run_watch
    assert_equal 1, server.main_queries.size
    assert_equal(["gh:ci:5:#{SHA_A[0, 12]}:success"], events.map { |e| e['id'] })
  end

  def test_five_minute_full_refresh
    write_state(base_state('etag' => @etag, 'last_full' => ago(301)))
    run_watch
    assert_equal 1, server.graphql_requests.size
  end

  def test_null_rollup_on_young_head_is_pending
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none', 'head_at' => ago(9000) } }))
    @gql = graphql(open: [pr(number: 5, head: SHA_B, head_author: 'alice')])
    run_watch
    assert_equal 'pending', next_state['prs']['5']['ci']
    @gql = graphql(open: [pr(number: 7, committed: ago(3600))])
    write_state(base_state)
    run_watch
    assert_equal 'none', next_state['prs']['7']['ci']
  end

  def test_host_or_repo_change_starts_over
    write_state(base_state('repo' => 'acme/other', 'etag' => @etag,
                           'prs' => { '5' => { 'head' => SHA_B, 'ci' => 'success' } }))
    @gql = graphql(open: [pr(number: 5)])
    assert_empty run_watch # first sight again: no PUSH for the changed head
    assert_equal 1, server.main_queries.size
    assert_equal 'acme/widgets', next_state['repo']
  end

  # ---- verbs and act rules ---------------------------------------------

  def test_push_ci_and_own_push
    prs = { '5' => { 'head' => SHA_A, 'ci' => 'pending', 'head_at' => ago(900) },
            '6' => { 'head' => SHA_A, 'ci' => 'none', 'head_at' => ago(900) },
            '7' => { 'head' => SHA_A, 'ci' => 'none', 'head_at' => ago(900) } }
    write_state(base_state('prs' => prs))
    @gql = graphql(open: [
                     pr(number: 5, author: 'octocat', rollup: 'ERROR'),
                     pr(number: 6, head: SHA_B, head_author: 'octocat', rollup: 'SUCCESS'),
                     pr(number: 7, head: SHA_B, head_author: nil, rollup: 'PENDING')
                   ])
    ev = by_id(run_watch)
    sha = SHA_B[0, 12]
    ci5 = ev.fetch("gh:ci:5:#{SHA_A[0, 12]}:failure")
    assert_equal %w[act CI failure octocat], ci5.values_at('kind', 'verb', 'state', 'actor'),
                 'CI on my PR wakes me even though I am its actor'
    assert_equal 'https://github.com/acme/widgets/pull/5/checks', ci5['url']
    refute ev.key?("gh:push:6:#{sha}"), 'own push is skipped'
    assert_equal 'info', ev.fetch("gh:ci:6:#{sha}:success")['kind']
    push7 = ev.fetch("gh:push:7:#{sha}")
    assert_equal %w[unknown PUSH info], push7.values_at('actor', 'verb', 'kind')
    assert_equal "https://github.com/acme/widgets/commit/#{SHA_B}", push7['url']
    assert_equal 'PR 7 title', push7['title']
    refute ev.keys.any? { |k| k.start_with?('gh:ci:7') }, 'pending CI is suppressed'
    assert_equal 'pending', next_state['prs']['7']['ci']
  end

  def test_ci_unchanged_is_quiet
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'failure', 'head_at' => ago(900) } }))
    @gql = graphql(open: [pr(number: 5, rollup: 'FAILURE', author: 'octocat')])
    assert_empty run_watch
  end

  def test_reviews_and_comments
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } }))
    mine = pr(number: 5, author: 'octocat',
              reviews: [review(101, 'alice', 'CHANGES_REQUESTED', ago(60), 'please fix'),
                        review(102, 'bob', 'COMMENTED', ago(50)),
                        review(103, 'carol', 'APPROVED', ago(40), 'lgtm'),
                        review(104, 'octocat', 'COMMENTED', ago(40)),
                        review(105, 'dave', 'PENDING', ago(40)),
                        review(99, 'erin', 'APPROVED', ago(4000))],
              comments: [comment(201, 'alice', ago(30), "multi\n\nline   body"),
                         comment(202, 'bob', ago(20), nil),
                         comment(203, 'dependabot', ago(20), 'bump', type: 'Bot'),
                         comment(204, nil, ago(20), 'ghost')],
              threads: [thread(inline(301, 'alice', ago(10), 'lib/a.rb', "nit:\tspace"),
                               inline(302, 'bob', ago(9), 'lib/b.rb', ''))])
    theirs = pr(number: 6, author: 'bob',
                reviews: [review(111, 'alice', 'CHANGES_REQUESTED', ago(60)), review(112, 'alice', 'COMMENTED', ago(55))],
                comments: [comment(211, 'alice', ago(30))])
    @gql = graphql(open: [mine, theirs])
    ev = by_id(run_watch)
    assert_equal 0, @status, @err

    assert_equal %w[act REVIEW CHANGES_REQUESTED alice please\ fix], ev['gh:review:101'].values_at('kind', 'verb', 'state', 'actor', 'untrusted')
    assert_equal 'https://github.com/acme/widgets/pull/5#pullrequestreview-101', ev['gh:review:101']['url']
    assert_equal 'act', ev['gh:review:102']['kind']
    refute ev['gh:review:102'].key?('untrusted'), 'empty body omits untrusted'
    assert_equal 'info', ev['gh:review:103']['kind']
    assert_equal 'info', ev['gh:review:104']['kind'], 'my own review'
    refute ev.key?('gh:review:105'), 'PENDING reviews are skipped'
    refute ev.key?('gh:review:99'), 'older than since - overlap'

    c = ev['gh:comment:201']
    assert_equal %w[act COMMENT conversation multi\ line\ body], c.values_at('kind', 'verb', 'state', 'untrusted')
    assert_equal 'https://github.com/acme/widgets/pull/5#issuecomment-201', c['url']
    refute ev['gh:comment:202'].key?('untrusted'), 'null body omits untrusted'
    assert_equal %w[dependabot[bot] info], ev['gh:comment:203'].values_at('actor', 'kind')
    assert_equal %w[unknown info], ev['gh:comment:204'].values_at('actor', 'kind')

    i = ev['gh:inline:301']
    assert_equal ['act', 'inline', 'lib/a.rb: nit: space'], i.values_at('kind', 'state', 'untrusted')
    assert_equal 'https://github.com/acme/widgets/pull/5#discussion_r301', i['url']
    refute ev['gh:inline:302'].key?('untrusted')

    assert_equal 'act', ev['gh:review:111']['kind'], 'changes requested on any PR'
    assert_equal 'info', ev['gh:review:112']['kind'], 'COMMENTED on a PR that is not mine'
    assert_equal 'info', ev['gh:comment:211']['kind']
  end

  def test_act_on_none_and_no_wake_override
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, author: 'octocat',
                             reviews: [review(101, 'alice', 'CHANGES_REQUESTED', ago(60))],
                             comments: [comment(203, 'dependabot', ago(20), 'bump', type: 'Bot')])])
    assert_equal(%w[info info], run_watch('--jsonl', '--act-on', 'none').map { |e| e['kind'] })
    ev = by_id(run_watch('--jsonl', '--no-wake-actors', 'alice'))
    assert_equal 0, @status, @err
    assert_equal 'info', ev['gh:review:101']['kind']
    assert_equal 'act', ev['gh:comment:203']['kind'], 'dependabot wakes once removed from the list'
  end

  def test_team_pr_from_wake_authors_and_wake_team
    write_state(base_state)
    @gql = graphql(open: [pr(number: 8, author: 'alice', created: ago(100)),
                          pr(number: 9, author: 'zed', created: ago(100)),
                          pr(number: 10, author: 'dependabot', author_type: 'Bot', created: ago(100))])
    ev = by_id(run_watch('--jsonl', '--wake-authors', 'Alice'))
    assert_equal(%w[act info info], %w[8 9 10].map { |n| ev["gh:opened:#{n}"]['kind'] })
    assert_equal 'dependabot[bot]', ev['gh:opened:10']['actor']

    @routes['GET /orgs/acme/teams/core/members'] = ->(_) { [200, {}, [{ 'login' => 'zed' }]] }
    write_state(base_state)
    ev = by_id(run_watch('--jsonl', '--wake-team', 'acme/core'))
    assert_equal 'act', ev['gh:opened:9']['kind']
    team = next_state['team']
    assert_equal ['zed'], team['members']
    # Cached for 24 h: no second members call.
    write_state(base_state('team' => team))
    before = server.requests.count { |r| r.path.start_with?('/orgs/') }
    run_watch('--jsonl', '--wake-team', 'acme/core')
    assert_equal(before, server.requests.count { |r| r.path.start_with?('/orgs/') })
  end

  def test_merged_and_closed
    write_state(base_state)
    @gql = graphql(closed: [closed(number: 3, state: 'MERGED', closed_at: '2026-11-19T11:58:07Z'),
                            closed(number: 4, state: 'CLOSED', closed_at: '2026-11-19T11:57:00Z', by: 'carol'),
                            closed(number: 2, state: 'CLOSED', closed_at: ago(7200))])
    ev = by_id(run_watch)
    m = ev.fetch('gh:merged:3:20261119115807')
    assert_equal %w[MERGED merged bob], m.values_at('verb', 'state', 'actor')
    c = ev.fetch('gh:closed:4:20261119115700')
    assert_equal %w[CLOSED closed carol], c.values_at('verb', 'state', 'actor')
    assert_equal 2, ev.size
  end

  def test_paging_back_a_truncated_connection
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, comments: [comment(202, 'bob', ago(20))], comments_more: true)])
    # Record the `before` sent, assert after run_watch returns: an assertion
    # failure inside the lambda is a Minitest::Assertion, not a StandardError,
    # which kills the fake server's thread instead of failing normally.
    before_seen = nil
    @routes[%r{\A/graphql}] = lambda do |req|
      if req.json['query'].include?('pullRequest(number: $number)')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => { 'comments' => conn([comment(201, 'alice', ago(40))]) } },
                                'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif req.json['query'].include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal(%w[gh:comment:201 gh:comment:202], events.map { |e| e['id'] })
    assert_equal 'CUR', before_seen
  end

  def test_event_cap_holds_since_at_first_unemitted
    write_state(base_state)
    @gql = graphql(open: (1..205).map { |n| pr(number: n, created: ago(250 - n)) })
    events = run_watch
    assert_equal 200, events.size
    assert_equal 'gh:opened:200', events.last['id']
    assert_equal ago(250 - 201), next_state['since']
  end

  def test_base_branch_filter
    write_state(base_state)
    @gql = graphql(open: [pr(number: 8, created: ago(10), base: 'main'), pr(number: 9, created: ago(10), base: 'dev')])
    assert_equal(['gh:opened:9'], run_watch('--jsonl', '--base', 'dev').map { |e| e['id'] })
  end

  def test_dropped_backlog_events_restore_their_segment_instead_of_being_lost
    # Three PRs each have a comments backlog segment that finishes draining
    # in exactly one page this poll (100 nodes, reaches target, hasPreviousPage
    # false) -- 300 backlog nodes total, well past MAX_EVENTS. Sorted oldest
    # first, PR 7's group (the newest of the three) is the one the cap drops.
    # drain_backlog already finished and deleted its segment before this cap
    # ever ran -- it must come back, not stay lost, and `since` must not
    # rewind to its old timestamp either.
    write_state(base_state(
                  'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '6' => { 'head' => SHA_A, 'ci' => 'none' },
                             '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                  'resume' => {
                    '5:comments' => [{ 'cursor' => 'C5', 'target' => ago(100_000) }],
                    '6:comments' => [{ 'cursor' => 'C6', 'target' => ago(80_000) }],
                    '7:comments' => [{ 'cursor' => 'C7', 'target' => ago(60_000) }]
                  }, 'backlog' => true
                ))
    @gql = graphql(open: [pr(number: 5), pr(number: 6), pr(number: 7)])
    chunks = {
      5 => (1..100).map { |i| comment(50_000 + i, 'bob', ago(100_000 - i)) },
      6 => (1..100).map { |i| comment(60_000 + i, 'bob', ago(80_000 - i)) },
      7 => (1..100).map { |i| comment(70_000 + i, 'bob', ago(60_000 - i)) }
    }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        n = req.json['variables']['number']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => chunks.fetch(n) }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 200, events.size, 'the cap still applies'
    dropped_ids = chunks[7].map { |c| "gh:comment:#{c['fullDatabaseId']}" }
    assert_empty(events.map { |e| e['id'] } & dropped_ids, 'PR 7 group (the newest backlog group) is the one dropped')
    assert_equal 'C7', next_state.dig('resume', '7:comments', 0, 'cursor'),
                 'the dropped segment is restored to its pre-poll cursor instead of staying lost'
    assert_equal ago(60_000), next_state.dig('resume', '7:comments', 0, 'target')
    refute next_state.dig('resume', '5:comments'), 'segment 5 fully drained and none of its events were dropped'
    refute next_state.dig('resume', '6:comments'), 'segment 6 fully drained and none of its events were dropped'
    since = GhWatch.parse_time(next_state['since'])
    refute since <= GhWatch.parse_time(ago(60_000)), "`since` must not rewind to a dropped backlog event's old timestamp"
  end

  def test_a_same_poll_truncation_on_a_dropped_backlog_segment_survives_the_restore
    # PR 7's pre-existing backlog segment finishes draining this poll (same
    # shape as above, one page, hasPreviousPage false) *and* its live
    # (non-backlog) top-of-connection page truncates this same poll, pushing
    # a brand new segment onto the very same '7:comments' key (see
    # truncated!). Two older PRs' backlog groups fill MAX_EVENTS so PR 7's
    # backlog group -- now fully drained and removed from @resume -- is the
    # one the cap drops, forcing finalize to restore it. A naive restore that
    # overwrites the whole segment list with the pre-poll snapshot would wipe
    # out the brand new segment truncated! just pushed, losing that gap for
    # good instead of draining it on a later poll.
    write_state(base_state(
                  'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '6' => { 'head' => SHA_A, 'ci' => 'none' },
                             '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                  'resume' => {
                    '5:comments' => [{ 'cursor' => 'C5', 'target' => ago(100_000) }],
                    '6:comments' => [{ 'cursor' => 'C6', 'target' => ago(80_000) }],
                    '7:comments' => [{ 'cursor' => 'C7', 'target' => ago(60_000) }]
                  }, 'backlog' => true
                ))
    fresh_top = (1..100).map { |i| comment(75_000 + i, 'carol', ago(300 - i)) } # PR 7's live, same-poll truncation
    @gql = graphql(open: [pr(number: 5), pr(number: 6), pr(number: 7, comments: fresh_top, comments_more: true)])
    chunks = {
      5 => (1..100).map { |i| comment(50_000 + i, 'bob', ago(100_000 - i)) },
      6 => (1..100).map { |i| comment(60_000 + i, 'bob', ago(80_000 - i)) },
      7 => (1..100).map { |i| comment(70_000 + i, 'bob', ago(60_000 - i)) }
    }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        n = req.json['variables']['number']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => chunks.fetch(n) }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 200, events.size, 'the cap still applies'
    dropped_backlog_ids = chunks[7].map { |c| "gh:comment:#{c['fullDatabaseId']}" }
    assert_empty(events.map { |e| e['id'] } & dropped_backlog_ids, 'PR 7 backlog group is dropped by the cap')
    segments = next_state.dig('resume', '7:comments')
    assert_equal 2, segments.size, "the restored old segment and this poll's new gap must both survive"
    assert_equal 'C7', segments[0]['cursor'], 'segment 0 is restored to its pre-poll cursor, not left completed'
    assert_equal ago(60_000), segments[0]['target']
    assert_equal 'CUR', segments[1]['cursor'], "segment 1 is the fresh-top gap truncated! pushed this same poll"
  end

  def test_a_dropped_backlog_restore_that_exceeds_the_cap_warns_and_marks_capped
    # Same shape as the test above, but PR 7's '7:comments' key already has
    # RESUME_SEGMENT_CAP segments pending before this poll (C7 plus filler).
    # finalize's restore used to silently re-grow the list past the cap with
    # `.first(RESUME_SEGMENT_CAP)` and no warning, unlike truncated!'s own
    # over-cap branch -- a connection that stays badly behind could grow its
    # resume list (and the state file) without bound every time the event
    # cap dropped its backlog group.
    filler = (1...GhWatch::RESUME_SEGMENT_CAP).map { |i| { 'cursor' => "C7F#{i}", 'target' => ago(55_000 + i) } }
    write_state(base_state(
                  'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '6' => { 'head' => SHA_A, 'ci' => 'none' },
                             '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                  'resume' => {
                    '5:comments' => [{ 'cursor' => 'C5', 'target' => ago(100_000) }],
                    '6:comments' => [{ 'cursor' => 'C6', 'target' => ago(80_000) }],
                    '7:comments' => [{ 'cursor' => 'C7', 'target' => ago(60_000) }] + filler
                  }, 'backlog' => true
                ))
    fresh_top = (1..100).map { |i| comment(75_000 + i, 'carol', ago(300 - i)) } # PR 7's live, same-poll truncation
    @gql = graphql(open: [pr(number: 5), pr(number: 6), pr(number: 7, comments: fresh_top, comments_more: true)])
    chunks = {
      5 => (1..100).map { |i| comment(50_000 + i, 'bob', ago(100_000 - i)) },
      6 => (1..100).map { |i| comment(60_000 + i, 'bob', ago(80_000 - i)) },
      7 => (1..100).map { |i| comment(70_000 + i, 'bob', ago(60_000 - i)) }
    }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        n = req.json['variables']['number']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => chunks.fetch(n) }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 200, events.size, 'the cap still applies'
    segments = next_state.dig('resume', '7:comments')
    assert_equal GhWatch::RESUME_SEGMENT_CAP, segments.size,
                 "the restored pre-poll snapshot plus this poll's new gap is capped, not left to grow past it"
    assert_equal 'C7', segments[0]['cursor'], 'segment 0 is restored to its pre-poll cursor, not left completed'
    assert segments.last['capped'], 'the segment the cap dropped is marked, same as truncated!\'s own over-cap branch'
    assert_match(/more than #{GhWatch::RESUME_SEGMENT_CAP} pending resume gaps/, @err)
  end

  def test_dropped_backlog_restore_keeps_every_pre_poll_segment_not_just_the_first
    # PR 7's resume key already has TWO pending segments before this poll
    # starts (a still-pending gap, C7B, behind the one being drained, C7).
    # drain_backlog only drains segments.first (C7) this poll and shifts it
    # off, leaving C7B as the sole entry in @resume. When the event cap then
    # drops PR 7's whole group, the restore must bring back BOTH pre-poll
    # segments -- a restore that only looks at snapshot.first would silently
    # lose the still-pending C7B gap for good.
    write_state(base_state(
                  'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '6' => { 'head' => SHA_A, 'ci' => 'none' },
                             '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                  'resume' => {
                    '5:comments' => [{ 'cursor' => 'C5', 'target' => ago(100_000) }],
                    '6:comments' => [{ 'cursor' => 'C6', 'target' => ago(80_000) }],
                    '7:comments' => [{ 'cursor' => 'C7', 'target' => ago(60_000) },
                                      { 'cursor' => 'C7B', 'target' => ago(50_000) }]
                  }, 'backlog' => true
                ))
    @gql = graphql(open: [pr(number: 5), pr(number: 6), pr(number: 7)])
    chunks = {
      5 => (1..100).map { |i| comment(50_000 + i, 'bob', ago(100_000 - i)) },
      6 => (1..100).map { |i| comment(60_000 + i, 'bob', ago(80_000 - i)) },
      7 => (1..100).map { |i| comment(70_000 + i, 'bob', ago(60_000 - i)) }
    }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        n = req.json['variables']['number']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => chunks.fetch(n) }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 200, events.size, 'the cap still applies'
    dropped_ids = chunks[7].map { |c| "gh:comment:#{c['fullDatabaseId']}" }
    assert_empty(events.map { |e| e['id'] } & dropped_ids, 'PR 7 group (the newest backlog group) is the one dropped')
    segments = next_state.dig('resume', '7:comments')
    assert_equal 2, segments.size, 'both pre-poll segments survive the restore, not just the first'
    assert_equal 'C7', segments[0]['cursor'], 'segment 0 is restored to its pre-poll cursor'
    assert_equal ago(60_000), segments[0]['target']
    assert_equal 'C7B', segments[1]['cursor'], 'segment 1 (the still-pending gap behind it) is not lost'
    assert_equal ago(50_000), segments[1]['target']
  end

  # ---- issues -----------------------------------------------------------

  def test_issue_opened_vs_old_issue_new_comment
    write_state(base_state('etag' => @etag))
    @routes[/issues\?state=all&sort=updated&direction=asc/] = lambda do |_|
      [200, {}, [
        { 'number' => 40, 'title' => 'New bug', 'created_at' => ago(60), 'state' => 'open', 'user' => { 'login' => 'alice' } },
        { 'number' => 41, 'title' => 'Old bug', 'created_at' => ago(90_000), 'state' => 'open', 'user' => { 'login' => 'bob' } },
        { 'number' => 42, 'title' => 'A PR', 'created_at' => ago(60), 'state' => 'open', 'pull_request' => {},
          'user' => { 'login' => 'bob' } },
        { 'number' => 43, 'title' => 'Done', 'created_at' => ago(90_000), 'state' => 'closed', 'closed_at' => '2026-11-19T11:59:00Z',
          'user' => { 'login' => 'bob' } }
      ]]
    end
    @routes[%r{issues/comments\?}] = lambda do |_|
      [200, {}, [{ 'id' => 501, 'created_at' => ago(30), 'body' => 'still broken', 'user' => { 'login' => 'erin' },
                   'html_url' => 'https://github.com/acme/widgets/issues/41#issuecomment-501' },
                 { 'id' => 502, 'created_at' => ago(9000), 'body' => 'edited old', 'user' => { 'login' => 'erin' },
                   'html_url' => 'https://github.com/acme/widgets/issues/41#issuecomment-502' }]]
    end
    ev = by_id(run_watch('--jsonl', '--issues', 'on'))
    assert_equal %w[gh:closed:43:20261119115900 gh:comment:501 gh:opened:40], ev.keys.sort
    assert_equal %w[issue:40 OPENED open], ev['gh:opened:40'].values_at('subject', 'verb', 'state')
    assert_equal 'https://github.com/acme/widgets/issues/40', ev['gh:opened:40']['url']
    assert_equal %w[issue:41 conversation still\ broken], ev['gh:comment:501'].values_at('subject', 'state', 'untrusted')
    assert_equal 'unknown', ev['gh:closed:43:20261119115900']['actor'], 'issue lists have no closed_by'
    assert_equal 'W/"i1"', next_state['issues_etag']
    assert_empty server.graphql_requests, 'PR etag 304 and nothing pending'
  end

  # ---- errors -------------------------------------------------------------

  def test_graphql_http_error_exits_2_without_next
    write_state(base_state)
    @routes['POST /graphql'] = ->(_) { [502, {}, { 'message' => 'Bad Gateway' }] }
    assert_empty run_watch
    assert_equal 2, @status
    assert_equal "gh-watch: POST /graphql -> 502 Bad Gateway\n", @err
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
    assert_empty Dir.children(@state_dir) - ['state.json']
  end

  def test_graphql_no_data_response_fails_the_poll_as_temporary
    # HTTP 200 with neither an `errors` array nor a `data` object is not a
    # GraphQL `errors` response at all (a malformed/unexpected reply, not
    # proof any node is really gone).
    write_state(base_state)
    @routes['POST /graphql'] = ->(_) { [200, {}, { 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } }] }
    assert_empty run_watch
    assert_equal 2, @status
    assert_equal "gh-watch: POST /graphql -> 200 graphql: no data\n", @err
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_graphql_malformed_errors_array_fails_the_poll_instead_of_a_silent_success
    # `errors` holding only a non-Hash entry (here a bare string) alongside a
    # `data` Hash used to read as a silent success: `Array(json['errors']).
    # grep(Hash)` filters the string out, leaving `errs` empty, so neither
    # the errors branch nor the no-data check raises, and a null node inside
    # the partial `data` would read as "gone" to a caller. GitHub flagging
    # the response as an error at all must fail the poll, same as any other
    # permanent/temporary GraphQL error -- not be silently treated as data.
    write_state(base_state)
    @routes['POST /graphql'] = lambda do |_req|
      [200, {}, graphql.merge('errors' => ['something went wrong'])]
    end
    assert_empty run_watch
    assert_equal 2, @status
    assert_equal "gh-watch: POST /graphql -> 200 graphql: malformed errors\n", @err
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_graphql_no_data_response_for_a_resume_only_batch_fails_the_poll_instead_of_dropping_the_entry
    # Decision: a 'no data' response is a plain ApiError, not a GraphqlError,
    # so it is never eligible for any of the `e.is_a?(GraphqlError) &&
    # e.permanent?` permanent-drop paths in fetch_resume_details/
    # drain_backlog and always propagates -- the poll fails and the next one
    # retries, the same as a transport error or a RATE_LIMITED response,
    # instead of PR 5's resume entry being silently dropped as if its data
    # were confirmed missing. (Unlike the top-level-query case above, this
    # path actually branches on GraphqlError#permanent?, so it is the one
    # that actually exercises the decision.)
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 2, @status, 'a malformed no-data response must fail the poll instead of dropping the resume entry'
    refute_match(/resume PR detail fetch failed/, @err)
    refute File.exist?(File.join(@state_dir, 'state.json.next')), 'no state is written on a failed poll'
  end

  def test_rest_403_and_graphql_errors
    @routes['GET /repos/acme/widgets/pulls'] = ->(_) { [403, {}, { 'message' => 'API rate limit exceeded' }] }
    run_watch
    assert_equal 2, @status
    assert_equal "gh-watch: GET /repos/acme/widgets/pulls -> 403 API rate limit exceeded\n", @err
    refute_includes @err, TOKEN

    @routes.clear
    @routes['POST /graphql'] = ->(_) { [200, {}, { 'errors' => [{ 'message' => 'Something broke' }] }] }
    run_watch
    assert_equal 2, @status
    assert_match %r{\Agh-watch: POST /graphql -> 200 graphql: Something broke\n\z}, @err
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_dry_run_writes_nothing_and_exits_0
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    assert_equal 1, run_watch(env: { 'WATCHER_DRY_RUN' => '1' }).size
    assert_equal 0, @status
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_argument_errors
    run_watch('--jsonl', '--repo', 'acme/widgets', '--repo', 'acme/other')
    assert_equal [2, "gh-watch: --jsonl watches exactly one repo\n"], [@status, @err]
    run_watch('--jsonl', '--url-host', 'example.com')
    assert_equal 2, @status
    run_watch('--jsonl', '--repo', 'acme/../x;rm')
    assert_equal 2, @status
    run_watch(env: { 'WATCHER_STATE_DIR' => nil })
    assert_equal [2, "gh-watch: WATCHER_STATE_DIR is required with --jsonl\n"], [@status, @err]
    token_for('example.com')
    assert_match(/no gh auth for example\.com/, @err)
  end

  def test_dot_names_are_rejected
    ['../..', 'acme/..', './widgets', 'acme/...'].each do |repo|
      run_watch('--jsonl', '--repo', repo)
      assert_equal 2, @status, repo
      assert_match(/bad repo/, @err, repo)
    end
    run_watch('--once', '--text', '--state-dir', @state_dir, '--repo', 'acme/widgets', '--repo', '../..')
    assert_equal 2, @status
    assert_empty server.requests, 'refused before any directory or request'
    assert_nil GhWatch.parse_remote('git@github.com:../widgets.git')
    assert_nil GhWatch.parse_remote('https://github.com/acme/..')
    assert_equal ['github.com', 'acme', 'w.x'], GhWatch.parse_remote('git@github.com:acme/w.x.git')
    run_watch('--jsonl', '--wake-team', 'acme/..')
    assert_equal [2, "gh-watch: --wake-team must be ORG/SLUG\n"], [@status, @err]
  end

  def test_text_mode_once
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    run_watch('--once', '--text', '--repo', 'acme/widgets')
    assert_equal 0, @status, @err
    assert_includes @out, '[info] OPENED pr:6 open by alice "PR 6 title"'
    assert_includes @out, 'rateLimit cost 4' # heads 3 + details 1
  end

  # ---- repo resolution ----------------------------------------------------

  def test_parse_remote_forms
    want = ['github.com', 'acme', 'widgets']
    assert_equal want, GhWatch.parse_remote('https://github.com/acme/widgets.git')
    assert_equal want, GhWatch.parse_remote('https://github.com/acme/widgets')
    assert_equal want, GhWatch.parse_remote('git@github.com:acme/widgets.git')
    assert_equal want, GhWatch.parse_remote('ssh://git@github.com/acme/widgets.git')
    assert_equal ['example.ghe.com', 'acme', 'widgets.js'], GhWatch.parse_remote('git@example.ghe.com:acme/widgets.js')
    assert_nil GhWatch.parse_remote('/local/path/repo')
    assert_nil GhWatch.parse_remote('https://github.com/acme/widgets/extra')
  end

  def test_api_bases
    assert_equal 'https://api.github.com', GhWatch.api_bases('github.com')[:rest]
    assert_equal({ rest: 'https://example.ghe.com/api/v3', graphql: 'https://example.ghe.com/api/graphql' },
                 GhWatch.api_bases('example.ghe.com'))
  end

  def git_repo(remote_url, remote_name = 'origin')
    dir = File.join(@tmp, "repo-#{remote_name}")
    system('git', 'init', '-q', dir, exception: true)
    system('git', '-C', dir, 'remote', 'add', remote_name, remote_url, exception: true)
    dir
  end

  def test_resolution_from_ssh_and_https_remotes
    @gql = graphql
    [['git@github.com:acme/widgets.git', 'origin'], ['https://github.com/acme/widgets.git', 'upstream']].each do |url, name|
      dir = git_repo(url, name)
      run_watch('--once', '--text', '--state-dir', @state_dir,
                env: { 'WATCHER_REPO' => nil, 'WATCHER_HOST' => nil, 'WATCHER_CWD' => dir })
      assert_equal 0, @status, @err
      st = JSON.parse(File.read(File.join(@state_dir, 'state.json')))
      assert_equal 'acme/widgets', st['repo']
      assert_equal 'github.com', st['host']
    end
  end

  def test_not_a_git_repo
    run_watch('--once', '--text', env: { 'WATCHER_REPO' => nil, 'WATCHER_CWD' => @tmp })
    assert_equal 2, @status
    assert_match(/not a git repo/, @err)
  end

  def test_jsonl_with_cwd_but_no_repo_refuses_the_remote
    dir = git_repo('git@github.com:acme/widgets.git')
    run_watch(env: { 'WATCHER_REPO' => nil, 'WATCHER_HOST' => nil, 'WATCHER_CWD' => dir })
    assert_equal [2, "gh-watch: WATCHER_CWD is set without WATCHER_REPO; pass --repo OWNER/NAME\n"], [@status, @err]
    assert_empty server.requests
  end

  # ---- token safety ---------------------------------------------------------

  def test_http_refuses_unknown_host_and_plain_http
    http = GhWatch::Http.new(token: 't', auth_hosts: ['api.github.com'])
    e = assert_raises(GhWatch::ApiError) { http.request('GET', 'https://evil.example.com/x') }
    assert_match(/refusing to send auth/, e.message)
    e = assert_raises(GhWatch::ApiError) { http.request('GET', 'http://api.github.com/x') }
    assert_match(/non-https/, e.message)
  end

  def test_redirect_is_not_followed
    @routes['GET /repos/acme/widgets/pulls'] = ->(_) { [302, { 'Location' => 'https://evil.example.com/' }, ''] }
    run_watch
    assert_equal 2, @status
    assert_equal 1, server.requests.size
  end

  # GhWatch.token_for in a subprocess with the fake gh on PATH and only the
  # token variables given (the test API base path never calls it).
  def token_for(host, from_remote: false, env: {})
    full_env = { 'PATH' => "#{@bin}:#{ENV.fetch('PATH')}", 'GH_TOKEN' => nil, 'GITHUB_TOKEN' => nil,
                 'GH_ENTERPRISE_TOKEN' => nil, 'GITHUB_ENTERPRISE_TOKEN' => nil }.merge(env)
    code = 'load ARGV[0]; begin; print GhWatch.token_for(ARGV[1], from_remote: ARGV[2] == "1"); ' \
           'rescue GhWatch::Failure => e; warn e.message; exit 2; end'
    out, @err, st = Open3.capture3(full_env, RbConfig.ruby, '-e', code, SCRIPT, host, from_remote ? '1' : '0')
    @status = st.exitstatus
    out
  end

  def gh_log_lines
    File.exist?(@gh_log) ? File.readlines(@gh_log, chomp: true) : []
  end

  def test_remote_host_needs_gh_auth_status_and_gets_no_env_token
    env = { 'GH_ENTERPRISE_TOKEN' => 'env-secret' }
    token_for('evil.example.com', from_remote: true, env: env)
    assert_equal [2, "remote host evil.example.com is not logged in to gh; pass --host and --repo\n"], [@status, @err]
    assert_equal ['auth status --hostname evil.example.com ent='], gh_log_lines

    # A logged-in remote host still never sees the env token.
    File.write(@gh_log, '')
    token_for('ghe.example.com', from_remote: true, env: env)
    assert_equal 2, @status
    assert_match(/no gh auth for ghe\.example\.com/, @err)
    assert(gh_log_lines.all? { |l| l.end_with?('ent=') })

    # A host the user configured keeps its enterprise token.
    File.write(@gh_log, '')
    assert_equal 'env-secret', token_for('ghe.example.com', env: env)
    assert_equal ['auth token --hostname ghe.example.com ent=env-secret'], gh_log_lines
  end

  def test_test_api_base_never_gets_the_gh_token
    write_state(base_state)
    run_watch
    assert_equal 0, @status, @err
    refute File.exist?(@gh_log), 'gh is never asked for a token'
    assert_equal(["Bearer #{FAKE_TOKEN}"], server.requests.map { |r| r.headers['authorization'] }.uniq)

    write_state(base_state)
    run_watch(env: { 'GHWATCH_TEST_TOKEN' => 'chosen-by-test' })
    assert_equal 0, @status, @err
    assert_equal 'Bearer chosen-by-test', server.requests.last.headers['authorization']
    refute(server.requests.any? { |r| r.headers['authorization'].to_s.include?(TOKEN) })
  end

  def test_test_api_base_must_be_loopback
    %w[https://evil.example.com http://10.0.0.1:8080 not-a-url].each do |base|
      run_watch(env: { 'GHWATCH_TEST_API_BASE' => base })
      assert_equal [2, "gh-watch: GHWATCH_TEST_API_BASE must be a loopback URL\n"], [@status, @err], base
    end
    refute File.exist?(@gh_log), 'refused before any token is fetched'
  end

  def test_ghe_fallback_only_on_first_request_without_cache
    fake = Class.new do
      attr_reader :urls

      def initialize
        @urls = []
      end

      def request(_method, url, **)
        @urls << url
        url.start_with?('https://api.example.ghe.com/') ? [200, {}, '{"login":"x"}'] : [404, {}, '{}']
      end
    end
    bases = GhWatch.api_bases('example.ghe.com')
    http = fake.new
    api = GhWatch::Api.new(http: http, host: 'example.ghe.com', bases: bases, fallback: true)
    api.get('/repos/a/b/pulls')
    assert_equal 'https://api.example.ghe.com', api.bases[:rest]
    assert_equal %w[https://example.ghe.com/api/v3/repos/a/b/pulls https://api.example.ghe.com/repos/a/b/pulls], http.urls

    api = GhWatch::Api.new(http: fake.new, host: 'example.ghe.com', bases: bases, fallback: false)
    assert_raises(GhWatch::ApiError) { api.get('/repos/a/b/pulls') }

    # A later 404 (a team without read:org, say) never rewrites the bases.
    flaky = fake.new
    def flaky.request(_method, url, **)
      @urls << url
      @urls.size == 1 ? [200, {}, '{}'] : [404, {}, '{}']
    end
    api = GhWatch::Api.new(http: flaky, host: 'example.ghe.com', bases: bases, fallback: true)
    api.get('/repos/a/b/pulls')
    assert_raises(GhWatch::ApiError) { api.get('/orgs/a/teams/b/members') }
    assert_equal 'https://example.ghe.com/api/v3', api.bases[:rest]
  end

  # ---- query cost, cap, paging --------------------------------------------

  def test_nested_query_only_for_updated_prs
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, updated: ago(30), comments: [comment(201, 'alice', ago(30))]),
                          pr(number: 6, updated: ago(4000), comments: [comment(202, 'alice', ago(10))])])
    assert_equal(['gh:comment:201'], run_watch.map { |e| e['id'] })
    main = server.main_queries.first.json['query']
    assert_includes main, 'pullRequests(states: [OPEN], first: 50'
    refute_includes main, 'reviews(', 'the heads query has no nested connections'
    assert_equal 1, server.detail_queries.size
    assert_equal({ 'owner' => 'acme', 'name' => 'widgets', 'n0' => 5 }, server.detail_queries.first.json['variables'])
    assert_equal 4, next_state['rate_limit']['cost']
  end

  def test_heads_beyond_the_cap_carry_over_until_refresh
    old = { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '99' => { 'head' => SHA_A, 'ci' => 'none' } }
    write_state(base_state('prs' => old))
    @gql = graphql(open: [pr(number: 5, updated: ago(4000))])
    @gql['data']['repository']['open']['pageInfo'] = { 'hasNextPage' => true, 'endCursor' => 'NEXT' }
    @routes['POST /graphql'] = lambda do |req|
      if req.json['query'].include?('closed: pullRequests')
        [200, {}, @gql]
      else
        assert_equal 'NEXT', req.json['variables']['openAfter']
        [200, {}, { 'data' => { 'repository' => { 'open' => {
          'pageInfo' => { 'hasNextPage' => false }, 'nodes' => [pr(number: 99, updated: ago(9000), head: SHA_B, head_author: 'bob')]
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      end
    end
    assert_empty run_watch
    assert_equal 1, server.graphql_requests.size, 'no paging between refreshes'
    assert_equal %w[5 99], next_state['prs'].keys.sort, '#99 keeps its snapshot'

    write_state(base_state('prs' => old, 'last_full' => ago(301)))
    assert_equal(["gh:push:99:#{SHA_B[0, 12]}"], run_watch.map { |e| e['id'] })
    assert_equal NOW.iso8601, next_state['last_full']
  end

  def test_cap_then_304_forces_a_query_for_the_dropped_events
    write_state(base_state)
    @gql = graphql(open: (1..205).map { |n| pr(number: n, created: ago(250 - n)) })
    assert_equal 200, run_watch.size
    st = next_state
    assert st['backlog']
    write_state(st)
    before = server.main_queries.size
    ids = run_watch.map { |e| e['id'] } # the PR etag now answers 304
    assert_equal 0, @status, @err
    assert_equal before + 1, server.main_queries.size
    assert_includes ids, 'gh:opened:205'
    refute next_state.key?('backlog')
    assert_equal NOW.iso8601, next_state['since']
  end

  def open_page(nodes, more)
    { 'data' => { 'repository' => { 'open' => {
      'pageInfo' => { 'hasNextPage' => more, 'endCursor' => more ? 'NEXT2' : nil }, 'nodes' => nodes
    } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }
  end

  def test_heads_page_on_while_updated_since_between_refreshes
    old = %w[5 6 7].to_h { |n| [n, { 'head' => SHA_A, 'ci' => 'none' }] }
    write_state(base_state('prs' => old))
    @gql = graphql(open: [pr(number: 5, updated: ago(30))])
    @gql['data']['repository']['open']['pageInfo'] = { 'hasNextPage' => true, 'endCursor' => 'NEXT' }
    pages = []
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('closed: pullRequests') then [200, {}, @gql]
      elsif q.include?('p0: pullRequest(') then [200, {}, details_for(req)]
      else
        pages << req.json['variables']['openAfter']
        [200, {}, open_page([pr(number: 6, updated: ago(60), head: SHA_B, head_author: 'bob'),
                             pr(number: 7, updated: ago(9000))], true)]
      end
    end
    assert_equal(["gh:push:6:#{SHA_B[0, 12]}"], run_watch.map { |e| e['id'] })
    assert_equal 0, @status, @err
    assert_equal ['NEXT'], pages, 'stops once the last head is older than since'
    assert_equal %w[5 6 7], next_state['prs'].keys.sort
    assert_equal NOW.iso8601, next_state['since']
  end

  def test_truncated_connection_is_complete_when_it_already_reaches_since
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    many = (1..100).map { |i| comment(1000 + i, 'bob', ago(250 - i)) }

    # Reaching back past since is complete even at the cap: no truncation.
    many[0] = comment(1001, 'bob', ago(4000))
    @gql = graphql(open: [pr(number: 5, comments: many, comments_more: true)])
    assert_equal 99, run_watch.size
    assert_equal 0, @status, @err
    assert_empty @err
    refute next_state['backlog']
    refute next_state.key?('resume')
  end

  def test_truncated_connection_resumes_from_a_cursor_without_duplicating
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    # Ages 150..249s: inside qsince (420s back) so this poll truncates, but
    # old enough that the next poll's much tighter qsince (120s back, since
    # `since` is free to move forward once the resume cursor owns the gap)
    # already treats every one of them as before its window -- so the same
    # unchanged top page isn't re-emitted on the next poll.
    many = (1..100).map { |i| comment(1000 + i, 'bob', ago(250 - i)) }
    @gql = graphql(open: [pr(number: 5, comments: many, comments_more: true)])
    events1 = run_watch
    assert_equal 0, @status, @err
    assert_equal 100, events1.size, 'what was fetched is still emitted'
    assert_equal "gh-watch: acme/widgets#5 comments truncated at 100 nodes; " \
                 "resuming the rest over the next poll(s)\n", @err
    assert_equal NOW.iso8601, next_state['since'], "since keeps moving -- draining the gap doesn't wedge it"
    assert next_state['backlog']
    assert_equal 1, next_state.dig('resume', '5:comments').size
    assert_equal 'CUR', next_state.dig('resume', '5:comments', 0, 'cursor')

    # Second poll: commit the state, keep the same unchanged top page (nothing
    # new arrived), and answer the stored cursor's request with the rest of
    # the connection's history, finishing it off.
    write_state(next_state)
    older = (1..40).map { |i| comment(900 + i, 'bob', ago(299 - i)) }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => older }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events2 = run_watch
    assert_equal 0, @status, @err
    assert_empty @err, 'does not warn again while the same gap is still being drained'
    ids2 = events2.map { |e| e['id'] }
    assert_equal older.map { |c| "gh:comment:#{c['fullDatabaseId']}" }.sort, ids2.sort, 'the gap is fetched exactly once'
    assert_empty(ids2 & events1.map { |e| e['id'] }, 'no event already emitted is repeated')
    refute next_state.key?('resume'), 'the connection has fully drained'
    refute next_state['backlog']
  end

  def test_drain_backlog_filters_nodes_older_than_its_target
    # drain_backlog's last page (hasPreviousPage false) is "the rest of the
    # connection's history" and is not filtered by the live @qsince (it's a
    # backlog page, bypassing that check by design). Anything in it older
    # than the segment's own target must still not be marked and emitted, or
    # events from before the window get emitted again.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    mixed = [comment(801, 'bob', ago(900)), comment(802, 'bob', ago(600)),
             comment(803, 'bob', ago(450)), comment(804, 'bob', ago(100))]
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => mixed }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal %w[gh:comment:803 gh:comment:804], events.map { |e| e['id'] }.sort,
                 'only nodes at or after target are emitted; the rest of this stale page is dropped silently'
    refute next_state.key?('resume')
    refute next_state['backlog']
  end

  def test_resume_entry_drains_across_several_quiet_polls_with_advancing_now
    # A PR that goes quiet (never "updated since" @qsince) is exactly how a
    # resume entry used to get stuck forever: complete/drain_backlog only ran
    # for PRs selected by updated_since?, so a draining PR that fell silent
    # never got fetch_details again, and the resume entry -- plus the
    # `backlog: true` full query it forces on every later poll -- lived
    # forever. PR 5 here never gets touched across three advancing polls; the
    # drain must still finish, with the cursor advancing each time.
    # The connection's history is far older than the live window (target 10_000s
    # back); each intermediate page below returns a full MAX_CONN-sized chunk so
    # drain_backlog stops after exactly one round trip per poll (nodes.size hits
    # the cap) rather than looping again inside the same poll.
    quiet_pr = pr(number: 5, updated: ago(100_000))
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none', 'head_at' => ago(900) } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR0', 'target' => ago(10_000) }] },
                           'backlog' => true))
    @gql = graphql(open: [quiet_pr])

    # Route lambdas run in the fake server's own thread: a failed assertion
    # inside one is a Minitest::Assertion, not a StandardError, so it gets
    # past FakeGitHub#handle's rescue and kills that thread instead of
    # failing the test normally -- and, across several run_watch calls in
    # one test like this, a later call then just hangs. Record the `before`
    # each poll actually sent and assert it after run_watch returns instead.
    polls = []
    chunk1 = (1..100).map { |i| comment(900 + i, 'bob', ago(9_999 - i)) }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        polls << req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR1' }, 'nodes' => chunk1 }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events1 = run_watch
    assert_equal 0, @status, @err
    assert_equal 100, events1.size, 'the quiet PR still drains'
    assert next_state['backlog']
    assert_equal 'CUR1', next_state.dig('resume', '5:comments', 0, 'cursor')
    write_state(next_state)

    chunk2 = (1..100).map { |i| comment(1000 + i, 'bob', ago(9_899 - i)) }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        polls << req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR2' }, 'nodes' => chunk2 }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events2 = run_watch(env: { 'GHWATCH_TEST_NOW' => (NOW + 600).iso8601 })
    assert_equal 0, @status, @err
    assert_equal 100, events2.size, 'still quiet, still draining -- the cursor advanced'
    assert next_state['backlog']
    assert_equal 'CUR2', next_state.dig('resume', '5:comments', 0, 'cursor')
    write_state(next_state)

    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        polls << req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(1101, 'bob', ago(9797))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events3 = run_watch(env: { 'GHWATCH_TEST_NOW' => (NOW + 1200).iso8601 })
    assert_equal 0, @status, @err
    assert_equal(['gh:comment:1101'], events3.map { |e| e['id'] }, 'the gap finishes draining')
    refute next_state.key?('resume')
    refute next_state['backlog']
    ids = (events1 + events2 + events3).map { |e| e['id'] }
    assert_equal ids.uniq.size, ids.size, 'no event is ever repeated across the drain'
    assert_equal %w[CUR0 CUR1 CUR2], polls, 'each poll resumed from exactly where the previous one left off'
  end

  def test_resume_entry_is_dropped_once_the_pr_is_no_longer_open
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    # PR 5 merged: open_heads no longer returns it at all, so without the fix
    # the forced `backlog: true` full query would run forever for nothing.
    @gql = graphql(closed: [closed(number: 5, state: 'MERGED', closed_at: ago(30))])
    events = run_watch
    assert_equal 0, @status, @err
    assert(events.map { |e| e['id'] }.any? { |id| id.start_with?('gh:merged:5:') })
    refute next_state.key?('resume'), 'draining a PR that is no longer open is pointless; the entry is dropped'
    refute next_state['backlog']
  end

  def test_a_second_truncation_while_draining_tracks_a_second_segment
    # One truncated connection is already mid-drain (segment 0, resuming from
    # CUR0 down to an old target). A burst of >=100 brand-new comments this
    # poll truncates the *live* top of the same connection too -- a second,
    # more recent gap stacking on top of the one already draining. Both must
    # survive the poll, not just the one drain_backlog already owns.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR0', 'target' => ago(10_000) }] },
                           'backlog' => true))
    fresh_top = (1..100).map { |i| comment(2000 + i, 'bob', ago(300 - i)) } # all inside this poll's window
    @gql = graphql(open: [pr(number: 5, comments: fresh_top, comments_more: true)])
    # A full MAX_CONN-sized chunk, same reasoning as the quiet-polls test: this
    # keeps segment 0 active (hasPreviousPage true) after exactly one round
    # trip, so truncated! sees a still-non-empty resume list when it runs next
    # and appends a segment instead of starting a fresh (re-warning) list.
    segment0_chunk = (1..100).map { |i| comment(3000 + i, 'bob', ago(9_999 - i)) }
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR1' }, 'nodes' => segment0_chunk }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR0', before_seen, 'drain_backlog resumes segment 0, not the fresh top'
    assert_empty @err, 'no repeat warning -- the connection already had an active drain'
    segments = next_state.dig('resume', '5:comments')
    assert_equal 2, segments.size
    assert_equal 'CUR1', segments[0]['cursor'], 'segment 0 is still the original drain, now advanced'
    assert_equal 'CUR', segments[1]['cursor'], "segment 1 is the new gap, at the fresh top page's own cursor"
    ids = events.map { |e| e['id'] }
    assert_equal 200, ids.uniq.size, 'segment 0 (100 backlog nodes) plus the fresh top page (100 nodes), no overlap'
  end

  def test_a_failed_page_during_a_drain_leaves_the_resume_entry_unchanged
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        # A malformed/empty page: no `pullRequest` at all.
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events, 'nothing was actually fetched'
    assert_empty @err, 'a single failed attempt does not warn yet'
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'attempts' => 1 }], next_state.dig('resume', '5:comments'),
                 'a failed page does not look like "finished"; the cursor is untouched but the attempt is counted'
  end

  def test_a_graphql_errors_response_during_a_drain_counts_as_a_failed_page
    # GitHub answers an `errors` array, not a bare `pullRequest: nil`, for an
    # invalid cursor. A live query with `before:"garbage"` actually returns
    # type INVALID_CURSOR_ARGUMENTS, not NOT_FOUND -- using NOT_FOUND here
    # used to hide the fact that INVALID_CURSOR_ARGUMENTS fell through
    # PERMANENT_TYPES (a allowlist of exactly one type) and counted as
    # temporary, re-raising forever and stalling every later poll instead of
    # being treated like any other bad page. Without rescuing it at all, this
    # used to raise out of drain_backlog and fail the whole poll on every
    # later run too.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => '`before` does not appear to be a valid cursor.',
                                   'type' => 'INVALID_CURSOR_ARGUMENTS' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events, 'nothing was actually fetched'
    assert_empty @err, 'a single failed attempt does not warn yet'
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'attempts' => 1 }], next_state.dig('resume', '5:comments'),
                 'a GraphQL errors response is treated exactly like any other bad page: counted, cursor untouched'
  end

  def test_a_graphql_errors_response_with_no_type_during_a_drain_counts_as_a_failed_page
    # Some older GHES versions (or any server) can answer an `errors` entry
    # with no `type` key at all. Treating a missing type as anything but
    # permanent (it used to only treat the single listed PERMANENT_TYPES
    # entry as permanent, so a missing type fell on the temporary side) would
    # re-raise this forever and stall every later poll on the same bad
    # cursor, instead of counting it as one failed page like any other
    # permanent GraphQL error.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query.' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events, 'nothing was actually fetched'
    assert_empty @err, 'a single failed attempt does not warn yet'
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'attempts' => 1, 'first_failed_at' => NOW.iso8601 }],
                 next_state.dig('resume', '5:comments'),
                 'an errors entry with no type is treated as permanent, exactly like any other bad page, but (being ' \
                 'typeless, not proven permanent) also starts the RESUME_GIVE_UP_AGE clock'
  end

  def test_a_rate_limited_graphql_error_during_a_drain_is_not_treated_as_permanent
    # GitHub answers a GraphQL rate limit as HTTP 200 with an `errors` array
    # whose type is RATE_LIMITED, not NOT_FOUND. That must NOT count as a
    # bad page toward RESUME_MAX_ATTEMPTS (or be silently swallowed) -- it is
    # transient and must fail this poll so the next one retries once the
    # limit resets, exactly like a 429/403.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => 'API rate limit exceeded', 'type' => 'RATE_LIMITED' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 2, @status, 'a rate limit must fail the poll instead of being eaten as a bad page'
    assert_match(/RATE_LIMITED|rate limit/, @err)
    refute File.exist?(File.join(@state_dir, 'state.json.next')), 'no state is written on a failed poll'
  end

  def test_a_resume_only_prs_graphql_error_drops_its_entry_without_failing_the_poll
    # PR 5 has an active resume entry but is not in open_heads at all this
    # poll (closed, transferred, deleted, or just a garbage resume key): its
    # detail is fetched in its own batch, separate from open PRs (see
    # full_query). A GraphQL `errors` response for that batch must not raise
    # out of full_query and fail the rest of the poll -- it only means PR 5
    # gets no detail (and its resume entry is dropped) this round.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Could not resolve to a PullRequest', 'type' => 'NOT_FOUND' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_includes events.map { |e| e['id'] }, 'gh:opened:6', 'the rest of the poll still runs'
    assert_match(/resume PR detail fetch failed/, @err)
    refute next_state.key?('resume'), 'a resume-only PR GraphQL error drops its entry instead of wedging forever'
  end

  def test_a_rate_limited_resume_only_prs_graphql_error_fails_the_poll_instead_of_dropping_the_entry
    # Same RATE_LIMITED-as-200 shape as above, but for the resume-only detail
    # batch (fetch_resume_details): it must propagate and fail the poll
    # instead of being treated like a permanent NOT_FOUND and dropping PR
    # 5's resume entry for good.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'API rate limit exceeded', 'type' => 'RATE_LIMITED' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 2, @status, 'a rate limit must fail the poll instead of dropping the resume entry'
    refute_match(/resume PR detail fetch failed/, @err)
    refute File.exist?(File.join(@state_dir, 'state.json.next')), 'no state is written on a failed poll'
  end

  def test_a_resume_only_batch_with_mixed_error_types_fails_the_poll_as_temporary
    # fetch_resume_details batches every resume-only PR number (here 5 and 6,
    # both <= DETAILS_BATCH) into a single GraphQL query; GitHub can return
    # more than one entry in that one response's `errors` array (one per bad
    # id). Checking only errs.first used to let a RATE_LIMITED entry hide
    # behind an earlier NOT_FOUND: the whole batch was treated as a permanent
    # NOT_FOUND and retried one PR at a time (eating the rate limit again on
    # each), instead of failing the poll so the next one retries once the
    # limit resets.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }],
                                         '6:comments' => [{ 'cursor' => 'CUR2', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 7, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Could not resolve to a PullRequest', 'type' => 'NOT_FOUND' },
                                 { 'message' => 'API rate limit exceeded', 'type' => 'RATE_LIMITED' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 2, @status, 'a RATE_LIMITED entry anywhere in errors must fail the poll, not just errs.first'
    assert_match(/RATE_LIMITED|rate limit/, @err)
    refute_match(/resume PR detail fetch failed/, @err, 'must not fall back to the permanent per-PR retry path')
    refute File.exist?(File.join(@state_dir, 'state.json.next')), 'no state is written on a failed poll'
  end

  def test_a_resume_only_prs_typeless_timeout_error_is_kept_for_retry_instead_of_dropped
    # GitHub's real query-timeout reply is HTTP 200 with an `errors` entry
    # that has *no* `type` at all, just this message (seen live, not just in
    # GHES docs). Unlike NOT_FOUND/INVALID_CURSOR_ARGUMENTS (proven to mean
    # the PR/connection really is gone), a missing type is not proof of
    # that: dropping the resume entry on the very first timeout would lose
    # the gap for good even though the very next poll might just work.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_includes events.map { |e| e['id'] }, 'gh:opened:6', 'the rest of the poll still runs'
    assert_match(/resume PR detail fetch failed/, @err)
    refute_match(/resume entry dropped/, @err, 'a typeless timeout is not proof the PR is gone')
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'detail_attempts' => 1, 'detail_first_failed_at' => NOW.iso8601 }],
                 next_state.dig('resume', '5:comments'),
                 'kept for another poll and counted toward RESUME_MAX_ATTEMPTS, not dropped on the first failure'
  end

  def test_a_resume_only_prs_forbidden_error_is_kept_for_retry_instead_of_dropped
    # FORBIDDEN (for example, a SAML-protected org needing re-auth) is an
    # unlisted type, not one of the types GitHub is known to use for "this
    # really doesn't exist": it might clear up on its own, so it must not
    # permanently drop the resume entry either.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Resource protected by organization SAML enforcement.',
                                   'type' => 'FORBIDDEN' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_includes events.map { |e| e['id'] }, 'gh:opened:6', 'the rest of the poll still runs'
    assert_match(/resume PR detail fetch failed/, @err)
    refute_match(/resume entry dropped/, @err, 'FORBIDDEN is not proof the PR is gone')
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'detail_attempts' => 1, 'detail_first_failed_at' => NOW.iso8601 }],
                 next_state.dig('resume', '5:comments'),
                 'kept for another poll and counted toward RESUME_MAX_ATTEMPTS, not dropped on the first failure'
  end

  def test_a_resume_only_prs_typeless_timeout_five_failures_within_minutes_keep_the_entry
    # PR 5 is still OPEN but quiet (updated well before @qsince), so it's in
    # `open` (full_query's heads list) but excluded from open_numbers --
    # exactly the case drain_stuck_resumes cannot reach (it is only given
    # resume_numbers - open.map(:number), and 5 IS in that list, since it's
    # in `open`). An unknown/typeless error is not proven permanent, so even
    # once attempts reaches RESUME_MAX_ATTEMPTS it must not give up until
    # RESUME_GIVE_UP_AGE of real time has also passed: an outage or SAML
    # lapse that clears up within minutes (GHWATCH_TEST_NOW never advances
    # across these calls) must not lose the gap for good.
    state = base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                       'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                       'backlog' => true)
    @gql = graphql(open: [pr(number: 5, updated: ago(5000))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      else
        [200, {}, @gql]
      end
    end
    GhWatch::RESUME_MAX_ATTEMPTS.times do |i|
      write_state(state)
      events = run_watch
      assert_equal 0, @status, @err
      assert_empty events
      assert_match(/resume PR detail fetch failed/, @err)
      refute_match(/giving up/, @err, "attempt #{i + 1} must not give up before RESUME_GIVE_UP_AGE has passed")
      segment = next_state.dig('resume', '5:comments', 0)
      assert_equal i + 1, segment['detail_attempts']
      assert_equal NOW.iso8601, segment['detail_first_failed_at'], 'first_failed_at is recorded once and does not move'
      state = next_state
    end
    assert next_state['backlog'], 'the gap is still open even after 5 failures within minutes'
  end

  def test_a_resume_only_prs_typeless_timeout_error_gives_up_after_max_attempts_and_24h
    # Same shape as above, but the first failure (detail_attempts: 4) was
    # recorded 25 hours ago: both thresholds (attempts and
    # RESUME_GIVE_UP_AGE) are now crossed, so this failure must actually
    # give up and drop the entry, not just keep warning and retrying forever.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' },
                                      '6' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'detail_attempts' => 4,
                                                             'detail_first_failed_at' => ago(90_000) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 6, created: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_includes events.map { |e| e['id'] }, 'gh:opened:6', 'the rest of the poll still runs'
    assert_match(/failed 5 times in a row; giving up/, @err)
    refute next_state.key?('resume'), 'the segment is dropped once both the attempt and time thresholds are reached'
    refute next_state['backlog']
  end

  def test_a_resume_only_prs_known_permanent_error_counts_instead_of_dropping_when_listed_open_this_poll
    # PR 5 is still listed in `open` this same poll (just quiet, so it's not
    # in open_numbers), so a NOT_FOUND for its detail fetch looks like
    # replica lag, not a deleted PR -- it must count toward
    # RESUME_MAX_ATTEMPTS instead of being trusted and dropped on the first
    # failure the way a PR missing from `open` entirely still is (see
    # test_a_resume_only_prs_graphql_error_drops_its_entry_without_failing_the_poll).
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5, updated: ago(5000))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Could not resolve to a PullRequest', 'type' => 'NOT_FOUND' }] }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    assert_match(/resume PR detail fetch failed/, @err)
    refute_match(/giving up/, @err, 'a single NOT_FOUND while the PR is still listed open is not proof it is gone')
    assert next_state['backlog'], 'the gap is still open'
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'detail_attempts' => 1 }],
                 next_state.dig('resume', '5:comments'),
                 'counted toward RESUME_MAX_ATTEMPTS instead of dropped on the first failure, and (being a known- ' \
                 'permanent type) with no detail_first_failed_at -- it keeps the plain count, no time wait needed'
  end

  def test_a_resume_only_prs_known_permanent_error_still_gives_up_after_max_attempts_while_listed_open
    # Unlike an unknown/typeless error, a known-permanent type (NOT_FOUND,
    # INVALID_CURSOR_ARGUMENTS) keeps the plain attempt count once it's
    # being counted at all: no RESUME_GIVE_UP_AGE wait is needed on top of
    # RESUME_MAX_ATTEMPTS, even though the PR is still listed open this poll.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'detail_attempts' => 4 }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5, updated: ago(5000))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Could not resolve to a PullRequest', 'type' => 'NOT_FOUND' }] }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    assert_match(/failed 5 times in a row; giving up/, @err)
    refute next_state.key?('resume'), 'a known-permanent error still gives up at the attempt limit with no time wait'
    refute next_state['backlog']
  end

  def test_a_successful_resume_detail_fetch_clears_a_stale_detail_attempts_count
    # PR 5 is open but quiet (same shape as the two tests above) and starts
    # with detail_attempts: 4 left over from earlier failures. This poll the
    # detail fetch itself succeeds (reset_detail_attempts must clear the
    # stale count), but the separate backlog page for its comments
    # connection still fails once: without the reset, that failed page's
    # `resume.merge('attempts' => 1)` would carry the stale detail_attempts
    # forward too, and a later run of failures would give up after only one
    # more attempt instead of a fresh RESUME_MAX_ATTEMPTS.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'detail_attempts' => 4 }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5, updated: ago(5000))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil },
                                'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    refute_match(/giving up/, @err, 'a successful detail fetch is not a failure')
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'attempts' => 1 }],
                 next_state.dig('resume', '5:comments'),
                 'detail_attempts is gone once the detail fetch itself succeeds, not carried into the next failed page'
  end

  def test_fetch_details_for_a_newly_updated_pr_also_clears_a_stale_detail_attempts_count
    # Same stale-detail_attempts shape as above, but PR 5 is updated this
    # poll (in open_numbers), so it's fetched through the plain
    # fetch_details(open_numbers) call in full_query, not
    # fetch_resume_details -- that path must call reset_detail_attempts too,
    # or a stale count left over from an earlier resume-only failure rides
    # along on drain_backlog's `resume.merge('attempts' => ...)` and a later
    # run of failures gives up after fewer than a fresh RESUME_MAX_ATTEMPTS.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'detail_attempts' => 4,
                                                             'detail_first_failed_at' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5, updated: ago(10))])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil },
                                'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    refute_match(/giving up/, @err, 'a successful detail fetch is not a failure')
    assert_equal [{ 'cursor' => 'CUR', 'target' => ago(500), 'attempts' => 1 }],
                 next_state.dig('resume', '5:comments'),
                 'detail_attempts/detail_first_failed_at are gone once fetch_details(open_numbers) succeeds, not ' \
                 'carried into the next failed page'
  end

  def test_a_dropped_backlog_restore_strips_a_stale_detail_attempts_count
    # Same shape as test_dropped_backlog_events_restore_their_segment_instead_of_being_lost,
    # but PR 7's pre-poll segment carries a stale detail_attempts left over
    # from an earlier poll's resume-detail failures. PR 7 is normally
    # "updated" this poll (not resume-only), so nothing clears that field
    # during this poll's own processing -- finalize's restore of the
    # pre-poll @resume_snapshot (after the MAX_EVENTS cap drops PR 7's
    # group) must not bring the stale count back, or a later run of
    # failures could give up after fewer than RESUME_MAX_ATTEMPTS attempts.
    write_state(base_state(
                  'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' }, '6' => { 'head' => SHA_A, 'ci' => 'none' },
                             '7' => { 'head' => SHA_A, 'ci' => 'none' } },
                  'resume' => {
                    '5:comments' => [{ 'cursor' => 'C5', 'target' => ago(100_000) }],
                    '6:comments' => [{ 'cursor' => 'C6', 'target' => ago(80_000) }],
                    '7:comments' => [{ 'cursor' => 'C7', 'target' => ago(60_000), 'detail_attempts' => 3 }]
                  }, 'backlog' => true
                ))
    @gql = graphql(open: [pr(number: 5), pr(number: 6), pr(number: 7)])
    chunks = {
      5 => (1..100).map { |i| comment(50_000 + i, 'bob', ago(100_000 - i)) },
      6 => (1..100).map { |i| comment(60_000 + i, 'bob', ago(80_000 - i)) },
      7 => (1..100).map { |i| comment(70_000 + i, 'bob', ago(60_000 - i)) }
    }
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        n = req.json['variables']['number']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => chunks.fetch(n) }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 200, events.size, 'the cap still applies'
    segment = next_state.dig('resume', '7:comments', 0)
    assert_equal 'C7', segment['cursor'], 'the dropped segment is restored to its pre-poll cursor'
    assert_equal ago(60_000), segment['target']
    refute segment.key?('detail_attempts'), 'a stale detail_attempts must not come back through the MAX_EVENTS restore'
  end

  def test_drain_stuck_resume_still_drains_a_closed_or_merged_pr
    # Comments and reviews still in the gap (often made just before the
    # merge) must not be lost just because the PR is no longer OPEN --
    # pr_comments works on closed PRs too.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(701, 'bob', ago(300))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, { 'data' => { 'repository' => {
          'p0' => { 'number' => 5, 'state' => 'MERGED', 'baseRefName' => 'main', 'author' => author('alice'),
                    'reviews' => conn([]), 'comments' => conn([]), 'reviewThreads' => conn([]) }
        }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal ['gh:comment:701'], events.map { |e| e['id'] },
                 'drained even though the PR is merged, not just when it is still open'
    refute next_state.key?('resume')
  end

  def test_a_resume_cursor_that_always_fails_is_dropped_after_max_attempts
    # Nothing ever comes back for this cursor (the comments connection
    # always answers with no pullRequest). Without a cap this retries --
    # and forces a full query via `backlog: true` -- forever.
    state = base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                       'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                       'backlog' => true)
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    (GhWatch::RESUME_MAX_ATTEMPTS - 1).times do |i|
      write_state(state)
      events = run_watch
      assert_equal 0, @status, @err
      assert_empty events
      assert_empty @err, "attempt #{i + 1} does not warn yet"
      assert next_state['backlog'], 'the gap is still open'
      segments = next_state.dig('resume', '5:comments')
      assert_equal 1, segments.size
      assert_equal i + 1, segments[0]['attempts']
      state = next_state
    end

    write_state(state)
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    assert_match(/failed #{GhWatch::RESUME_MAX_ATTEMPTS} times in a row; giving up/, @err)
    refute next_state.key?('resume'), 'the segment is dropped after too many failed attempts in a row'
    refute next_state['backlog']
  end

  def test_a_successful_drain_page_clears_a_previously_recorded_first_failed_at
    # A segment that failed with an unknown/typeless error earlier picks up
    # 'attempts' and 'first_failed_at' (see
    # test_a_graphql_errors_response_with_no_type_during_a_drain_counts_as_a_failed_page
    # above). Nothing asserted that a later successful page clears both --
    # drain_backlog replaces the segment with a fresh {cursor, target} hash
    # (or drops it entirely once the gap is fully drained) on success, but a
    # change that instead merged onto the old hash -- leaving a stale
    # first_failed_at around to start the RESUME_GIVE_UP_AGE clock again on
    # the next, unrelated failure -- would pass silently without this.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'attempts' => 3, 'first_failed_at' => ago(7200) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(701, 'bob', ago(400))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal ['gh:comment:701'], events.map { |e| e['id'] }
    refute next_state.key?('resume'), 'the gap finished draining, taking its attempts/first_failed_at with it'
  end

  def test_a_forbidden_graphql_error_during_a_drain_keeps_the_segment_within_minutes_even_at_the_attempt_limit
    # FORBIDDEN (for example, a SAML-protected org needing re-auth) is an
    # unlisted type, not proven permanent the way NOT_FOUND/
    # INVALID_CURSOR_ARGUMENTS are: even once `attempts` reaches
    # RESUME_MAX_ATTEMPTS, drain_backlog must not give up until
    # RESUME_GIVE_UP_AGE of real time has also passed, across however many
    # polls that takes -- an outage or SAML lapse that clears up within
    # minutes (GHWATCH_TEST_NOW never advances across these calls) must not
    # drop the gap for good.
    state = base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                       'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                       'backlog' => true)
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => 'Resource protected by organization SAML enforcement.',
                                   'type' => 'FORBIDDEN' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    GhWatch::RESUME_MAX_ATTEMPTS.times do |i|
      write_state(state)
      events = run_watch
      assert_equal 0, @status, @err
      assert_empty events
      refute_match(/giving up/, @err, "poll #{i + 1} must not give up before RESUME_GIVE_UP_AGE has passed")
      assert next_state['backlog'], 'the gap is still open'
      segments = next_state.dig('resume', '5:comments')
      assert_equal 1, segments.size
      assert_equal i + 1, segments[0]['attempts']
      assert_equal NOW.iso8601, segments[0]['first_failed_at'], 'first_failed_at is recorded once and does not move'
      state = next_state
    end
  end

  def test_a_typeless_graphql_error_during_a_drain_gives_up_after_max_attempts_and_24h
    # Same FORBIDDEN-across-polls shape as above, but for a typeless `errors`
    # entry (GitHub's own timeout shape), and this time the first failure
    # really was 25 hours ago: both RESUME_MAX_ATTEMPTS and
    # RESUME_GIVE_UP_AGE are crossed, so this poll must actually give up.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'attempts' => GhWatch::RESUME_MAX_ATTEMPTS - 1,
                                                             'first_failed_at' => ago(90_000) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    assert_match(/failed #{GhWatch::RESUME_MAX_ATTEMPTS} times in a row; giving up/, @err)
    refute next_state.key?('resume'), 'the segment is dropped once both the attempt and time thresholds are reached'
    refute next_state['backlog']
  end

  def test_attempts_at_the_limit_with_first_failed_at_23h_old_does_not_give_up_yet
    # Mirrors test_a_typeless_graphql_error_during_a_drain_gives_up_after_max_attempts_and_24h
    # above but one hour short: attempts is already at RESUME_MAX_ATTEMPTS and
    # first_failed_at is old, but only 23 hours old, not 24 -- give_up
    # requires both thresholds crossed together, so this poll must still
    # count the attempt and keep the segment, not give up on the attempt
    # count alone.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'attempts' => GhWatch::RESUME_MAX_ATTEMPTS,
                                                             'first_failed_at' => ago(23 * 60 * 60) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    refute_match(/giving up/, @err, 'attempts is at the limit but first_failed_at is not 24h old yet')
    assert next_state['backlog'], 'the gap is still open'
    segments = next_state.dig('resume', '5:comments')
    assert_equal 1, segments.size
    assert_equal GhWatch::RESUME_MAX_ATTEMPTS + 1, segments[0]['attempts']
    assert_equal ago(23 * 60 * 60), segments[0]['first_failed_at'], 'the original first_failed_at is kept, not reset to now'
  end

  def test_an_error_type_switching_between_unknown_and_known_toggles_first_failed_at
    # Each poll's error type can differ from the last (a transient, typeless
    # timeout one poll, a confirmed NOT_FOUND the next): a known-permanent
    # error must drop any first_failed_at a prior unknown error recorded (it
    # needs no time wait -- see the 'known' comment in drain_backlog), and a
    # later unknown error must restart the clock rather than reuse the one a
    # known error already deleted.
    state = base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                       'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                       'backlog' => true)
    @gql = graphql(open: [pr(number: 5)])
    error_body = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, error_body]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end

    # Poll 1: a typeless (unknown) error records first_failed_at.
    error_body = { 'errors' => [{ 'message' => 'Something went wrong while executing your query.' }] }
    write_state(state)
    run_watch
    assert_equal 0, @status, @err
    segment = next_state.dig('resume', '5:comments').first
    assert_equal 1, segment['attempts']
    assert_equal NOW.iso8601, segment['first_failed_at']
    state = next_state

    # Poll 2: a known-permanent NOT_FOUND error drops first_failed_at even
    # though attempts is still well under RESUME_MAX_ATTEMPTS.
    error_body = { 'errors' => [{ 'message' => 'Could not resolve to a PullRequest.', 'type' => 'NOT_FOUND' }] }
    write_state(state)
    run_watch
    assert_equal 0, @status, @err
    segment = next_state.dig('resume', '5:comments').first
    assert_equal 2, segment['attempts']
    refute segment.key?('first_failed_at'), 'a known-permanent error needs no time wait, so the clock is dropped'
    state = next_state

    # Poll 3: back to an unknown error -- the clock restarts rather than
    # reusing the first_failed_at a known error already deleted.
    error_body = { 'errors' => [{ 'message' => 'Something went wrong while executing your query.' }] }
    write_state(state)
    run_watch
    assert_equal 0, @status, @err
    segment = next_state.dig('resume', '5:comments').first
    assert_equal 3, segment['attempts']
    assert_equal NOW.iso8601, segment['first_failed_at'], 'the clock restarts instead of staying cleared'
  end

  def test_a_failed_second_page_during_a_drain_advances_past_the_good_first_page
    # The resumed walk fetches page 1 fine (50 nodes, still hasPreviousPage)
    # and page 2 fails. Page 1's nodes are still emitted this poll; leaving
    # the stored cursor where it was would re-fetch and re-emit them forever.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(10_000) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    page1 = (1..50).map { |i| comment(600 + i, 'bob', ago(9999 - i)) }
    calls = []
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before = req.json['variables']['before']
        calls << before
        if before == 'CUR'
          [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
            'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR2' }, 'nodes' => page1 }
          } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
        else
          assert_equal 'CUR2', before
          [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
        end
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events1 = run_watch
    assert_equal 0, @status, @err
    assert_equal page1.map { |c| "gh:comment:#{c['fullDatabaseId']}" }.sort, events1.map { |e| e['id'] }.sort,
                 "page 1's nodes are still emitted even though page 2 failed"
    assert_empty @err, 'progress was made, so this is not counted as a failed attempt'
    assert_equal %w[CUR CUR2], calls, 'page 1 then the failed page 2, both inside this one poll'
    segments = next_state.dig('resume', '5:comments')
    assert_equal 1, segments.size
    assert_equal 'CUR2', segments[0]['cursor'], 'advanced past the good page, not left at the original cursor'
    refute segments[0].key?('attempts')
    write_state(next_state)

    # Next poll resumes from CUR2, not CUR: page 1's nodes must not be re-fetched or re-emitted.
    events2 = run_watch
    assert_equal 0, @status, @err
    assert_equal %w[CUR CUR2 CUR2], calls, 'resumes from CUR2, not CUR -- page 1 is never refetched'
    assert_empty(events2.map { |e| e['id'] } & events1.map { |e| e['id'] }, 'no event already emitted is repeated')
  end

  def test_connection_pages_back_in_realistic_50_node_chunks
    # The real API pages a pr_conn connection at last: 50; several other
    # tests mock a single oversized page, which hides the two round-trip
    # loop a 100-deep connection actually takes within one poll.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, comments: [], comments_more: true)])
    page1 = (1..50).map { |i| comment(2000 + i, 'bob', ago(150 - i)) }
    page2 = (1..50).map { |i| comment(2100 + i, 'bob', ago(100 - i)) }
    calls = []
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before = req.json['variables']['before']
        calls << before
        if before == 'CUR'
          [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
            'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR2' }, 'nodes' => page1 }
          } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
        else
          assert_equal 'CUR2', before
          [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
            'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil }, 'nodes' => page2 }
          } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
        end
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal %w[CUR CUR2], calls, 'the connection pages in two real 50-node round trips'
    assert_equal (page1 + page2).map { |c| "gh:comment:#{c['fullDatabaseId']}" }.sort, events.map { |e| e['id'] }.sort
    refute next_state.key?('resume'), 'exactly 100 nodes with hasPreviousPage false is not a truncation'
  end

  def test_segment_1_is_promoted_to_segment_0_once_segment_0_finishes_draining
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [
                             { 'cursor' => 'CUR0', 'target' => ago(500) },
                             { 'cursor' => 'CUR1', 'target' => ago(9000) }
                           ] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(701, 'bob', ago(300))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR0', before_seen, 'drains segment 0 first'
    assert_equal(['gh:comment:701'], events.map { |e| e['id'] })
    segments = next_state.dig('resume', '5:comments')
    assert_equal 1, segments.size, 'segment 0 finished draining; segment 1 is promoted into its place'
    assert_equal 'CUR1', segments[0]['cursor']
    assert_equal ago(9000), segments[0]['target']
    assert next_state['backlog'], 'segment 1 still needs draining'
  end

  def test_a_third_truncation_appends_instead_of_overwriting_segment_1
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [
                             { 'cursor' => 'CUR0', 'target' => ago(10_000) },
                             { 'cursor' => 'CURX', 'target' => ago(5_000) }
                           ] },
                           'backlog' => true))
    fresh_top = (1..100).map { |i| comment(4000 + i, 'bob', ago(300 - i)) } # all inside this poll's window
    @gql = graphql(open: [pr(number: 5, comments: fresh_top, comments_more: true)])
    segment0_chunk = (1..100).map { |i| comment(5000 + i, 'bob', ago(9_999 - i)) }
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR0B' }, 'nodes' => segment0_chunk }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR0', before_seen, 'drain_backlog still resumes segment 0, not the fresh top'
    assert_empty @err, 'three pending segments is still under the warning cap'
    segments = next_state.dig('resume', '5:comments')
    assert_equal 3, segments.size
    assert_equal 'CUR0B', segments[0]['cursor'], 'segment 0 is still the oldest drain, now advanced'
    assert_equal 'CURX', segments[1]['cursor'], 'the existing second segment survives untouched'
    assert_equal 'CUR', segments[2]['cursor'], 'the new gap is appended, not overwriting segment 1'
    assert_equal 200, events.map { |e| e['id'] }.uniq.size, 'segment 0 (100 backlog) plus the fresh top (100), no overlap'
  end

  def test_resume_segment_list_is_hard_capped
    # RESUME_SEGMENT_CAP - 1 filler segments already pending, plus the active
    # segment 0 drain -- RESUME_SEGMENT_CAP total going into this poll. A
    # fresh-top truncation this same poll would push one more: without a
    # hard cap the list (and the state file) grows without bound.
    filler = (1...GhWatch::RESUME_SEGMENT_CAP).map { |i| { 'cursor' => "FILL#{i}", 'target' => ago(5_000 + i) } }
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR0', 'target' => ago(10_000) }] + filler },
                           'backlog' => true))
    fresh_top = (1..100).map { |i| comment(6000 + i, 'bob', ago(300 - i)) }
    @gql = graphql(open: [pr(number: 5, comments: fresh_top, comments_more: true)])
    segment0_chunk = (1..100).map { |i| comment(7000 + i, 'bob', ago(9_999 - i)) }
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR0B' }, 'nodes' => segment0_chunk }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR0', before_seen
    segments = next_state.dig('resume', '5:comments')
    assert_equal GhWatch::RESUME_SEGMENT_CAP, segments.size, 'the new gap is dropped instead of growing past the cap'
    assert_equal 'CUR0B', segments[0]['cursor'], 'segment 0 still advanced normally'
    assert_match(/more than #{GhWatch::RESUME_SEGMENT_CAP} pending resume gaps/, @err)
    assert_equal 200, events.map { |e| e['id'] }.uniq.size
    write_state(next_state)

    # A second poll that truncates the live top again must not repeat the
    # warning: the list is already (and stays) at the cap.
    fresh_top2 = (1..100).map { |i| comment(8000 + i, 'bob', ago(300 - i)) }
    @gql = graphql(open: [pr(number: 5, comments: fresh_top2, comments_more: true)])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => true, 'startCursor' => 'CUR0C' }, 'nodes' => segment0_chunk }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    run_watch(env: { 'GHWATCH_TEST_NOW' => (NOW + 600).iso8601 })
    assert_equal 0, @status, @err
    assert_empty @err, 'no repeat warning on a later poll that stays over the cap'
    assert_equal GhWatch::RESUME_SEGMENT_CAP, next_state.dig('resume', '5:comments').size
  end

  def test_drain_stuck_resume_handles_a_pr_dropped_from_the_open_heads_list
    # PR 5 has an active resume entry but open_heads doesn't return it at all
    # this poll -- the normal open.each { ... pr_comments ... } path never
    # touches it, so only drain_stuck_resumes's "open but not in that list"
    # branch (for a PR that is open but absent, not just quiet) can drain it.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(701, 'bob', ago(300))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, { 'data' => { 'repository' => {
          'p0' => { 'number' => 5, 'state' => 'OPEN', 'baseRefName' => 'main', 'author' => author('alice'),
                    'reviews' => conn([]), 'comments' => conn([]), 'reviewThreads' => conn([]) }
        }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal ['gh:comment:701'], events.map { |e| e['id'] },
                 'drained via drain_stuck_resumes even though the PR is absent from the heads list'
    refute next_state.key?('resume')
  end

  def test_drain_stuck_resumes_does_not_warn_twice_once_record_detail_failure_already_gave_up
    # PR 5 is entirely absent from `open` this poll (closed, merged or
    # transferred) and its resume entry is one typeless failure away from
    # the attempt limit, with first_failed_at already 25 hours old.
    # record_detail_failure's own give-up branch deletes the entry and warns
    # once -- drain_stuck_resumes's "resume entry dropped" warning for the
    # very same now-empty gap must not fire a second time.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500),
                                                             'detail_attempts' => 4,
                                                             'detail_first_failed_at' => ago(90_000) }] },
                           'backlog' => true))
    @gql = graphql(open: [])
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('p0: pullRequest(') && req.json['variables']['n0'] == 5
        [200, {}, { 'errors' => [{ 'message' => 'Something went wrong while executing your query. This may be ' \
                                                'the result of a timeout, or it could be a GitHub bug.' }] }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_empty events
    assert_match(/failed 5 times in a row; giving up/, @err)
    refute_match(/resume entry dropped \(no detail this poll\)/, @err,
                 'record_detail_failure already gave up and warned; drain_stuck_resumes must not warn again')
    # record_detail_failure itself warns twice (the per-failure message, then
    # the give-up message) -- a third, from drain_stuck_resumes's own
    # fallback warning, is the bug this guards against.
    assert_equal 2, @err.scan('gh-watch: acme/widgets#5').size,
                 "record_detail_failure's own two warnings, not a third from drain_stuck_resumes"
    refute next_state.key?('resume')
    refute next_state['backlog']
  end

  def test_drain_stuck_resume_respects_the_base_filter
    # Same shape as the dropped-from-the-list case above, but the PR's base
    # doesn't match --base: drain_stuck_resumes must not surface its events.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [])
    # A `flunk`/`assert` directly inside a route lambda is a Minitest::Assertion,
    # not a StandardError: it gets past FakeGitHub#handle's rescue and kills
    # the server thread instead of failing the test normally, giving a
    # confusing failure that only shows up through @status. Record what
    # happened and assert it after run_watch returns instead.
    fetched_comments = false
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        fetched_comments = true
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => nil }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, { 'data' => { 'repository' => {
          'p0' => { 'number' => 5, 'state' => 'OPEN', 'baseRefName' => 'dev', 'author' => author('alice'),
                    'reviews' => conn([]), 'comments' => conn([]), 'reviewThreads' => conn([]) }
        }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch('--jsonl', '--base', 'main')
    assert_equal 0, @status, @err
    refute fetched_comments, 'base_ok? should have skipped fetching comments for a PR targeting the wrong base'
    assert_empty events, 'a PR targeting a different base than --base must not surface events'
    refute next_state.key?('resume'), 'a resume entry that will never pass --base again must not stick forever'
  end

  def test_resume_migrates_from_the_old_single_hash_format
    # Before this round, state stored one bare hash per key instead of a list
    # of segments. A file written by that version must still drain correctly.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:comments' => { 'cursor' => 'CUR', 'target' => ago(500) } },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('comments(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'comments' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                          'nodes' => [comment(701, 'bob', ago(300))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR', before_seen
    assert_equal(['gh:comment:701'], events.map { |e| e['id'] })
    refute next_state.key?('resume'), 'the migrated entry drains to completion like any other'
    refute next_state['backlog']
  end

  def test_corrupt_resume_state_is_rejected_on_load
    # A key drain_backlog never drains (ts_key is nil for reviewThreads, and
    # a non-numeric or malformed key can't come from this program) would
    # stick forever; a segment with no cursor string or an unparsable target
    # would emit a PR's entire history instead of stopping at a gap. None of
    # this should survive loading the state file.
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => {
                             '5:reviewThreads' => [{ 'cursor' => 'CUR', 'target' => ago(500) }],
                             'x:comments' => [{ 'cursor' => 'CUR', 'target' => ago(500) }],
                             '7:comments' => [{ 'cursor' => 'CUR', 'target' => 'not-a-time' }],
                             '8:comments' => [{ 'target' => ago(500) }],
                             '9:reviews' => [{ 'cursor' => 'CUR', 'target' => ago(500) }]
                           },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 9)])
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('reviews(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'reviews' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                         'nodes' => [review(901, 'bob', 'APPROVED', ago(300))] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR', before_seen
    assert_equal ['gh:review:901'], events.map { |e| e['id'] }, 'only the one valid segment (9:reviews) actually drains'
    refute next_state.key?('resume'), 'every corrupt entry was dropped on load instead of sticking forever'
  end

  def test_truncated_reviews_connection_resumes_from_its_stored_cursor
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } },
                           'resume' => { '5:reviews' => [{ 'cursor' => 'CUR', 'target' => ago(500) }] },
                           'backlog' => true))
    @gql = graphql(open: [pr(number: 5)])
    before_seen = nil
    @routes['POST /graphql'] = lambda do |req|
      q = req.json['query']
      if q.include?('reviews(last: 50')
        before_seen = req.json['variables']['before']
        [200, {}, { 'data' => { 'repository' => { 'pullRequest' => {
          'reviews' => { 'pageInfo' => { 'hasPreviousPage' => false, 'startCursor' => nil },
                         'nodes' => [review(501, 'carol', 'APPROVED', ago(300), 'lgtm')] }
        } }, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      elsif q.include?('p0: pullRequest(')
        [200, {}, details_for(req)]
      else
        [200, {}, @gql]
      end
    end
    events = run_watch
    assert_equal 0, @status, @err
    assert_equal 'CUR', before_seen, 'resumes from exactly the stored cursor'
    assert_equal(['gh:review:501'], events.map { |e| e['id'] })
    refute next_state.key?('resume')
    refute next_state['backlog']
  end

  def test_missing_details_is_a_failure
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, comments: [comment(201, 'alice', ago(30))])])
    @routes['POST /graphql'] = lambda do |req|
      if req.json['query'].include?('p0: pullRequest(')
        [200, {}, { 'data' => { 'repository' => nil, 'rateLimit' => { 'cost' => 1, 'remaining' => 1 } } }]
      else
        [200, {}, @gql]
      end
    end
    assert_empty run_watch
    assert_equal [2, "gh-watch: pull request details missing\n"], [@status, @err]
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_max_pages_is_a_failure
    write_state(base_state('etag' => @etag))
    @routes[/issues\?state=all&sort=updated&direction=asc/] = ->(_) { [200, {}, []] }
    @routes[%r{issues/comments\?}] = lambda do |_|
      [200, { 'Link' => "<#{server.base}/repos/acme/widgets/issues/comments?page=2>; rel=\"next\"" }, []]
    end
    run_watch('--jsonl', '--issues', 'on')
    assert_equal [2, "gh-watch: more than 20 pages from /repos/acme/widgets/issues/comments\n"], [@status, @err]
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  def test_pending_ci_bypass_expires_after_an_hour
    write_state(base_state('etag' => @etag,
                           'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'pending', 'head_at' => ago(3601) } }))
    run_watch
    assert_equal 0, @status, @err
    assert_empty server.graphql_requests
  end

  # ---- logins, reviews, errors ----------------------------------------------

  def test_me_is_case_insensitive
    write_state(base_state('me' => nil, 'prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, author: 'octocat', head: SHA_B, head_author: 'octocat',
                             reviews: [review(104, 'octocat', 'CHANGES_REQUESTED', ago(40))],
                             comments: [comment(201, 'alice', ago(30))])])
    ev = by_id(run_watch(env: { 'WATCHER_ME' => 'OctoCat' }))
    assert_equal 0, @status, @err
    refute ev.key?("gh:push:5:#{SHA_B[0, 12]}"), 'own push is skipped'
    assert_equal 'info', ev['gh:review:104']['kind']
    assert_equal 'act', ev['gh:comment:201']['kind'], 'still my PR'
  end

  def test_commented_review_wrapping_inline_comments_is_skipped
    write_state(base_state('prs' => { '5' => { 'head' => SHA_A, 'ci' => 'none' } }))
    @gql = graphql(open: [pr(number: 5, author: 'octocat',
                             reviews: [review(120, 'alice', 'COMMENTED', ago(40)),
                                       review(121, 'alice', 'COMMENTED', ago(30), 'overall: nice')],
                             threads: [thread(inline(310, 'alice', ago(40), 'a.rb', 'x', review: 120),
                                              inline(311, 'alice', ago(30), 'b.rb', 'y', review: 121))])])
    ev = by_id(run_watch)
    assert_equal %w[gh:inline:310 gh:inline:311 gh:review:121], ev.keys.sort
    assert_equal 'act', ev['gh:inline:310']['kind']
  end

  def test_unexpected_data_is_an_internal_error
    write_state(base_state)
    @gql = graphql(open: [pr(number: 5).merge('commits' => 'oops')])
    run_watch
    assert_equal [2, "gh-watch: internal error TypeError\n"], [@status, @err]
    refute File.exist?(File.join(@state_dir, 'state.json.next'))
  end

  # ---- id stability -------------------------------------------------------

  def test_ids_match_fixture
    fixture = File.readlines(File.expand_path('fixtures/gh-watch-ids.txt', __dir__), chomp: true)
                  .reject { |l| l.empty? || l.start_with?('#') }
    prs = { '5' => { 'head' => SHA_A, 'ci' => 'none', 'head_at' => ago(900) } }
    write_state(base_state('prs' => prs))
    @gql = graphql(open: [pr(number: 5, author: 'octocat', head: SHA_B, rollup: 'FAILURE', created: ago(100),
                             reviews: [review(234_442_896, 'alice', 'CHANGES_REQUESTED', ago(60))],
                             comments: [comment(1_234_567_890, 'bob', ago(50))],
                             threads: [thread(inline(987_654_321, 'carol', ago(40), 'a.rb', 'x'))])],
                   closed: [closed(number: 3, state: 'MERGED', closed_at: '2026-11-19T11:58:07Z'),
                            closed(number: 4, state: 'CLOSED', closed_at: '2026-11-19T11:57:00Z')])
    assert_equal fixture.sort, run_watch.map { |e| e['id'] }.sort
  end
end
