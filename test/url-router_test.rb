# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"

class UrlRouterTest < Minitest::Test
  REPO_ROOT = File.expand_path("..", __dir__)
  BINARY = File.join(ENV.fetch("HOME"), "Applications/URL Router.app/Contents/MacOS/url-router")
  CONFIG = File.join(REPO_ROOT, ".config/url-router/gfe-hosts.txt")
  OPEN_ON_GFE = File.join(REPO_ROOT, "bin/open-on-gfe")

  def match(url, config: CONFIG)
    skip "URL Router.app not built (run bin/build-url-router)" unless File.executable?(BINARY)

    out, err, st = Open3.capture3(BINARY, "--match", "--config", config, url)
    assert st.success?, "url-router --match failed: #{err}"
    out.strip
  end

  def test_routes_va_sharepoint_and_internal_va_to_gfe
    sharepoint = "https://dvagov.sharepoint.com/:w:/r/sites/EEResponseTeam/_layouts/15/Doc.aspx?sourcedoc=%7B4C69532E-3554-4956-A43A-ED1C4471925A%7D&file=ContainerizationPhase2_EI_Milestones_20261207%20Copy.docx&action=default&mobileredirect=true&wdwpf=doclib-c"
    assert_equal "gfe", match(sharepoint)
    assert_equal "gfe", match("https://yourit.va.gov/va?id=sc_cat_item")
    assert_equal "gfe", match("https://vicbdc.prod.va.gov/admin")
    assert_equal "gfe", match("https://hrt424.dynatrace-managed.com/e/abc#problems")
    assert_equal "gfe", match("https://outlook.office365.com/owa/?ItemID=abc")
    assert_equal "gfe", match("https://teams.microsoft.com/meet/260315734540902")
  end

  def test_keeps_public_va_ghe_and_general_web_local
    assert_equal "local", match("https://www.va.gov/records/")
    assert_equal "local", match("https://va.gov/")
    assert_equal "local", match("https://api.va.gov/services")
    assert_equal "local", match("https://va.ghe.com/software/eert-ifams/pull/20")
    assert_equal "local", match("https://github.com/ericboehs/dotfiles")
    assert_equal "local", match("https://news.ycombinator.com/item?id=123")
  end

  def test_custom_config_first_match_wins_and_comments
    Dir.mktmpdir do |dir|
      cfg = File.join(dir, "hosts.txt")
      File.write(cfg, <<~TXT)
        # comment line
        !public.internal.test   # inline comment
        *.internal.test
        exact.example.org
      TXT
      assert_equal "local", match("https://public.internal.test/a", config: cfg)
      assert_equal "gfe", match("https://secret.internal.test/a", config: cfg)
      assert_equal "gfe", match("https://deep.sub.internal.test/a", config: cfg)
      assert_equal "local", match("https://internal.test/a", config: cfg)
      assert_equal "gfe", match("https://EXACT.EXAMPLE.ORG/x", config: cfg)
    end
  end

  def test_open_on_gfe_rejects_non_http_schemes
    _out, err, st = Open3.capture3(OPEN_ON_GFE, "file:///etc/passwd")
    refute st.success?
    assert_includes err, "invalid URL"

    _out, err, st = Open3.capture3(OPEN_ON_GFE, "javascript:alert(1)")
    refute st.success?
    assert_includes err, "invalid URL"
  end
end
