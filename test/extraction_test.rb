# frozen_string_literal: true
require_relative 'test_helper'
require 'tmpdir'

class TestExtraction < Minitest::Test
  Config.load_and_set_settings(Config.setting_files("#{ENV['RUBY_HOME']}/config", 'test'))
  def setup
    binary_name = 'test-binary'
    web_id = 'test-id-123'
    storage_path = "#{ENV['RUBY_HOME']}/test/test.zip"
    mime_type = 'application/zip'
    @extraction = Extraction.new(binary_name, storage_path, web_id, mime_type)
  end

  def test_process
    # setup
    @extraction.binary_name = 'medusa-demo-main.tar.gz'
    @extraction.filesystem_path = "/mnt/medusa-demo-main/medusa-demo-main.tar.gz"
    @extraction.id = 'test-process'
    @extraction.mime_type = 'application/gzip'

    # test
    @extraction.process

    # verify
    assert_equal(ExtractionStatus::SUCCESS, @extraction.status)
    assert_equal(PeekType::LISTING, @extraction.peek_type)
  end

  def test_process_reports_unconvertible_peek_text
    @extraction.peek_text = "\xff".b
    @extraction.peek_type = PeekType::LISTING
    @extraction.expects(:extract_features).returns(true)

    @extraction.process

    assert_nil(@extraction.peek_text)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert_includes(@extraction.error, {'error_type' => ErrorType::EXTRACTION, 'report' => 'invalid encoding for peek text'})
  end

  def test_process_reports_invalid_byte_sequence_in_peek_text
    @extraction.peek_text = "\xff".dup.force_encoding(Encoding::US_ASCII)
    @extraction.peek_type = PeekType::LISTING
    @extraction.expects(:extract_features).returns(true)

    @extraction.process

    assert_equal(PeekType::LISTING, @extraction.peek_type)
    assert(@extraction.error.any? { |error| error['report'].include?('Encoding::InvalidByteSequenceError') })
  end

  def test_report_problem
    # setup
    report = 'Test report'

    # test
    @extraction.report_problem(report)

    # verify
    error = @extraction.error
    assert_equal(true, error.include?({'error_type' => ErrorType::EXTRACTION, 'report' => report}))
  end

  def test_mime_from_filename_zip
    # setup
    zip_filename = 'test.zip'

    # test
    zip_mime = @extraction.mime_from_filename(zip_filename)

    # verify
    assert_equal('application/zip', zip_mime)
  end

  def test_mime_from_magic_bytes
    # setup
    zip_filename = 'test.zip'
    magic_bytes = "\x50\x4B\x03\x04" # PK.. (ZIP file signature)

    # test
    mime = @extraction.mime_from_magic_bytes(magic_bytes, zip_filename)

    # verify
    assert_equal('application/zip', mime)
  end

    def test_mime_from_magic_bytes_defaults_to_filename
    # setup
    zip_filename = 'test.gz'
    magic_bytes = "\x1F\x8B" # GZIP file signature
    Marcel::MimeType.expects(:for).with(instance_of(StringIO), name: zip_filename).returns('application/octet-stream')
    # Marcel::MimeType.for(StringIO.new(header), name: entry_name)

    # test
    mime = @extraction.mime_from_magic_bytes(magic_bytes, zip_filename)

    # verify
    assert_equal('application/gzip', mime)
  end

  def test_extract_features_gzip_non_tar
    # setup
    @extraction.binary_name = 'med-main-test.txt.gz'
    @extraction.filesystem_path = '/mnt/medusa-main/med-main-test.txt.gz'
    @extraction.id = 'test-features-gzip-non-tar'
    @extraction.mime_type = 'application/gzip'

    # test
    @extraction.extract_features

    # verify
    assert_equal(PeekType::LISTING, @extraction.peek_type)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> med-main-test.txt.gz<div class='indent'><span class='glyphicon glyphicon-file'></span> med-main-test.txt</div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
  end

  def test_extract_features_zip
    # setup
    @extraction.binary_name = 'databank-main-demo.zip'
    @extraction.filesystem_path = "/mnt/databank-demo-main/databank-main-demo.zip"
    @extraction.id = 'test-extract-zip'
    @extraction.mime_type = 'application/zip'

    # test
    @extraction.extract_features

    # verify
    assert_equal(PeekType::LISTING, @extraction.peek_type)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> databank-main-demo.zip<div class='indent'><span class='glyphicon glyphicon-file'></span> idb</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test.txt</div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
  end

  def test_extract_features_default
    # setup
    @extraction.binary_name = 'test'
    @extraction.filesystem_path = "#{ENV['RUBY_HOME']}/test"
    @extraction.id = 'test-features-default'
    @extraction.mime_type = 'application/directory'

    # test
    @extraction.extract_features

    # verify
    assert_equal(PeekType::NONE, @extraction.peek_type)
  end

  def test_mime_from_filename
    # setup
    zip_filename = 'test.zip'

    # test
    zip_mime = @extraction.mime_from_filename(zip_filename)

    # verify
    assert_equal('application/zip', zip_mime)
  end

  def test_create_item
    # setup
    item_path = 'test/item/path/thing'
    item_name = 'thing'
    item_size = 123
    media_type = 'directory'
    is_directory = true

    # test
    @extraction.create_item(item_path, item_name, item_size, media_type, is_directory)

    # verify
    nested_items = @extraction.nested_items
    assert(nested_items.include?({'item_name' => item_name, 'item_path' => item_path, 'item_size' => item_size,
                                  'media_type' => media_type, 'is_directory' => is_directory}))
  end

  def test_extract_zip_retry_with_cli
    Zip::InputStream.expects(:open).with(@extraction.filesystem_path).once.raises(StandardError, 'Deflate64 is not supported')
    @extraction.expects(:extract_archive_7z_cli).once.returns(true)

    assert_equal(true, @extraction.extract_zip)
  end

  def test_extract_archive_7z_cli
    # setup
    @extraction.binary_name = 'databank-main-demo-deflate-64.zip'
    @extraction.filesystem_path = "/mnt/databank-demo-main/databank-main-demo-deflate-64.zip"
    @extraction.id = 'test-extract-zip-retry-with-cli'
    @extraction.mime_type = 'application/zip'
    # test
    @extraction.extract_archive_7z_cli

    # verify
    assert_equal(PeekType::LISTING, @extraction.peek_type)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> databank-main-demo-deflate-64.zip<div class='indent'><span class='glyphicon glyphicon-file'></span> idb</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test.txt</div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
  end

  def test_extract_archive_7z_cli_reports_nonzero_exit
    status = mock('7z status')
    status.expects(:success?).returns(false)
    status.expects(:exitstatus).returns(2)
    Open3.expects(:capture3).with('7z', 'l', '-slt', '-ba', @extraction.filesystem_path)
         .returns(['', 'corrupt archive', status])

    error = assert_raises(RuntimeError) { @extraction.extract_archive_7z_cli }

    assert_includes(error.message, 'exit code 2')
    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.any? { |entry| entry['report'].include?('corrupt archive') })
  end

  def test_extract_archive_tar_cli_reports_nonzero_exit
    status = mock('tar status')
    status.expects(:success?).returns(false)
    status.expects(:exitstatus).returns(2)
    Open3.expects(:capture3).with('tar', '-vtzf', @extraction.filesystem_path)
         .returns(['', 'invalid tar archive', status])

    error = assert_raises(RuntimeError) { @extraction.extract_archive_tar_cli }

    assert_includes(error.message, 'exit code 2')
    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.any? { |entry| entry['report'].include?('invalid tar archive') })
  end

  def test_extract_archive_cli_reports_missing_executable
    Open3.expects(:capture3).with('7z', 'l', '-slt', '-ba', @extraction.filesystem_path)
         .raises(Errno::ENOENT, '7z')

    assert_raises(Errno::ENOENT) { @extraction.extract_archive_7z_cli }
    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.any? { |entry| entry['report'].include?('7z') })
  end

  def test_extract_archive_reports_libarchive_error
    Archive.expects(:read_open_filename).with(@extraction.filesystem_path)
           .raises(Archive::Error, 'corrupt archive')

    assert_equal(false, @extraction.extract_archive)
    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.any? { |entry| entry['report'].include?('corrupt archive') })
  end

  def test_extract_archive_reports_other_read_error
    Archive.expects(:read_open_filename).with(@extraction.filesystem_path)
           .raises(Errno::EIO)

    assert_equal(false, @extraction.extract_archive)
    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.any? { |entry| entry['report'].include?('Input/output error') })
  end

  def test_zip_read_error_is_reported_without_retry
    Zip::InputStream.expects(:open).once.raises(Errno::EIO)
    @extraction.process

    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert(@extraction.error.any? { |error| error['report'].include?('Input/output error') })
  end

  def test_archive_listings_do_not_write_entries
    %w[test.zip test.tar test.tgz test.txt.gz].each do |filename|
      Dir.mktmpdir do |dir|
        source = File.join(dir, filename)
        FileUtils.cp(File.join(ENV['RUBY_HOME'], 'test', filename), source)
        type = filename.end_with?('.zip') ? 'application/zip' :
          (filename.end_with?('.tar') ? 'application/x-tar' : 'application/gzip')
        extraction = Extraction.new(filename, source, filename, type)

        extraction.process

        assert_equal(ExtractionStatus::SUCCESS, extraction.status, extraction.error.inspect)
        assert_equal(['test.txt'], extraction.nested_items.map { |item| item['item_path'] })
        assert_equal(['text/plain'], extraction.nested_items.map { |item| item['media_type'] })
        assert_equal([filename], Dir.children(dir))
      end
    end
  end

  def test_gzip_without_original_name_uses_filename_and_bounded_reads
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'binary.gz')
      Zlib::GzipWriter.open(path) { |gz| gz.write('x' * (Extraction::GZIP_READ_SIZE + 1)) }
      extraction = Extraction.new('binary.gz', path, 'gzip', 'application/gzip')

      extraction.process

      assert_equal(ExtractionStatus::SUCCESS, extraction.status, extraction.error.inspect)
      assert_equal('binary', extraction.nested_items.first['item_path'])
      assert_equal(Extraction::GZIP_READ_SIZE + 1, extraction.nested_items.first['item_size'])
      assert_equal('application/octet-stream', extraction.nested_items.first['media_type'])
      assert_equal(['binary.gz'], Dir.children(dir))
    end
  end

  def test_tar_gzip_skips_large_entry_and_lists_following_entry
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'archive.tar.gz')
      Zlib::GzipWriter.open(path) do |gzip|
        Gem::Package::TarWriter.new(gzip) do |tar|
          content = 'x' * (Extraction::GZIP_READ_SIZE + 1)
          tar.add_file_simple('large.bin', 0o644, content.bytesize) { |file| file.write(content) }
          tar.add_file_simple('next.txt', 0o644, 4) { |file| file.write('next') }
        end
      end
      extraction = Extraction.new('archive.tar.gz', path, 'tar-gzip', 'application/gzip')

      extraction.process

      assert_equal(ExtractionStatus::SUCCESS, extraction.status, extraction.error.inspect)
      assert_equal(['large.bin', 'next.txt'], extraction.nested_items.map { |item| item['item_path'] })
      assert_equal([Extraction::GZIP_READ_SIZE + 1, 4], extraction.nested_items.map { |item| item['item_size'] })
      assert_equal(['archive.tar.gz'], Dir.children(dir))
    end
  end

  def test_empty_zip_reports_error
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'empty.zip')
      Zip::OutputStream.open(path) {}
      extraction = Extraction.new('empty.zip', path, 'empty', 'application/zip')

      extraction.process

      assert_equal(ExtractionStatus::ERROR, extraction.status)
      assert_equal(PeekType::NONE, extraction.peek_type)
      assert(extraction.error.any? { |error| error['report'].include?('no items found') })
    end
  end

  def test_missing_gzip_is_reported
    @extraction.filesystem_path = '/nonexistent/archive.gz'
    @extraction.mime_type = 'application/gzip'

    @extraction.process

    assert_equal(ExtractionStatus::ERROR, @extraction.status)
    assert(@extraction.error.any? { |error| error['report'].include?('problem extracting gzip') })
  end

  # def test_tar_gzip_with_invalid_octal_header_uses_libarchive
  #   @extraction.binary_name = 'test.tgz'
  #   @extraction.filesystem_path = "/mnt/medusa-demo-main/medusa-demo-main.tar.gz"
  #   @extraction.mime_type = 'application/gzip'
  #   Gem::Package::TarReader.expects(:new).raises(Gem::Package::TarInvalidError, 'is not an octal string')

  #   @extraction.process

  #   assert_equal(ExtractionStatus::SUCCESS, @extraction.status, @extraction.error.inspect)
  #   assert_equal(['med', 'med/med-demo-test-two.txt', 'med-demo-test.txt'], @extraction.nested_items.map { |item| item['item_path'] })
  # end

  def test_parse_cli_listing
    # setup
    listing = <<~LISTING
      Path = test.zip
      Size = 123

      Path = test = .rar
      Size = 456
    LISTING

    # test
    entries = @extraction.parse_cli_listing(listing)

    # verify
    assert_equal(2, entries.size)
    assert_equal('test.zip', entries[0]['Path'])
    assert_equal('123', entries[0]['Size'])
    assert_equal('test = .rar', entries[1]['Path'])
    assert_equal('456', entries[1]['Size'])
  end

  def test_extract_cli_entry
    # setup
    entry_name = "#{ENV['RUBY_HOME']}/bin/set-test-vars.rb"
    entry_size = 123
    entry_paths = []

    # test
    result_paths = @extraction.extract_cli_entry(entry_name, entry_size, entry_paths)

    # verify
    assert(result_paths.include?(entry_name))
  end

  def test_extract_archive
    # setup
    @extraction.binary_name = 'databank-main.tar'
    @extraction.filesystem_path = "/mnt/databank-main/databank-main.tar"
    @extraction.id = 'test-tar'
    @extraction.mime_type = 'application/x-tar'
    @extraction.peek_type = nil

    # test
    @extraction.extract_archive

    # verify
    assert_equal(PeekType::LISTING, @extraction.peek_type)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> databank-main.tar<div class='indent'><span class='glyphicon glyphicon-file'></span> idb</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-main-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-main-test.txt</div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
    assert_equal(['idb', 'idb/idb-main-test-two.txt', 'idb-main-test.txt'], @extraction.nested_items.map { |item| item['item_path'] })
  end

  def test_extract_gzip_tar
    # setup
    @extraction.binary_name = 'medusa-demo-main.tar.gz'
    @extraction.filesystem_path = "/mnt/medusa-demo-main/medusa-demo-main.tar.gz"
    @extraction.id = 'test-extract-gzip'
    @extraction.mime_type = 'application/gzip'

    # test
    @extraction.extract_gzip

    # verify
    assert_equal(PeekType::LISTING, @extraction.peek_type)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> medusa-demo-main.tar.gz<div class='indent'><span class='glyphicon glyphicon-file'></span> med</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> med-demo-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> med-demo-test.txt</div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
  end


  def test_extract_entry
    # setup
    mock_entry = mock()
    entry_name = "/mnt/medusa-main/med-main-test-depr.sit"
    mock_entry.expects(:directory?).returns(false)
    mock_entry.expects(:size).returns(123)
    mock_entry.expects(:extract).never
    header = File.binread(entry_name, 4096)

    # test
    entry_paths = @extraction.extract_entry(mock_entry, entry_name, header, [])

    # verify
    puts "Entry paths: #{entry_paths}"
    puts "Entry: #{entry_name}"
    puts "Nested items: #{@extraction.nested_items}"
    assert(entry_paths.include?(entry_name))
    expect_item = {'item_name' => 'med-main-test-depr.sit', 'item_path' => entry_name, 'item_size' => 123,
                   'media_type' => 'application/x-stuffit', 'is_directory' => false}
    assert(@extraction.nested_items.include?(expect_item))

  end

  def test_handle_entry_paths
    # setup
    entry_paths = ['test/path']

    # test
    resp = @extraction.handle_entry_paths(entry_paths)

    # verify
    assert(resp)
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> test-binary<div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> path</div></div>"
    assert_equal(exp_peek_text, @extraction.peek_text)
    assert_equal(PeekType::LISTING, @extraction.peek_type)
  end

  def test_handle_entry_paths_empty
    # setup
    entry_paths = []

    # test
    resp = @extraction.handle_entry_paths(entry_paths)

    # verify
    assert_equal(false, resp)
    assert_equal(PeekType::NONE, @extraction.peek_type)
    assert(@extraction.error.include?({'error_type' => ErrorType::EXTRACTION,
                                       'report' => "no items found for archive listing for task #{@extraction.id}"}))
  end

  def test_extract_default
    # test
    @extraction.extract_default
    # verify
    peek_type = @extraction.peek_type
    assert_equal(PeekType::NONE, peek_type)
  end

  def test_valid_entry_path
    # setup
    valid_path = 'test/path'
    invalid_path = ""

    # test
    path = @extraction.valid_entry_path(valid_path)
    path_slash = @extraction.valid_entry_path("#{valid_path}/")
    path_nil = @extraction.valid_entry_path(invalid_path)

    # verify
    assert_equal(valid_path, path)
    assert_equal(valid_path, path_slash)
    assert_nil(path_nil)
  end

  def test_is_directory
    # setup
    ruby_home = ENV['RUBY_HOME']
    object_path = 'test/path'
    slash_path = 'test/path/'
    mac_path = 'this/is/a/mac/._path'
    ds_store_path = 'test/path/.DS_Store'

    # test
    ruby_home_dir = @extraction.is_directory(ruby_home)
    object_path_dir = @extraction.is_directory(object_path)
    slash_path_dir = @extraction.is_directory(slash_path)
    mac_path_dir = @extraction.is_directory(mac_path)
    ds_store_path_dir = @extraction.is_directory(ds_store_path)

    # verify
    assert_equal(true, ruby_home_dir)
    assert_equal(true, slash_path_dir)
    assert_equal(false, object_path_dir)
    assert_equal(false, mac_path_dir)
    assert_equal(false, ds_store_path_dir)
  end

  def test_is_mac_thing
    # setup
    mac_path = 'this/is/a/mac/path/__MACOSX'
    path = 'this/is/not/a/mac/path'
    # test
    mac = @extraction.is_mac_thing(mac_path)
    not_mac = @extraction.is_mac_thing(path)
    # verify
    assert_equal(true, mac)
    assert_equal(false, not_mac)
  end

  def test_is_mac_tar_thing
    # setup
    mac_path = 'this/is/a/mac/._path'
    paxheader_mac_path = 'PaxHeader/this/is/a/mac/path'
    longlink_mac_path = 'this/is/a/mac/path/@LongLink'
    path = 'this/is/not/a/mac/path'
    # test
    mac_underscore = @extraction.is_mac_tar_thing(mac_path)
    mac_paxheader = @extraction.is_mac_tar_thing(paxheader_mac_path)
    mac_longlink = @extraction.is_mac_tar_thing(longlink_mac_path)
    not_mac = @extraction.is_mac_tar_thing(path)
    # verify
    assert_equal(true, mac_underscore)
    assert_equal(true, mac_paxheader)
    assert_equal(true, mac_longlink)
    assert_equal(false, not_mac)
  end

  def test_ends_in_slash
    # setup
    path_ends_in_slash = 'test/path/'
    path_does_not_end_in_slash = 'test/path'

    # test
    ends_in_slash = @extraction.ends_in_slash(path_ends_in_slash)
    does_not_end_in_slash = @extraction.ends_in_slash(path_does_not_end_in_slash)

    # verify
    assert_equal(true, ends_in_slash)
    assert_equal(false, does_not_end_in_slash)
  end

  def test_is_ds_store
    # setup
    ds_store_path = 'test/path/.DS_Store'
    path = 'test/path'

    # test
    ds_store = @extraction.is_ds_store(ds_store_path)
    not_ds_store = @extraction.is_ds_store(path)

    # verify
    assert_equal(true, ds_store)
    assert_equal(false, not_ds_store)
  end

  def test_name_part
    # setup
    path = 'test/path'
    name = 'test'
    invalid_path = ""

    # test
    path_name = @extraction.name_part(path)
    test_name = @extraction.name_part(name)
    invalid_name = @extraction.name_part(invalid_path)

    # verify
    assert_equal('path', path_name)
    assert_equal('test', test_name)
    assert_nil(invalid_name)
  end

  def test_entry_paths_arr_to_html
    # setup
    entry_paths = ['test/path']

    # test
    return_string = @extraction.entry_paths_arr_to_html(entry_paths)

    # verify
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> test-binary<div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> path</div></div>"
    assert_equal(exp_peek_text, return_string)
  end
end
