# frozen_string_literal: true

# Tests for bin/maildir-uid-heal. Run: ruby test/maildir-uid-heal_test.rb

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'

SCRIPT = File.expand_path('../bin/maildir-uid-heal', __dir__)
load SCRIPT

class MaildirUidHealTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def folder(name)
    path = File.join(@root, name)
    %w[cur new tmp].each { FileUtils.mkdir_p(File.join(path, _1)) }
    path
  end

  def put(folder, sub, name)
    File.write(File.join(folder, sub, name), "Subject: #{name}\n\nbody\n")
  end

  def names(folder)
    %w[cur new].flat_map { |sub| Dir.children(File.join(folder, sub)).map { "#{sub}/#{_1}" } }.sort
  end

  def test_every_file_sharing_a_uid_loses_it
    archive = folder('personal/Archive')
    put(archive, 'cur', '1772256578.58465_3503.e14,U=3485:2,S')
    put(archive, 'cur', '1797186825.15361_1.e14,U=3485:2,')
    put(archive, 'new', '1797186900.1_1.e14,U=3486:2,')
    renames = MaildirUidHeal.run(@root)
    assert_equal 2, renames.size
    assert_equal ['cur/1772256578.58465_3503.e14:2,S', 'cur/1797186825.15361_1.e14:2,',
                  'new/1797186900.1_1.e14,U=3486:2,'], names(archive)
  end

  def test_duplicates_across_cur_and_new_and_three_of_a_kind
    inbox = folder('work/INBOX')
    put(inbox, 'new', '300.x,U=7:2,')
    put(inbox, 'cur', '100.x,U=7:2,S')
    put(inbox, 'cur', '200.x,U=7:2,')
    MaildirUidHeal.run(@root)
    assert_equal ['cur/100.x:2,S', 'cur/200.x:2,', 'new/300.x:2,'], names(inbox)
  end

  def test_the_same_uid_in_different_folders_is_left_alone
    a = folder('personal/INBOX')
    b = folder('personal/Archive')
    put(a, 'cur', '100.x,U=9:2,')
    put(b, 'cur', '200.x,U=9:2,')
    assert_empty MaildirUidHeal.run(@root)
    assert_equal ['cur/100.x,U=9:2,'], names(a)
    assert_equal ['cur/200.x,U=9:2,'], names(b)
  end

  def test_files_without_a_uid_and_dry_runs_change_nothing
    box = folder('personal/Sent')
    put(box, 'cur', '100.x:2,S')
    put(box, 'cur', '200.x:2,S')
    put(box, 'cur', '300.x,U=4:2,')
    put(box, 'cur', '400.x,U=4:2,')
    assert_equal 2, MaildirUidHeal.heal(box, dry: true).size
    assert_equal ['cur/100.x:2,S', 'cur/200.x:2,S', 'cur/300.x,U=4:2,', 'cur/400.x,U=4:2,'], names(box)
  end

  def test_the_cli_prints_each_rename_and_exits_zero
    box = folder('personal/Archive')
    put(box, 'cur', '100.x,U=1:2,')
    put(box, 'cur', '200.x,U=1:2,')
    out, status = Open3.capture2e('ruby', SCRIPT, @root)
    assert status.success?
    assert_equal "maildir-uid-heal: personal/Archive/cur/100.x,U=1:2, -> 100.x:2,\n" \
                 "maildir-uid-heal: personal/Archive/cur/200.x,U=1:2, -> 200.x:2,\n", out
  end
  def test_an_older_moved_file_does_not_take_the_uid_from_the_real_owner
    archive = folder('personal/Archive')
    put(archive, 'cur', '1700000000.1_1.e14,U=50:2,S')
    put(archive, 'cur', '1800000000.1_1.e14,U=50:2,S')
    MaildirUidHeal.run(@root)
    assert_equal ['cur/1700000000.1_1.e14:2,S', 'cur/1800000000.1_1.e14:2,S'], names(archive)
  end

  def test_a_file_that_vanishes_mid_scan_is_skipped
    box = folder('personal/Archive')
    put(box, 'cur', '100.x,U=2:2,')
    put(box, 'cur', '200.x,U=2:2,')
    gone = File.join(box, 'cur', '100.x,U=2:2,')
    real = File.method(:rename)
    File.define_singleton_method(:rename) { |from, to| from == gone ? raise(Errno::ENOENT, from) : real.call(from, to) }
    assert_equal [[File.join(box, 'cur', '200.x,U=2:2,'), File.join(box, 'cur', '200.x:2,')]], MaildirUidHeal.heal(box)
  ensure
    File.define_singleton_method(:rename, real) if real
  end
end
