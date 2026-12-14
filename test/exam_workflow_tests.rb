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

  it 'allows instructor commands immediately for the configured account' do
    assert_predicate @db.users.find_by_telegram_id(100), :privileged?
    assert_includes command('/help'), '/exit'
    assert_includes command('/register Other', 200), 'No exam to register'
    assert_nil @db.users.find_by_telegram_id(200)
    assert_includes command('/register Instructor'), 'name changed from 100 to Instructor'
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

  it 'shows exit only to the instructor and accepts it without an exam code' do
    prepare_exam(200)
    command('/addexam another peer_review')

    assert_includes command('/help'), '/exit'
    refute_includes command('/help', 200), '/exit'

    student = PseudoMessage.new(PseudoTGUser.new(200, 'Student'), PseudoChat.new(200), '/exit')
    teacher = PseudoMessage.new(PseudoTGUser.new(100, 'Instructor'), PseudoChat.new(100), '/exit')

    refute @handler.process_message(@api, student)
    assert_includes @api.text!, 'Unknown command /exit'
    assert @handler.process_message(@api, teacher)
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
    assert_equal 'What is Ruby?', @db.questions.find_by_number_and_variant(1, 1, exam_id: exam.id).text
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

    exam = @db.exams.find_by_name('exam')
    [200, 300, 400].each do |id|
      user = @db.users.find_by_telegram_id(id)
      assignments = @db.review_assignments.for_reviewer(user.id, exam_id: exam.id)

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
      db.questions.upsert(exam_id: exam.id, number: 1, variant: 1, text: 'Original question')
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

describe 'Parallel typed exams' do
  before do
    @handler = Handler.new(':memory:', admin_id: 100)
    @db = @handler.dbl
    @api = PseudoApi.new
    command('/register Instructor')
    command('/addexam algorithms peer_review')
    command('/addexam systems')
  end

  after do
    @handler.shutdown
  end

  def command(text, id = 100)
    sender = PseudoTGUser.new(id, "User #{id}")
    @handler.process_message(@api, PseudoMessage.new(sender, PseudoChat.new(id), text))
    @api.text!
  end

  it 'allows independent enrollment, submissions, reviews, and grades for two exams' do
    algorithms = @db.exams.find_by_name('algorithms')
    systems = @db.exams.find_by_name('systems')
    command('/addquestion algorithms 1 1 Describe a heap.')
    [200, 300, 400].each { |id| command('/join algorithms', id) }
    [200, 500, 600].each { |id| command('/join systems', id) }

    assert_includes command('/startexam algorithms'), '[algorithms] Question 1, variant 1: Describe a heap.'
    assert_includes command('/addquestion systems 1 1 Describe a page table.'), 'question added or updated'
    assert_includes command('/startexam systems'), '[systems] Question 1, variant 1: Describe a page table.'
    assert_includes command('/exams', 200), 'systems | peer_review | answering | registration open, joined'
    assert_includes command('/answer 1 Ambiguous', 200), 'Specify an exam code'
    assert_includes command('/lookup_question algorithms 1', 500), "You don't have this question yet"

    assert_includes command('/answer systems 1 Systems answer', 200), 'Answer recorded'
    [200, 300, 400].each { |id| command('/answer algorithms 1 Algorithms answer', id) }
    assert_includes command('/startreview systems'), 'At least 3 students'
    assert_includes command('/startreview algorithms'), '[algorithms] Review assignment:'
    assert_includes command('/join algorithms', 700), 'review has started'
    assert_includes command('/join systems', 700), '[systems] Question 1'

    user = @db.users.find_by_telegram_id(200)
    assert_equal ['Algorithms answer'], @db.answers.for_user(user.id, exam_id: algorithms.id).map(&:text)
    assert_equal ['Systems answer'], @db.answers.for_user(user.id, exam_id: systems.id).map(&:text)
    algorithm_tasks = @db.review_assignments.for_reviewer(user.id, exam_id: algorithms.id)

    [200, 300, 400].each do |id|
      reviewer = @db.users.find_by_telegram_id(id)
      @db.review_assignments.for_reviewer(reviewer.id, exam_id: algorithms.id).each do |task|
        command("/review #{task.id} 10 Correct", id)
      end
    end

    assert_includes command('/setgrades algorithms'), '[algorithms] Your approx grade is 10'
    [500, 600].each { |id| command('/answer systems 1 Systems answer', id) }
    command('/startreview systems')

    system_tasks = @db.review_assignments.for_reviewer(user.id, exam_id: systems.id)
    assert_equal 2, system_tasks.size
    assert_includes command("/review #{algorithm_tasks.first.id} 1 Old exam", 200), 'Exam not accepting reviews now'
    assert_includes command("/review #{system_tasks.first.id} 8 Good", 200), 'You sent 1 out of 2 required reviews'

    assert_equal :grading, @db.exams.find_by_id(algorithms.id).state
    assert_equal :reviewing, @db.exams.find_by_id(systems.id).state
    refute_includes command('/answerstat algorithms'), 'User 500'
    assert_includes command('/reviewsof systems 200'), 'Systems answer'
  end

  it 'rejects unknown types and question assignments across exam boundaries' do
    assert_includes command('/addexam homework homework'), 'Unknown exam type'
    assert_nil @db.exams.find_by_name('homework')

    command('/join algorithms', 200)
    command('/addquestion systems 1 1 A systems question')
    algorithms = @db.exams.find_by_name('algorithms')
    systems = @db.exams.find_by_name('systems')
    question = @db.questions.for_exam(systems.id).first
    student = @db.users.find_by_telegram_id(200)

    assert_raises(ArgumentError) do
      @db.user_questions.assign(exam_id: algorithms.id, user_id: student.id, question_id: question.id)
    end
  end
