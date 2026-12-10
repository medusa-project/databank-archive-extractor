# frozen_string_literal: true
require_relative 'test_helper'

class TestArchiveExtractor < Minitest::Test
  Config.load_and_set_settings(Config.setting_files("#{ENV['RUBY_HOME']}/config", 'test'))
  def setup
    bucket_name = 'test-bucket'
    object_key = 'test-key'
    binary_name = 'test'
    web_id = 'test-id'
    mime_type = 'application/zip'
    @stubbed_s3_client = Aws::S3::Client.new(stub_responses: true)
    @stubbed_ecs_client = Aws::ECS::Client.new(stub_responses: true)
    @local_dynamodb_client = Aws::DynamoDB::Client.new(endpoint: 'http://dynamodb-local-extractor:8000', region: 'us-east-2')
    @local_sqs_client = Aws::SQS::Client.new(endpoint: 'http://elasticmq-extractor:9324', region: 'us-east-2')
    @archive_extractor = ArchiveExtractor.new(bucket_name, object_key, binary_name, web_id, mime_type, @local_sqs_client, @stubbed_s3_client, @local_dynamodb_client, @stubbed_ecs_client)
  end

  def test_extract
    # setup
    @archive_extractor.bucket_name = 'databank-demo-main'
    @archive_extractor.binary_name = 'databank-main-demo.zip'
    @archive_extractor.web_id = 'test-extract'
    @archive_extractor.mime_type = 'application/zip'
    @archive_extractor.object_key = 'databank-main-demo.zip'

    peek_text = "<span class='glyphicon glyphicon-folder-open'></span> databank-main-demo.zip<div class='indent'><span class='glyphicon glyphicon-file'></span> idb</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-demo-test.txt</div>"
    item1 = {'item_name' => 'idb', 'item_path' => 'idb', 'item_size' => 0, 'media_type' => 'directory', 'is_directory' => true}
    item2 = {'item_name' => 'idb-demo-test-two.txt', 'item_path' => 'idb/idb-demo-test-two.txt', 'item_size' => 3403, 'media_type' => 'text/plain', 'is_directory' => false}
    item3 = {'item_name' => 'idb-demo-test.txt', 'item_path' => 'idb-demo-test.txt', 'item_size' => 18, 'media_type' => 'text/plain', 'is_directory' => false}
    items = [item1, item2, item3]
    return_value = {'web_id' => 'test-extract', 'status' => ExtractionStatus::SUCCESS, 'error' => [], 'peek_type' => PeekType::LISTING, 'peek_text' => peek_text, 'nested_items' => items}
    s3_path = 'messages/test-extract.json'
    @stubbed_s3_client.expects(:put_object).with({ body: return_value.to_json, bucket: Settings.aws.s3.json_bucket, key: s3_path})
    message = {'bucket_name' => 'databank-demo-main', 'object_key' => s3_path, 's3_status' => ExtractionStatus::SUCCESS, 'error' => []}

    # test
    @archive_extractor.extract

    # verify
    assert_sqs_message(message)
    response = @local_dynamodb_client.get_item(
        table_name: Settings.aws.dynamodb.lock_table,
        key: { 'WebId' => 'test-extract' },
        consistent_read: true
      )
    assert_nil response.item, "DynamoDB lock remains for file test-extract"
  end

  def test_extract_filepath_error
    # setup
    @archive_extractor.bucket_name = 'non-existent-bucket'
    @archive_extractor.web_id = 'test-extract-filepath-error'
    file_path_error = {'error_type' => ErrorType::S3_GET, 'report' => "Error getting filesystem path for test-key with ID test-extract-filepath-error in unknown bucket non-existent-bucket"}
    message = {'bucket_name' => 'non-existent-bucket', 'object_key' => nil, 's3_status' => ExtractionStatus::ERROR, 'error' => [file_path_error]}

    # test
    @archive_extractor.extract

    # verify
    assert_sqs_message(message)
    response = @local_dynamodb_client.get_item(
        table_name: Settings.aws.dynamodb.lock_table,
        key: { 'WebId' => 'test-extract-filepath-error' },
        consistent_read: true
      )
    assert_nil response.item, "DynamoDB lock remains for file test-extract-filepath-error"
  end

  def test_extract_object_does_not_exist
    # setup
    @archive_extractor.bucket_name = 'databank-demo-main'
    @archive_extractor.binary_name = 'does-not-exist.zip'
    @archive_extractor.web_id = 'test-object-does-not-exist'
    @archive_extractor.mime_type = 'application/zip'
    @archive_extractor.object_key = 'does-not-exist.zip'

    file_path_error = {'error_type' => ErrorType::S3_GET, 'report' => "Filesystem object does not exist for does-not-exist.zip with ID test-object-does-not-exist in bucket databank-demo-main"}
    message = {'bucket_name' => 'databank-demo-main', 'object_key' => nil, 's3_status' => ExtractionStatus::ERROR, 'error' => [file_path_error]}
    
    # test
    @archive_extractor.extract

    # verify
    assert_sqs_message(message)
    response = @local_dynamodb_client.get_item(
        table_name: Settings.aws.dynamodb.lock_table,
        key: { 'WebId' => 'test-object-does-not-exist' },
        consistent_read: true
      )
    assert_nil response.item, "DynamoDB lock remains for file test-object-does-not-exist"
  end

  def test_extract_object_locked
    # setup
    @archive_extractor.bucket_name = 'databank-demo-main'
    @archive_extractor.binary_name = 'databank-main-demo.zip'
    @archive_extractor.web_id = 'test-object-locked'
    @archive_extractor.mime_type = 'application/zip'
    @archive_extractor.object_key = 'databank-main-demo.zip'
    locked_web_id = 'test-object-locked'
    owner_task = '0123456789abcdef0123456789abcdef'
    @local_dynamodb_client.put_item({
      table_name: Settings.aws.dynamodb.lock_table,
      item: {
        'WebId' => locked_web_id,
        'OwnerTask' => owner_task,
        'Locked' => true
      },
    })
    @stubbed_ecs_client.stub_responses(:describe_tasks, { tasks: [{ last_status: 'RUNNING' }] })

    # test
    @archive_extractor.extract

    # verify
    response = @local_dynamodb_client.get_item(
        table_name: Settings.aws.dynamodb.lock_table,
        key: { 'WebId' => 'test-object-locked' },
        consistent_read: true
      )
    refute_nil response.item, "Expected DynamoDB lock for file #{locked_web_id}"
    assert_equal(owner_task, response.item['OwnerTask'])
  end

  def test_extract_object_locked_abandoned
    # setup
    @archive_extractor.bucket_name = 'databank-main'
    @archive_extractor.binary_name = 'databank-main.7z'
    @archive_extractor.web_id = 'test-object-locked-abandoned'
    @archive_extractor.mime_type = 'application/x-7z-compressed'
    @archive_extractor.object_key = 'databank-main.7z'
    locked_web_id = 'test-object-locked-abandoned'
    owner_task = '0123456789abcdef0123456789abcdef'
    @local_dynamodb_client.put_item({
      table_name: Settings.aws.dynamodb.lock_table,
      item: {
        'WebId' => locked_web_id,
        'OwnerTask' => owner_task,
        'Locked' => true
      },
    })
    @stubbed_ecs_client.stub_responses(:describe_tasks, { tasks: [] })

    peek_text = "<span class='glyphicon glyphicon-folder-open'></span> databank-main.7z<div class='indent'><span class='glyphicon glyphicon-file'></span> idb</div><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-main-test.txt</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> idb-main-test-two.txt</div></div>"
    item1 = {'item_name' => 'idb', 'item_path' => 'idb', 'item_size' => 0, 'media_type' => 'directory', 'is_directory' => true}
    item2 = {'item_name' => 'idb-main-test.txt', 'item_path' => 'idb-main-test.txt', 'item_size' => 27, 'media_type' => 'text/plain', 'is_directory' => false}
    item3 = {'item_name' => 'idb-main-test-two.txt', 'item_path' => 'idb/idb-main-test-two.txt', 'item_size' => 21, 'media_type' => 'text/plain', 'is_directory' => false}
    items = [item1, item2, item3]
    return_value = {'web_id' => 'test-object-locked-abandoned', 'status' => ExtractionStatus::SUCCESS, 'error' => [], 'peek_type' => PeekType::LISTING, 'peek_text' => peek_text, 'nested_items' => items}
    s3_path = 'messages/test-object-locked-abandoned.json'
    @stubbed_s3_client.expects(:put_object).with({ body: return_value.to_json, bucket: Settings.aws.s3.json_bucket, key: s3_path})
    message = {'bucket_name' => 'databank-main', 'object_key' => s3_path, 's3_status' => ExtractionStatus::SUCCESS, 'error' => []}

    # test
    @archive_extractor.extract

    # verify
    response = @local_dynamodb_client.get_item(
        table_name: Settings.aws.dynamodb.lock_table,
        key: { 'WebId' => 'test-object-locked-abandoned' },
        consistent_read: true
      )
    assert_nil response.item, "DynamoDB lock remains for file #{locked_web_id}"
    assert_sqs_message(message)
  end

  def test_get_filesystem_path
    # setup
    @archive_extractor.bucket_name = 'medusa-demo-main'
    @archive_extractor.object_key = '123/test.txt'

    # test
    filesystem_path = @archive_extractor.get_filesystem_path

    # verify
    assert_equal('/mnt/medusa-demo-main/123/test.txt', filesystem_path)
  end

  def test_get_filesystem_path_does_not_exist
    # setup
    @archive_extractor.bucket_name = 'does-not-exist'
    @archive_extractor.object_key = '123/test.txt'

    # test
    filesystem_path = @archive_extractor.get_filesystem_path

    # verify
    assert_nil(filesystem_path)
  end

  def test_filesystem_object_exists
    # setup
    @archive_extractor.filesystem_path = '/mnt/medusa-demo-main/medusa-demo-main.tar.gz'

    # test
    exists = @archive_extractor.filesystem_object_exists?

    # verify
    assert_equal(true, exists) # assuming the file does not exist
  end

  def test_filesystem_object_exists_does_not_exist
    # setup
    @archive_extractor.filesystem_path = '/mnt/medusa-demo-main/does-not-exist.txt'

    # test
    exists = @archive_extractor.filesystem_object_exists?

    # verify
    assert_equal(false, exists) # assuming the file does not exist
  end

  def test_get_fargate_id
    # setup
    fargate_id_exp = '158d1c8083dd49d6b527399fd6414f5c'

    # test
    fargate_id_act = @archive_extractor.get_fargate_id

    # verify
    assert_equal(fargate_id_exp, fargate_id_act)
  end

  def test_file_locked_reports_dynamodb_error
    @local_dynamodb_client.expects(:put_item).raises(StandardError, 'DynamoDB unavailable')
    ArchiveExtractor::LOGGER.expects(:error).with('Error checking file lock: DynamoDB unavailable')

    assert_equal([nil, nil], @archive_extractor.file_locked?('task-id'))
  end

  def test_rescue_locked_file_reports_dynamodb_error
    @local_dynamodb_client.expects(:put_item).raises(StandardError, 'DynamoDB unavailable')
    ArchiveExtractor::LOGGER.expects(:error).with('Error rescuing locked file: DynamoDB unavailable')

    @archive_extractor.rescue_locked_file('task-id')
  end

  def test_unlock_file_reports_dynamodb_error
    @local_dynamodb_client.expects(:delete_item).raises(StandardError, 'DynamoDB unavailable')
    ArchiveExtractor::LOGGER.expects(:error).with('Error unlocking file: DynamoDB unavailable')

    @archive_extractor.unlock_file
  end

  def test_locked_file_abandoned_reports_ecs_error
    @stubbed_ecs_client.expects(:describe_tasks)
                       .with({cluster: Settings.aws.ecs.cluster, tasks: ['task-id']})
                       .raises(StandardError, 'ECS unavailable')
    ArchiveExtractor::LOGGER.expects(:error).with('Error describing ECS tasks: ECS unavailable')

    assert_equal(false, @archive_extractor.locked_file_abandoned?('task-id'))
  end

  def test_send_sqs_message_reports_error
    @local_sqs_client.expects(:send_message).raises(StandardError, 'SQS unavailable')
    ArchiveExtractor::LOGGER.expects(:error).with(
      "Error sending message in queue #{Settings.aws.sqs.queue_name} for object test-key with ID test-id: SQS unavailable"
    )

    @archive_extractor.send_sqs_message({'test' => 'message'})
  end

  def test_perform_extraction
    # setup
    binary_name = 'medusa-demo-main.tar.gz'
    web_id = 'test-extraction'
    mime_type = 'application/gzip'
    filesystem_path = "/mnt/medusa-demo-main/medusa-demo-main.tar.gz"
    extraction = Extraction.new(binary_name, filesystem_path, web_id, mime_type)

    #test
    return_value = @archive_extractor.perform_extraction(extraction)

    # verify
    exp_peek_text = "<span class='glyphicon glyphicon-folder-open'></span> medusa-demo-main.tar.gz<div class='indent'><span class='glyphicon glyphicon-file'></span> med</div><div class='indent'><div class='indent'><span class='glyphicon glyphicon-file'></span> med-demo-test-two.txt</div></div><div class='indent'><span class='glyphicon glyphicon-file'></span> med-demo-test.txt</div>"
    item1 = {'item_name' => 'med', 'item_path' => 'med', 'item_size' => 0, 'media_type' => 'directory', 'is_directory' => true}
    item2 = {'item_name' => 'med-demo-test-two.txt', 'item_path' => 'med/med-demo-test-two.txt', 'item_size' => 25, 'media_type' => 'text/plain', 'is_directory' => false}
    item3 = {'item_name' => 'med-demo-test.txt', 'item_path' => 'med-demo-test.txt', 'item_size' => 16, 'media_type' => 'text/plain', 'is_directory' => false}
    items = [item1, item2, item3]
    assert(return_value.value?(PeekType::LISTING))
    assert(return_value.value?(exp_peek_text))
    assert(return_value.value?(items))
  end

  def test_perform_extraction_error
    # setup
    binary_name = 'does-not-exist.zip'
    web_id = 'test-extraction-error'
    mime_type = 'application/zip'
    filesystem_path = '/mnt/medusa-demo-main/does-not-exist.zip'

    # test
    return_value = @archive_extractor.perform_extraction(Extraction.new(binary_name, filesystem_path, web_id, mime_type))
    # verify
    assert(return_value.value?(PeekType::NONE))
    assert(return_value.value?(ExtractionStatus::ERROR))
  end

  def test_send_sqs_message
    # setup
    return_value = {'test' => 'retVal'}

    # test
    @archive_extractor.send_sqs_message(return_value)

    # verify
    assert_sqs_message(return_value)
  end

  def test_put_json_response
    # setup
    return_value = {'test' => 'retVal'}
    s3_path = 'test/s3/key'
    @stubbed_s3_client.expects(:put_object).with({ body: return_value.to_json, bucket: Settings.aws.s3.json_bucket, key: s3_path})

    # test
    s3_put_status, s3_put_error = @archive_extractor.put_json_response(return_value, s3_path)

    # verify
    assert_equal(ExtractionStatus::SUCCESS, s3_put_status)
    assert_empty(s3_put_error)
  end

  def test_put_json_response_error
    # setup
    return_value = {'test' => 'error'}
    s3_path = 'test/s3/error'
    @stubbed_s3_client.stubs(:put_object).with({body: return_value.to_json,
                                        bucket: Settings.aws.s3.json_bucket,
                                        key: s3_path}).raises(StandardError)

    # test
    s3_put_status, s3_put_error = @archive_extractor.put_json_response(return_value, s3_path)

    # verify
    assert_equal(ExtractionStatus::ERROR, s3_put_status)
    assert(s3_put_error.any?)
  end

  def assert_sqs_message(message)
    sqs_response = @local_sqs_client.receive_message(queue_url: Settings.aws.sqs.queue_url,
                                                     max_number_of_messages: 10,
                                                     wait_time_seconds: 5,
                                                     visibility_timeout: 0)
    received_messages = sqs_response.messages.map { |sqs_message| JSON.parse(sqs_message.body) }
    sqs_response.messages.each do |sqs_message|
      next unless received_messages.include?(JSON.parse(sqs_message.body))

      @local_sqs_client.delete_message(queue_url: Settings.aws.sqs.queue_url,
                                       receipt_handle: sqs_message.receipt_handle)
    end
    assert_includes received_messages, message
  end
end
