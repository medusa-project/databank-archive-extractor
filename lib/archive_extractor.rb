# frozen_string_literal: true
require 'aws-sdk-dynamodb'
require 'aws-sdk-sqs'
require 'aws-sdk-s3'
require 'fileutils'
require 'json'
require 'config'
require 'logger'


require_relative 'extractor/extraction'
require_relative 'extractor/extraction_status'
require_relative 'extractor/error_type'

class ArchiveExtractor
  attr_accessor :s3_client, :sqs, :dynamodb_client, :ecs_client, :bucket_name, :object_key, :binary_name, :web_id, :mime_type, :extraction, :error, :filesystem_path
  Config.load_and_set_settings(Config.setting_files("#{ENV['RUBY_HOME']}/config", ENV['RUBY_ENV']))
  STDOUT.sync = true
  LOGGER = Logger.new(STDOUT)
  GIGABYTE = 2**30

  def initialize(bucket_name, object_key, binary_name, web_id, mime_type, sqs, s3_client, dynamodb_client, ecs_client)
    @bucket_name = bucket_name
    @object_key = object_key
    @binary_name = binary_name
    @web_id = web_id
    @mime_type = mime_type
    @sqs = sqs
    @s3_client = s3_client
    @dynamodb_client = dynamodb_client
    @ecs_client = ecs_client
    @error = []
  end

  def extract
    begin
      total_time_start = Time.now
      LOGGER.info("Bucket name: #{@bucket_name}, Object key: #{@object_key}, Binary name: #{@binary_name}, Web id: #{@web_id}, Mime type: #{@mime_type}")
      get_filesystem_path

      send_s3_get_errors_and_exit(false) unless @error.empty?
      LOGGER.info("Filesystem path: #{@filesystem_path}")

      filesystem_object_exists?
      send_s3_get_errors_and_exit(false) unless @error.empty?

      LOGGER.info("#{@web_id} size: #{File.size(@filesystem_path)}")

      fargate_id = get_fargate_id

      locked, current_lock_owner_task = file_locked?(fargate_id)

      LOGGER.info("Lock status for file #{@web_id}: #{locked}")

      return if locked.nil?

      if locked
        LOGGER.info("Object is locked by task: #{current_lock_owner_task}")
        lock_abandoned = locked_file_abandoned?(current_lock_owner_task)
        lock_in_use = !lock_abandoned
        if lock_abandoned
          LOGGER.info('Locked file abandoned, proceeding with extraction')
          rescue_locked_file(fargate_id)
        else
          LOGGER.info('Locked file is still active, skipping extraction')
          exit!(0) unless ENV['RUBY_ENV'] == 'test'
        end
      end

      extraction = Extraction.new(@binary_name, @filesystem_path, @web_id, @mime_type)
      extraction_return_value = perform_extraction(extraction)
      s3_path = "messages/#{@web_id}.json"
      s3_put_status, s3_put_error = put_json_response(extraction_return_value, s3_path)

      s3_put_errors = s3_put_error.map {|o| Hash[o.each_pair.to_a]}

      s3_message = {"bucket_name" => @bucket_name, "object_key" => s3_path, "s3_status" => s3_put_status, "error" => s3_put_errors}
      send_sqs_message(s3_message)

    ensure
      if lock_in_use
        LOGGER.info("Locked file is still active, not unlocking file #{@web_id}")
        return
      elsif locked.nil?
        LOGGER.info("No lock found for file, not unlocking #{@web_id}")
        return
      else
        LOGGER.info("Unlocking file #{@web_id}")
        unlock_file
      end
    end
    total_time_end = Time.now
    total_duration = total_time_end - total_time_start
    LOGGER.info("Total task duration #{total_duration}")
  end

  def get_filesystem_path
    case @bucket_name
    when Settings.bucket_name.databank_demo_main
      @filesystem_path = "/mnt/#{Settings.bucket_name.databank_demo_main}/#{@object_key}"
    when Settings.bucket_name.databank_main
      @filesystem_path = "/mnt/#{Settings.bucket_name.databank_main}/#{@object_key}"
    when Settings.bucket_name.medusa_demo_main
      @filesystem_path = "/mnt/#{Settings.bucket_name.medusa_demo_main}/#{@object_key}"
    when Settings.bucket_name.medusa_main
      @filesystem_path = "/mnt/#{Settings.bucket_name.medusa_main}/#{@object_key}"
    else
      error_msg = "Error getting filesystem path for #{@object_key} with ID #{@web_id} in unknown bucket #{@bucket_name}"
      @error.push({"error_type" => ErrorType::S3_GET, "report" => error_msg})
      LOGGER.error(error_msg)
      @filesystem_path = nil
    end
  end

  def filesystem_object_exists?
    object_exists = File.exist?(@filesystem_path)
    unless object_exists
      error_msg = "Filesystem object does not exist for #{@object_key} with ID #{@web_id} in bucket #{@bucket_name}"
      @error.push({"error_type" => ErrorType::S3_GET, "report" => error_msg})
      LOGGER.error(error_msg)
    end
    object_exists
  end

  def get_fargate_id
    metadata = ENV['ECS_CONTAINER_METADATA_URI_V4']
    container_metadata = `curl -s "#{metadata}/task"`
    container_metadata_json = JSON.parse(container_metadata)
    task_arn = container_metadata_json['TaskARN']
    task_arn_array = task_arn.split('/')
    task_arn_array[2]
  end

  def file_locked?(fargate_id)
    locked = false
    current_lock_owner_task = nil
    begin
      @dynamodb_client.put_item({
        table_name: Settings.aws.dynamodb.lock_table,
        item: {
          'WebId' => @web_id,
          'OwnerTask' => fargate_id,
          'Locked' => true
        },
        condition_expression: 'attribute_not_exists(WebId)',
        return_values_on_condition_check_failure: 'ALL_OLD'
      })
    rescue Aws::DynamoDB::Errors::ConditionalCheckFailedException => e
      locked = true
      current_lock_owner_task = e.data.item['OwnerTask']
    rescue StandardError => e
      LOGGER.error("Error checking file lock: #{e.message}")
      locked = nil
    end
    [locked, current_lock_owner_task]
  end

  def locked_file_abandoned?(current_lock_owner_task)
    begin
      resp = @ecs_client.describe_tasks({
        cluster: Settings.aws.ecs.cluster,
        tasks: [current_lock_owner_task]
      })
    rescue StandardError => e
      LOGGER.error("Error describing ECS tasks: #{e.message}")
      return false
    end
    owner_task_active = resp.tasks.any? { |task| task.last_status == 'RUNNING' }
    !owner_task_active
  end

  def rescue_locked_file(fargate_id)
    begin
      @dynamodb_client.put_item({
        table_name: Settings.aws.dynamodb.lock_table,
        item: {
          'WebId' => @web_id,
          'OwnerTask' => fargate_id,
          'Locked' => true
        }
      })
    rescue StandardError => e
      LOGGER.error("Error rescuing locked file: #{e.message}")
    end
  end

  def unlock_file
    @dynamodb_client.delete_item({
      table_name: Settings.aws.dynamodb.lock_table,
      key: {
        'WebId' => @web_id
      }
    })
  rescue StandardError => e
    LOGGER.error("Error unlocking file: #{e.message}")
  end

  def send_s3_get_errors_and_exit(delete_working_files)
    s3_get_errors = @error.map {|o| Hash[o.each_pair.to_a]}

    s3_message = {"bucket_name" => @bucket_name, "object_key" => nil, "s3_status" => ExtractionStatus::ERROR, "error" => s3_get_errors}
    send_sqs_message(s3_message)
    (delete_working_files ? exit(1) : exit!) unless ENV['RUBY_ENV'] == 'test'
  end


  def perform_extraction(extraction)
    begin
      extraction.process
      status = extraction.status
      LOGGER.info("status: #{status}")
      LOGGER.error("error: #{extraction.error}") if status == ExtractionStatus::ERROR
      @error.concat(extraction.error)
      items = extraction.nested_items.map { |o| Hash[o.each_pair.to_a] }
      errors = error.map {|o| Hash[o.each_pair.to_a]}
      extraction_return_value = {"web_id" => @web_id, "status" => status, "error" => errors, "peek_type" => extraction.peek_type, "peek_text" => extraction.peek_text, "nested_items" => items}
    rescue  StandardError => e
      error_message = {"task_id" => @web_id, "extraction_process_report" => "Error extracting #{@bucket_name}/#{@object_key} with ID #{@web_id}: #{e.message}"}
      LOGGER.error(error_message)
      @error.push(error_message)
      errors = @error.map {|o| Hash[o.each_pair.to_a]}
      extraction_return_value = {"web_id" => @web_id, "status" => ExtractionStatus::ERROR, "error" => errors, "peek_type" => PeekType::NONE, "peek_text" => nil, "nested_items" => []}
    end
    return extraction_return_value
  end

  def send_sqs_message(s3_message)
    # Send a message to a queue.
    queue_name = Settings.aws.sqs.queue_name
    queue_url = Settings.aws.sqs.queue_url

    begin
      # Create and send a message.
      @sqs.send_message({
                          queue_url: queue_url,
                          message_body: s3_message.to_json,
                          message_attributes: {}
                        })
      LOGGER.info("Sending message in queue #{queue_name} for object #{@object_key} with ID #{@web_id}")
    rescue StandardError => e
      LOGGER.error("Error sending message in queue #{queue_name} for object #{@object_key} with ID #{@web_id}: #{e.message}")
    end
  end

  def put_json_response(extraction_return_value, s3_path)
    s3_put_error = []
    json_bucket = Settings.aws.s3.json_bucket
    begin
      @s3_client.put_object({
                       body: extraction_return_value.to_json,
                       bucket: json_bucket,
                       key: s3_path,
                     })
      LOGGER.info(extraction_return_value.to_json)
      LOGGER.info("Putting json response for object #{@object_key} with ID #{@web_id} in S3 bucket #{json_bucket} with key #{s3_path}")
      s3_put_status = ExtractionStatus::SUCCESS
    rescue StandardError => e
      s3_put_status = ExtractionStatus::ERROR
      s3_put_error_message = "Error putting json response for object #{@object_key} with ID #{@web_id} in S3 bucket #{json_bucket}: #{e.message}"
      s3_put_error.push({"error_type" => ErrorType::S3_PUT, "report" => s3_put_error_message})
      LOGGER.error(s3_put_error_message)
    end
    return s3_put_status, s3_put_error
  end


end