end

describe 'Single-exam database migration' do
  it 'preserves question, assignment and review IDs and enrolls already registered students' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'legacy.db')
      SQLite3::Database.open(path) do |db|
        db.execute_batch <<~SQL
          CREATE TABLE users (id INTEGER PRIMARY KEY, userid INTEGER UNIQUE, username TEXT, privlevel INTEGER);
          CREATE TABLE exams (id INTEGER PRIMARY KEY, state INTEGER, name TEXT);
          CREATE TABLE questions (id INTEGER PRIMARY KEY, number INTEGER, variant INTEGER, question TEXT,
                                  UNIQUE(number, variant));
          CREATE TABLE userquestions (id INTEGER PRIMARY KEY, exam INTEGER REFERENCES exams(id),
                                      user INTEGER REFERENCES users(id), question INTEGER REFERENCES questions(id));
          CREATE TABLE answers (id INTEGER PRIMARY KEY, uqid INTEGER REFERENCES userquestions(id), answer TEXT);
          CREATE TABLE userreviews (id INTEGER PRIMARY KEY, reviewer INTEGER REFERENCES users(id),
                                    uqid INTEGER REFERENCES userquestions(id));
          CREATE TABLE reviews (id INTEGER PRIMARY KEY, revid INTEGER REFERENCES userreviews(id), grade INTEGER, review TEXT);
          INSERT INTO exams VALUES (4, 2, 'exam');
          INSERT INTO users VALUES (5, 200, 'Student', 1), (6, 300, 'Reviewer', 1), (7, 400, 'Pre-registered', 1);
          INSERT INTO questions VALUES (8, 1, 2, 'Legacy question');
          INSERT INTO userquestions VALUES (9, 4, 5, 8);
          INSERT INTO answers VALUES (10, 9, 'Legacy answer');
          INSERT INTO userreviews VALUES (11, 6, 9);
          INSERT INTO reviews VALUES (12, 11, 9, 'Legacy feedback');
        SQL
      end

      migrated = DBLayer.new(path)
      exam = migrated.exams.find_by_name('exam')

      assert_equal [4, :reviewing, 'peer_review'], [exam.id, exam.state, exam.type]
      assert_equal [8], migrated.questions.for_exam(4).map(&:id)
      assert_equal [200, 300, 400], migrated.memberships.students(4).map(&:userid)
      assert_equal 10, migrated.answers.find_by_user_question(9).id
      assert_equal 12, migrated.reviews.find_by_assignment(11).id
      assert_empty migrated.execute('PRAGMA foreign_key_check')
    ensure
      migrated&.close
    end
  end
end
