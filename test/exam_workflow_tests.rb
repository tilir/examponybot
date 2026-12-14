# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for command authorization, durable delivery, and phase transitions.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require 'handlers'
require 'pseudoapi'
require 'importer'

describe 'Exam workflow safeguards' do
  before do
    @handler = Handler.new(':memory:', admin_id: 100)
    @db = @handler.dbl
    @api = PseudoApi.new
  end

  after do
    @handler.shutdown
  end

  def command(text, id = 100)
    actor = PseudoTGUser.new(id, "User #{id}")
    @handler.process_message(@api, PseudoMessage.new(actor, PseudoChat.new(id), text))
    @api.text!
  end

  def prepare_exam(*students)
    command('/register Instructor')
    command('/addexam')
    command('/addquestion 1 1 What is Ruby?')
    students.each { |id| command('/register', id) }
  end

  def prepare_reviews
    prepare_exam(200, 300, 400)
    command('/startexam')
    [200, 300, 400].each { |id| command('/answer 1 Sample answer', id) }
  end

  it 'allows only the configured account to bootstrap the instructor' do
    assert_includes command('/register Other', 200), 'The instructor has not registered yet'
    assert_nil @db.users.find_by_telegram_id(200)
    assert_includes command('/register Instructor'), 'registered as privileged'
    command('/addexam')

    assert_includes command('/register Student', 200), 'registered as regular'
    assert_predicate @db.users.find_by_telegram_id(200), :regular?
  end

  it 'rejects inherited and internal methods for every role' do
    prepare_exam(200)
    [100, 200, 300].each do |id|
      assert_includes command('/object_id', id), 'Unknown command /object_id'
      assert_includes command('/instance_eval', id), 'Unknown command /instance_eval'
      assert_includes command('/try_call', id), 'Unknown command /try_call'
    end

    assert_includes command('/startexam', 200), 'Unknown command /startexam'
    assert_equal :stopped, @db.exams.find_by_name('exam').state
  end

  it 'rejects invalid banks and freezes the valid bank even after stopping' do
    prepare_exam
    command('/addquestion 3 1 A question with a missing predecessor')

    assert_includes command('/startexam'), 'missing questions or variants'
    assert_equal :stopped, @db.exams.find_by_name('exam').state

    command('/addquestion 2 1 Fill the gap')

    assert_includes command('/startexam'), 'Exam started'
    exam = @db.exams.find_by_name('exam')

    command('/stopexam')

    assert_includes command('/addquestion 1 1 Changed text'), 'question bank is frozen'
    assert_equal 3, @db.exams.question_count(exam.id)
    assert_equal 'What is Ruby?', @db.questions.find_by_number_and_variant(1, 1).text
  end

  it 'keeps answers open with fewer than three participants and closes registration when review starts' do
    prepare_exam(200, 300)
    command('/startexam')

    assert_includes command('/startreview'), 'At least 3 students'
    assert_includes command('/register Late', 400), 'registered as regular'
    [200, 300].each { |id| command('/answer 1 Sample answer', id) }

    assert_includes command('/startreview'), 'At least 3 students'
    assert_equal :answering, @db.exams.find_by_name('exam').state

    command('/answer 1 One more answer', 400)
    command('/startreview')

    assert_equal :reviewing, @db.exams.find_by_name('exam').state
    assert_includes command('/register Too late', 500), 'review has started'
    command('/stopexam')

    assert_includes command('/register Still too late', 500), 'review has started'
    command('/startexam')

    assert_includes command('/register Still too late after restart', 500), 'review has started'
    assert_nil @db.users.find_by_telegram_id(500)
  end

  it 'persists all question assignments before sending and retries only the pending message' do
    prepare_exam(200, 300)
    send_message = @api.method(:send_message)
    flaky = lambda do |chat_id:, text:|
      raise IOError, 'test connection failed' if chat_id == 200

      send_message.call(chat_id: chat_id, text: text)
    end

    _, stderr = capture_io do
      @api.stub(:send_message, flaky) do
        assert_includes command('/startexam'), 'Pending exam messages: 1'
      end
    end

    assert_includes stderr, 'Telegram delivery'
    assert_equal 2, @db.user_questions.all.size
    assert_includes command('/startreview'), 'Use /retrydeliveries'
    resent = command('/retrydeliveries')

    assert_includes resent, '200 : Question 1, variant 1'
    refute_includes resent, '300 : Question'
  end

  it 'persists review tasks and grade messages across send failures' do
    prepare_reviews
    send_message = @api.method(:send_message)
    flaky = lambda do |chat_id:, text:|
      send_message.call(chat_id: chat_id, text: text) unless chat_id == 200
    end

    @api.stub(:send_message, flaky) { command('/startreview') }

    assert_includes command('/setgrades'), 'Use /retrydeliveries'

    [200, 300, 400].each do |id|
      user = @db.users.find_by_telegram_id(id)
      assignments = @db.review_assignments.for_reviewer(user.id)

      assert_equal 2, assignments.size
      assignments.each { |assignment| command("/review #{assignment.id} 10 Correct", id) }
    end
    command('/retrydeliveries')
    @api.stub(:send_message, flaky) { command('/setgrades') }

    assert_equal :grading, @db.exams.find_by_name('exam').state
    output = command('/retrydeliveries')

    assert_includes output, '200 : Your approx grade is 10'
    refute_includes output, '300 : Your approx grade'
  end
