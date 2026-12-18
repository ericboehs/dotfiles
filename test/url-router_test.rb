# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"

class UrlRouterTest < Minitest::Test
  REPO_ROOT = File.expand_path("..", __dir__)
  BINARY = File.join(ENV.fetch("HOME"), "Applications/URL Router.app/Contents/MacOS/url-router")
  CONFIG = File.join(REPO_ROOT, ".config/url-router/rules.txt")
  OPEN_ON_REMOTE = File.join(REPO_ROOT, "bin/open-on-remote")

  def match(url, config: CONFIG)
    skip "URL Router.app not built (run bin/build-url-router)" unless File.executable?(BINARY)

    out, err, st = Open3.capture3(BINARY, "--match", "--config", config, url)
    assert st.success?, "url-router --match failed: #{err}"
    out.strip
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

    out, err, st = Open3.capture3(BINARY, "--rewrite-msteams", meet)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/meet/260315734540902?p=sameGwZC7odkKDwrYG", out.strip

    out, err, st = Open3.capture3(BINARY, "--rewrite-msteams", launcher)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/l/meetup-join/19:abc@thread.v2/0", out.strip

    out, err, st = Open3.capture3(BINARY, "--rewrite-msteams", chat)
    assert st.success?, err
    assert_equal "msteams://teams.microsoft.com/l/chat/19%3Ameeting_NTQyY2RlM2MtYjllNC00MGIwLTg1ODktNDljOTNhYzVhNjQx%40thread.v2/conversations?context=%7B%22contextType%22%3A%22chat%22%7D", out.strip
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
      out, err, st = Open3.capture3(BINARY, "--remote-host", "--config", cfg)
      assert st.success?, err
      assert_equal "work-mac", out.strip

      assert_equal "local", match("https://public.internal.test/a", config: cfg)
      assert_equal "remote", match("https://secret.internal.test/a", config: cfg)
      assert_equal "remote", match("https://deep.sub.internal.test/a", config: cfg)
      assert_equal "local", match("https://internal.test/a", config: cfg)
      assert_equal "remote", match("https://EXACT.EXAMPLE.ORG/x", config: cfg)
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
end
