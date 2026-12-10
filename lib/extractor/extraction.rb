# frozen_string_literal: true
require 'json'
require 'os'
require 'mime/types'
require 'marcel'
require 'zip'
require 'zlib'
require 'ffi-libarchive'
require 'rubygems/package'
require 'config'
require 'logger'
require 'ruby-filemagic'
require 'open3'

require_relative 'extraction_status'
require_relative 'extraction_type'
require_relative 'peek_type'
require_relative 'error_type'
require_relative 'mime_type'

class Extraction

  attr_accessor :binary_name, :filesystem_path, :status, :peek_type, :peek_text, :id, :nested_items, :error, :mime_type
  ALLOWED_CHAR_NUM = 1024 * 8
  ALLOWED_DISPLAY_BYTES = ALLOWED_CHAR_NUM * 8
  GZIP_READ_SIZE = 1024 * 1024
  HEADER_READ_SIZE = 4096
  # Regular expression to parse TAR file listing lines
  TAR_LINE_REGEX = /\A
    (?<type>[d\-lcbps])
    (?<perms>[rwxstST\-]{9})[+@.]?\s+
    (?<identity>(?:\d+\s+[^\s\/]+\s+\S+|[^\s\/]+\/\S+|[^\s\/]+\s+\S+))\s+
    (?<size>\d+)\s+
    (?<mtime>(?:\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?)|(?:[A-Z][a-z]{2}\s+\d{1,2}\s+(?:\d{2}:\d{2}|\d{4})))\s+
    (?<rest>.+)
    \z/x

  STDOUT.sync = true
  LOGGER = Logger.new(STDOUT)
  def initialize(binary_name, filesystem_path, id, mime_type)
    @binary_name = binary_name
    @filesystem_path = filesystem_path
    @id = id
    @mime_type = mime_type
    @nested_items = []
    @error = []
  end

  def process
    begin
      features_extracted = extract_features
      if features_extracted
        @status = ExtractionStatus::SUCCESS
      else
        @status = ExtractionStatus::ERROR
      end
    rescue StandardError => error
      @status = ExtractionStatus::ERROR
      @peek_type = PeekType::NONE
      report_problem(error.message)
    ensure
      if @peek_text && @peek_text.encoding.name != 'UTF-8'
        begin
          @peek_text.encode('UTF-8')
        rescue Encoding::UndefinedConversionError
          @peek_text = nil
          @peek_type = PeekType::NONE
          report_problem('invalid encoding for peek text')
        rescue Exception => ex
          report_problem("invalid encoding and problem character: #{ex.class}, #{ex.message}")
        end
      end
    end
  end

  def report_problem(report)
    @error.push({"error_type" => ErrorType::EXTRACTION, "report" => report})
  end

  def extract_features
    mime_parts = @mime_type.split("/")
    subtype = mime_parts[1].downcase

    if MimeType::ZIP.include?(subtype)
      return extract_zip
    elsif MimeType::NON_ZIP_ARCHIVE.include?(subtype)
      return extract_archive
    elsif MimeType::GZIP.include?(subtype)
      return extract_gzip
    else
      return extract_default
    end
  end


  def mime_from_magic_bytes(header, entry_name)
    file_mime_response = Marcel::MimeType.for(StringIO.new(header), name: entry_name)

    if file_mime_response != 'application/octet-stream'
      file_mime_response
    else
      file_mime_response = mime_from_filename(entry_name)
      file_mime_response = file_mime_response || 'application/octet-stream'
    end
  end

  def mime_from_filename(filename)
    mime_type = MIME::Types.type_for(filename).first
    mime_guesses = mime_type.nil? ? nil : mime_type.content_type
    if mime_guesses.nil? || mime_guesses.empty?
      nil
    else
      mime_guesses
    end
  end

  def create_item(item_path, item_name, item_size, media_type, is_directory)
    item = {"item_name" => item_name, "item_path" => item_path, "item_size" => item_size, "media_type" => media_type,
            "is_directory" => is_directory}
    @nested_items.push(item)
  end

  def extract_zip
    begin
      LOGGER.info("Extracting zip file #{@binary_name}")
      entry_paths = []
      Zip::InputStream.open(@filesystem_path) do |zip_file|
        while (entry = zip_file.get_next_entry)
          if entry.name_safe?
            # Read ONLY the first 4 KB of the uncompressed entry into RAM
            header =  zip_file.read(HEADER_READ_SIZE) || ""
            entry_paths = extract_entry(entry, entry.name, header, entry_paths)
          end
        end
      end
      handle_entry_paths(entry_paths)
    rescue StandardError => ex
      error_message = ex.message
      deflate64_error = error_message.include?("Deflate64")
      if deflate64_error
        LOGGER.error("Deflate64 error detected, attempting to extract as archive")
        extract_archive_7z_cli
      else
        @status = ExtractionStatus::ERROR
        @peek_type = PeekType::NONE
        report_problem("problem extracting zip listing for task: #{ex.message}")
        raise ex
      end
    end
  end

  def extract_archive_7z_cli
    begin
        LOGGER.info("Extracting file with 7z CLI #{@binary_name}")
        entry_paths = []
        cmd = [
            '7z', 'l',
            '-slt',      # Show technical info as key = value pairs
            '-ba',       # Bare output (suppress banner & header/footer text)
            @filesystem_path
        ]

        stdout, stderr, status = Open3.capture3(*cmd)

        unless status.success?
            LOGGER.error("7z extraction failed: #{stderr.strip}")
            @status = ExtractionStatus::ERROR
            @peek_type = PeekType::NONE
            report_problem("problem extracting archive with CLI for task: #{stderr.strip}")
            raise "CLI execution failed (exit code #{status.exitstatus}): #{stderr.strip}"
        end
        entries = parse_cli_listing(stdout)

        entries.each do |entry|
            entry_name = entry['Path']
            entry_size = entry['Size'].to_i
            entry_paths = extract_cli_entry(entry_name, entry_size, entry_paths)
        end

        handle_entry_paths(entry_paths)
    rescue StandardError => ex
        @status = ExtractionStatus::ERROR
        @peek_type = PeekType::NONE
        report_problem("problem extracting archive with CLI for task: #{ex.message}")
        raise ex
    end
  end

  def parse_cli_listing(listing)
    entries = []
    current_entry = {}

    listing.each_line do |raw_line|
        line = raw_line.strip

        if line.empty?
        # Blank line marks the boundary between file entries
        unless current_entry.empty?
            entries << current_entry
            current_entry = {}
        end
        else
        # Key-value pairs are separated by ' = '
        key, value = line.split(' = ', 2)
        if key
            current_entry[key.strip] = value ? value.strip : ''
        end
        end
    end

    # Capture any remaining entry if listing didn't end with a trailing newline block
    entries << current_entry unless current_entry.empty?

    entries
  end

  def extract_cli_entry(entry_name, entry_size, entry_paths)
    entry_path = valid_entry_path(entry_name)
    if entry_path && !is_ds_store(entry_path) && !is_mac_thing(entry_path) && !is_mac_tar_thing(entry_path)
      entry_paths << entry_path
      if is_directory(entry_name)
          create_item(entry_path,
                      name_part(entry_path),
                      entry_size,
                      'directory',
                      true)
      else
          mime_guess = mime_from_filename(entry_name) ||
          'application/octet-stream'

          create_item(entry_path,
                      name_part(entry_path),
                      entry_size,
                      mime_guess,
                      false)
      end
    end
    entry_paths
  end

  def extract_archive
    begin
      LOGGER.info("Extracting archive file #{@binary_name}")
      entry_paths = []
      Archive.read_open_filename(@filesystem_path) do |ar|
        while entry = ar.next_header
          # Read ONLY the first 4 KB of the uncompressed entry into RAM
          header = ar.read_data(HEADER_READ_SIZE) || ""
          entry_paths = extract_entry(entry, entry.pathname, header, entry_paths)
        end
      end
      handle_entry_paths(entry_paths)
    rescue Archive::Error => e
      LOGGER.error("Archive Error: #{e}")
      @status = ExtractionStatus::ERROR
      @peek_type = PeekType::NONE
      report_problem("problem extracting archive listing for task #{@id}: #{e.message}")
      return false
    rescue StandardError => ex
      error_message = ex.message
      octal_string_error = error_message.include?("is not an octal string")
      if octal_string_error
        LOGGER.error("Encountered octal string error while extracting gzip file #{@binary_name}, attempting libarchive")
        @nested_items.slice!(initial_item_count..-1)
        extract_archive_tar_cli
      else
        LOGGER.error(ex)
        @status = ExtractionStatus::ERROR
        @peek_type = PeekType::NONE
        report_problem("problem extracting archive listing for task #{@id}: #{ex.message}")
        return false
      end
    end
  end

  def extract_gzip
    initial_item_count = @nested_items.length
    begin
      LOGGER.info("Extracting gzip file #{@binary_name}")
      entry_paths = []
      gzip_extract = Zlib::GzipReader.open(@filesystem_path)
      extracted_mime = FileMagic.new(FileMagic::MAGIC_MIME).buffer(gzip_extract.read(512).to_s)
      mime_parts = extracted_mime.split(";")[0].split("/")
      subtype = mime_parts[1].downcase
      gzip_extract.rewind
      if MimeType::TAR.include?(subtype)
        LOGGER.info("Processing tar gzip #{@binary_name}")
        extract_archive
        # begin
        #   tar_extract = Gem::Package::TarReader.new(gzip_extract)
        #   tar_extract.rewind # The extract has to be rewound after every iteration
        #   tar_extract.each do |entry|
        #     entry_paths = extract_entry(entry, entry.full_name, entry_paths)
        #   end

        # ensure
        #   tar_extract.close if tar_extract
        # end
      else
        LOGGER.info("Processing non tar gzip #{@binary_name}")
        entry_name = gzip_extract.orig_name
        entry_name = @binary_name.sub(/\.gz\z/i, '') if entry_name.nil? || entry_name.empty?
        entry_path = valid_entry_path(entry_name)
        if entry_path && !is_ds_store(entry_path) && !is_mac_thing(entry_path) && !is_mac_tar_thing(entry_path)
          entry_paths << entry_path
          gzip_extract.readpartial(GZIP_READ_SIZE) while !gzip_extract.eof?
          entry_size = gzip_extract.tell
          mime_guess = mime_from_filename(entry_name) || 'application/octet-stream'
          create_item(entry_path,
                      name_part(entry_path),
                      entry_size,
                      mime_guess,
                      false)
        end
        handle_entry_paths(entry_paths)
      end
    rescue StandardError => ex
      @status = ExtractionStatus::ERROR
      @peek_type = PeekType::NONE
      report_problem("problem extracting gzip listing for task #{@id}: #{ex.message}")
      return false
    end
  ensure
    gzip_extract.close if gzip_extract
  end

  ### TODO: TEST replacing this with call to extract_archive instead!
  def extract_archive_tar_cli
    begin
      LOGGER.info("Extracting file with TAR CLI #{@binary_name}")
      entry_paths = []
      cmd = [
          'tar',
          '-vtzf',
          @filesystem_path
      ]

      stdout, stderr, status = Open3.capture3(*cmd)

      unless status.success?
          LOGGER.error("TAR extraction failed: #{stderr.strip}")
          @status = ExtractionStatus::ERROR
          @peek_type = PeekType::NONE
          report_problem("problem extracting archive with CLI for task: #{stderr.strip}")
          raise "CLI execution failed (exit code #{status.exitstatus}): #{stderr.strip}"
      end
      entries = parse_tar_cli_listing(stdout)

      entries.each do |entry|
          entry_name = entry['Path']
          entry_size = entry['Size'].to_i
          entry_paths = extract_cli_entry(entry_name, entry_size, entry_paths)
      end

      handle_entry_paths(entry_paths)
    rescue StandardError => ex
        @status = ExtractionStatus::ERROR
        @peek_type = PeekType::NONE
        report_problem("problem extracting archive with CLI for task: #{ex.message}")
        raise ex
    end
  end

  def parse_tar_cli_listing(stdout)
    entries = []
    stdout.each_line do |line|
      line.chomp!
      match = TAR_LINE_REGEX.match(line)
      next unless match
      
      path, _link_target = split_path_and_link(match[:type], match[:rest])
      
      entries << {
        'Path' => path,
        'Size' => match[:size]
      }
    end
    entries
  end

  def split_path_and_link(type, rest)
    if type == 'l' && rest.include?(' -> ')
        rest.split(' -> ', 2)
    elsif rest.include?(' link to ')
        rest.split(' link to ', 2)
    else
        [rest, nil]
    end
  end

  def extract_entry(entry, entry_name, header, entry_paths)
    entry_path = valid_entry_path(entry_name)
    if entry_path && !is_ds_store(entry_path) && !is_mac_thing(entry_path) && !is_mac_tar_thing(entry_path)
      entry_paths << entry_path
      if entry.directory? || is_directory(entry_name)
        create_item(entry_path,
                    name_part(entry_path),
                    entry.size,
                    'directory',
                    true)
      else
        mime_guess = mime_from_magic_bytes(header, entry_name) || 'application/octet-stream'
        # mime_guess = mime_from_filename(entry_name) || 'application/octet-stream'

        create_item(entry_path,
                    name_part(entry_path),
                    entry.size,
                    mime_guess,
                    false)
      end
    end
    entry_paths
  end

  def handle_entry_paths(entry_paths)
    if entry_paths.length > 0
      @peek_type = PeekType::LISTING
      @peek_text = entry_paths_arr_to_html(entry_paths)
      return true
    else
      @peek_type = PeekType::NONE
      report_problem("no items found for archive listing for task #{@id}")
      return false
    end
  end

  def extract_default
    LOGGER.info("Default extraction for #{@binary_name}")
    begin
      @peek_type = PeekType::NONE
      return true
    rescue StandardError => ex
      @status = ExtractionStatus::ERROR
      @peek_type = PeekType::NONE
      report_problem("problem creating default peek for task #{@id}: #{ex}")
      return false
    end
  end

  def valid_entry_path(entry_path)
    if ends_in_slash(entry_path)
      return entry_path[0...-1]
    elsif entry_path.length > 0
      return entry_path
    end
  end

  def is_directory(path)
    File.directory?(path) || (ends_in_slash(path) && !is_ds_store(path) && !is_mac_thing(path))
  end

  def is_mac_thing(path)
    entry_parts = path.split('/')
    entry_parts.include?('__MACOSX')
  end

  def is_mac_tar_thing(path)
    entry_parts = path.split('/')
    entry_parts[-1].chars.first(2).join == '._' || entry_parts.include?('PaxHeader') || entry_parts.include?('@LongLink')
  end

  def ends_in_slash(path)
    return path[-1] == '/' || path[-1] =='\\'
  end

  def is_ds_store(path)
    name_part(path).strip() == '.DS_Store'
  end

  def name_part(path)
    valid_path = valid_entry_path(path)
    if valid_path
      entry_parts = valid_path.split('/')
      if entry_parts.length > 1
        entry_parts[-1]
      else
        valid_path
      end
    end
  end

  def entry_paths_arr_to_html(entry_paths)
    beginning_string = '<span class="glyphicon glyphicon-folder-open"></span> '

    return_string = +beginning_string

    return_string << @binary_name

    entry_paths.each do |entry_path|

      if !(entry_path.include? '__MACOSX') && !(entry_path.include? '.DS_Store')

        name_arr = entry_path.split("/")

        name_arr.length.times do
          return_string << '<div class="indent">'
        end

        if entry_path[-1] == "/" # means directory
          return_string << '<span class="glyphicon glyphicon-folder-open"></span> '

        else
          return_string << '<span class="glyphicon glyphicon-file"></span> '
        end

        return_string << name_arr.last
        name_arr.length.times do
          return_string << "</div>"
        end
      end

    end

    return return_string.gsub("\"", "'")

  end

end