end

describe 'SQLite maintenance and delivery recovery' do
  it 'opens legacy data with foreign keys enforced and preserves the pending queue across reload' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'exam.db')
      db = DBLayer.new(path)
      exam = db.exams.create('exam')
      db.questions.upsert(number: 1, variant: 1, text: 'Original question')
      db.exams.set_state(exam.id, :reviewing)
      db.close

      db = DBLayer.new(path)
      db.deliveries.enqueue(exam.id, :reviewing, 200, 'Pending review')
      db.reload

      assert_equal 1, db.get_first_value('PRAGMA foreign_keys')
      assert_raises(DBLayerError) { db.deliveries.enqueue(-1, :reviewing, 200, 'Invalid exam') }
      assert_equal 'Pending review', db.deliveries.pending(exam.id, :reviewing).first[2]
      assert_equal 1, db.exams.question_count(exam.id)
      assert db.exams.registration_closed?(exam.id)

      db.clear_all!

      assert_empty db.exams
      assert_empty db.deliveries.pending(exam.id, :reviewing)
    ensure
      db&.close
    end
  end

  it 'imports independently of the instructor and leaves the bank intact after invalid input' do
    Dir.mktmpdir do |dir|
      db = DBLayer.new(':memory:')
      teacher = db.users.upsert(telegram_id: 100, level: :privileged, name: 'Existing teacher')
      valid = File.join(dir, 'valid.txt')
      invalid = File.join(dir, 'invalid.txt')
      File.write(valid, "===\nOriginal question\n")
      File.write(invalid, "===\nChanged question\n===\n---\nMissing variant\n")

      assert_equal 1, QuestionImporter.new(filename: valid, db: db).import!
      assert_raises(ArgumentError) { QuestionImporter.new(filename: invalid, db: db).import! }
      assert_equal teacher, db.users.find_by_telegram_id(100)
      assert_equal ['Original question'], db.questions.map(&:text)
    ensure
      db&.close
    end
  end

  it 'respects Telegram retry_after without sending more queued messages early' do
    db = DBLayer.new(':memory:')
    exam = db.exams.create('exam')
    api = PseudoApi.new
    queue = ExamDeliveries.new(db, api, exam.id, :answering)
    queue.enqueue(200, 'First')
    queue.enqueue(300, 'Second')
    response = Faraday::Response.new(status: 429, body: '{"error_code":429,"parameters":{"retry_after":5}}')
    now = Time.at(1_000)

    capture_io do
      Time.stub(:now, now) do
        api.stub(:send_message, ->(**) { raise Telegram::Bot::Exceptions::ResponseError.new(response: response) }) do
          assert_equal 2, queue.drain
        end
        assert_equal 2, queue.drain
        assert_empty api.text
      end
    end

    Time.stub(:now, now + 6) { assert_equal 0, queue.drain }

    assert_equal "200 : First\n300 : Second\n", api.text
  ensure
    db&.close
  end

  it 'acks long QA messages in individually retryable chunks' do
    db = DBLayer.new(':memory:')
    exam = db.exams.create('exam')
    api = PseudoApi.new
    queue = ExamDeliveries.new(db, api, exam.id, :reviewing)
    text = "#{'😀' * 2049}End of answer"
    queue.enqueue(200, text)
    chunks = db.deliveries.pending(exam.id, :reviewing).map { |_, _, body| body }

    assert_equal 2, chunks.size
    assert_equal text, chunks.join
    assert(chunks.all? { |part| part.encode(Encoding::UTF_16LE).bytesize <= 8192 })

    send_message = api.method(:send_message)
    partial = ->(chat_id:, text:) { send_message.call(chat_id: chat_id, text: text) if text == chunks.first }

    api.stub(:send_message, partial) { assert_equal 1, queue.drain }
    api.text!

    assert_equal 0, queue.drain
    assert_equal "200 : #{chunks.last}\n", api.text
  ensure
    db&.close
  end

  it 'reopens a replaced database through the instructor command' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'exam.db')
      replacement_path = File.join(dir, 'replacement.db')
      handler = Handler.new(path)
      handler.dbl.users.upsert(telegram_id: 100, level: :privileged, name: 'Instructor')
      replacement = DBLayer.new(replacement_path)
      replacement.users.upsert(telegram_id: 100, level: :privileged, name: 'Instructor')
      replacement.users.upsert(telegram_id: 200, level: :regular, name: 'Restored student')
      replacement.close
      File.rename(replacement_path, path)
      teacher = PseudoTGUser.new(100, 'Instructor')
      chat = PseudoChat.new(100)
      api = PseudoApi.new

      handler.process_message(api, PseudoMessage.new(teacher, chat, '/reload'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/users'))

      assert_includes api.text, 'Database reloaded'
      assert_includes api.text, 'Restored student'
    ensure
      handler&.shutdown
    end
  end
end
