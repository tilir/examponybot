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
require 'telegram/bot'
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
    @db.exams.create('exam')
    command('/enterexam exam')
    command('/register Instructor')
    command('/addquestion 1 1 What is Ruby?')
    students.each do |id|
      command('/enter exam', id)
      command('/register', id)
    end
  end

  def prepare_reviews
    prepare_exam(200, 300, 400)
    command('/startexam')
    [200, 300, 400].each { |id| command('/answer 1 Sample answer', id) }
  end

  it 'allows instructor commands immediately for the configured account' do
    assert_predicate @db.users.find_by_telegram_id(100), :privileged?
    assert_includes command('/exams'), '/exit'
    assert_includes command('/register Other', 200), 'Unknown command /register'
    assert_nil @db.users.find_by_telegram_id(200)
    @db.exams.create('exam')
    command('/enterexam exam')

    assert_includes command('/register Instructor'), 'name changed from 100 to Instructor'
    command('/enter exam', 200)

    assert_includes command('/register Student', 200), 'registered as regular'
    assert_predicate @db.users.find_by_telegram_id(200), :regular?
  end

  it 'lets the instructor test enrollment and submissions from the same account' do
    command('/addexam another')
    prepare_exam
    instructor = @db.users.find_by_telegram_id(100)
    exam = @db.exams.find_by_name('exam')

    assert_includes command('/join'), 'Unknown command /join'
    assert_includes command('/help'), '/studentmode'
    command('/enter exam', 200)
    command('/register Student', 200)

    assert_includes command('/studentmode', 200), 'Unknown command /studentmode'
    assert_includes command('/adminmode', 200), 'Unknown command /adminmode'
    assert_includes command('/studentmode'), 'Student mode enabled'
    help = command('/help')

    assert_includes help, '/answer n text'
    assert_includes help, '/adminmode'
    refute_includes help, '/startexam'
    assert_includes command('/startexam'), 'Unknown command /startexam'
    assert_includes command('/join'), 'Joined exam exam in student mode'
    assert_equal [exam.id], @db.memberships.exams_for(instructor.id)
    assert_predicate @db.users.find_by_telegram_id(100), :privileged?

    assert_includes command('/leaveexam'), '/enter <name>'
    assert_includes command('/enter another'), 'Entered exam another'
    assert_includes command('/adminmode'), 'Instructor mode enabled for exam exam.'
    assert_includes command('/startexam'), '100 : [exam] Question 1, variant 1'
    assert_includes command('/resendquestions Instructor'), '100 : [exam] Question 1, variant 1'
    command('/studentmode')

    assert_includes command('/lookup_question 1'), 'What is Ruby?'
    assert_includes command('/answer 1 Sample answer'), 'Answer recorded'
    command('/adminmode')

    assert_includes command('/answerstat'), 'Student: @Instructor (100)'
    assert_includes command('/startreview'), 'At least 3 students'
  end

  it 'counts an enrolled instructor as a peer reviewer and grades their submission' do
    prepare_exam(200, 300)
    command('/studentmode')
    command('/register Instructor')
    command('/adminmode')
    command('/startexam')
    command('/studentmode')
    [100, 200, 300].each { |id| command('/answer 1 Sample answer', id) }
    command('/adminmode')

    assert_includes command('/startreview'), '100 : Review assignment:'
    exam = @db.exams.find_by_name('exam')
    instructor = @db.users.find_by_telegram_id(100)
    question = @db.user_questions.find_for_user(exam_id: exam.id, user_id: instructor.id, number: 1)
    peer_ids = [200, 300].map { |id| @db.users.find_by_telegram_id(id).id }

    assert_equal peer_ids, @db.review_assignments.reviewers_for_question(question.id)

    command('/studentmode')
    [100, 200, 300].each do |id|
      user = @db.users.find_by_telegram_id(id)
      assignments = @db.review_assignments.for_reviewer(user.id, exam_id: exam.id)

      assert_equal 2, assignments.size
      assignments.each { |assignment| command("/review #{assignment.id} 10 Review from #{id}", id) }
    end
    command('/adminmode')

    assert_includes command('/reviewstat'), "Student: @Instructor (100)\nReviews submitted: 2"
    grades = command('/setgrades')

    assert_includes grades, '100 : Your approx grade is 10'
    assert_includes grades, '200 : Your approx grade is 10'
    assert_includes grades, 'Review from 100'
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

  it 'offers help and exit to instructors both inside an exam and on the dashboard' do
    prepare_exam(200)

    assert_includes command('/help'), '/exit'
    refute_includes command('/help', 200), '/exit'

    student = PseudoMessage.new(PseudoTGUser.new(200, 'Student'), PseudoChat.new(200), '/exit')
    teacher = PseudoMessage.new(PseudoTGUser.new(100, 'Instructor'), PseudoChat.new(100), '/exit')

    refute @handler.process_message(@api, student)
    assert_includes @api.text!, 'Unknown command /exit'
    assert_includes command('/exit exam'), 'Usage: /exit'
    assert @handler.process_message(@api, teacher)
    command('/studentmode')

    refute @handler.process_message(@api, teacher)
    assert_includes @api.text!, 'Unknown command /exit'
    command('/adminmode')
    command('/leaveexam')
    help = command('/help')

    assert_includes help, '/exit'
    assert_includes help, '/enterexam'
    refute_includes help, '/startexam'
    assert @handler.process_message(@api, teacher)
  end

  it 'shows role-specific dashboard buttons and checks permissions on callback presses' do
    @db.exams.create('practice')
    actor = PseudoTGUser.new(200, 'Student')
    capture_buttons = lambda do |id, action = '/exams'|
      markup = nil
      @api.stub(:send_message, ->(**request) { markup = request.fetch(:reply_markup) }) { command(action, id) }
      markup.fetch(:inline_keyboard).flatten
    end

    student_buttons = capture_buttons.call(200)
    instructor_buttons = capture_buttons.call(100)

    assert_equal student_buttons, capture_buttons.call(200, '/start')
    assert_equal instructor_buttons, capture_buttons.call(100, '/start')
    assert_equal [{ text: 'Open practice', callback_data: '/enter practice' }], student_buttons
    assert_equal [
      { text: 'Open practice', callback_data: '/enterexam practice' },
      { text: 'Add exam', callback_data: '/addexam' },
      { text: 'Delete exam', callback_data: '/deleteexam' },
      { text: 'Reload database', callback_data: '/reload' },
      { text: 'Shut down bot', callback_data: '/exit' }
    ], instructor_buttons

    api = Minitest::Mock.new
    api.expect(:answer_callback_query, true, callback_query_id: '1')
    api.expect(:send_message, true) do |chat_id:, text:|
      chat_id == actor.id && text.include?('Unknown command /exit')
    end
    api.expect(:answer_callback_query, true, callback_query_id: '2')
    api.expect(:send_message, true) do |chat_id:, text:|
      chat_id == actor.id && text.include?('Entered exam practice')
    end

    callback = lambda do |id, data|
      Telegram::Bot::Types::CallbackQuery.new(
        id: id, data: data, chat_instance: 'private',
        from: { id: actor.id, is_bot: false, first_name: 'Student' },
        message: { message_id: 1, date: 0, chat: { id: actor.id, type: 'private' } }
      )
    end

    refute @handler.process_callback(api, callback.call('1', '/exit'))
    refute @handler.process_callback(api, callback.call('2', student_buttons.first[:callback_data]))
    assert_includes command('/join', actor.id), 'registered as regular'
    api.verify
  end

  it 'creates the first exam from the instructor dashboard and offers to open it' do
    assert_includes command('/addexam'), 'Usage: /addexam'
    assert_includes command('/addexam draft', 200), 'Unknown command /addexam'
    assert_empty @db.exams

    sent = []
    @api.stub(:send_message, ->(**request) { sent << request }) { command('/addexam draft') }

    assert_equal 'Exam added: draft (peer_review)', sent.fetch(0).fetch(:text)
    assert_equal '/enterexam draft', sent.dig(0, :reply_markup, :inline_keyboard, 0, 0, :callback_data)
    assert_includes command('/addexam draft'), 'already exists'
    assert_includes command('/enterexam draft'), 'Entered exam draft'
    assert_includes command('/addexam other'), 'Unknown command /addexam'
    assert_nil @db.exams.find_by_name('other')
  end

  it 'deletes only the confirmed exam and clears selections for accounts inside it' do
    command('/addexam keep')
    prepare_reviews
    command('/startreview')
    exam = @db.exams.find_by_name('exam')
    keep = @db.exams.find_by_name('keep')
    author = @db.users.find_by_telegram_id(200)
    reviewer = @db.users.find_by_telegram_id(300)
    review = @db.review_assignments.for_reviewer(reviewer.id, exam_id: exam.id).first
    command("/review #{review.id} 10 Correct", reviewer.userid)
    @db.memberships.join(keep.id, author.id)

    assert_includes command('/deleteexam exam --confirm'), 'Unknown command /deleteexam'
    assert @db.deliveries.planned?(exam.id, :reviewing)

    command('/leaveexam')

    assert_includes command('/deleteexam exam'), '/deleteexam exam --confirm'
    assert_includes command('/deleteexam exam --confirm', 400), 'Unknown command /deleteexam'
    refute_nil @db.exams.find_by_id(exam.id)
    assert_includes command('/deleteexam exam --confirm'), 'Exam deleted: exam'
    assert_nil @db.exams.find_by_name('exam')
    assert_empty @db.questions.for_exam(exam.id)
    assert_empty @db.answers.for_user(author.id, exam_id: exam.id)
    assert_nil @db.reviews.find_by_assignment(review.id)
    refute @db.deliveries.planned?(exam.id, :reviewing)
    assert_equal [keep.id], @db.memberships.exams_for(author.id)
    assert_empty @db.execute('PRAGMA foreign_key_check')

    command('/addexam exam')

    assert_includes command('/answer 1 New answer', 200), 'Unknown command /answer'
    assert_includes command('/exams', 200), '/enter <name>'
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
    command('/enter exam', 400)

    assert_includes command('/register Late', 400), 'registered as regular'
    [200, 300].each { |id| command('/answer 1 Sample answer', id) }

    assert_includes command('/startreview'), 'At least 3 students'
    assert_equal :answering, @db.exams.find_by_name('exam').state

    command('/answer 1 One more answer', 400)
    command('/startreview')

    assert_equal :reviewing, @db.exams.find_by_name('exam').state
    command('/enter exam', 500)

    assert_includes command('/register Too late', 500), 'review has started'
    command('/stopexam')

    assert_includes command('/register Still too late', 500), 'review has started'
    command('/startexam')

    assert_includes command('/register Still too late after restart', 500), 'review has started'
    assert_nil @db.users.find_by_telegram_id(500)
  end

  it 'resumes reviewing without reopening answers or rebuilding review assignments' do
    prepare_reviews
    command('/startreview')
    exam = @db.exams.find_by_name('exam')
    student = @db.users.find_by_telegram_id(200)
    tasks = @db.review_assignments.for_reviewer(student.id, exam_id: exam.id)
    task = tasks.first
    command("/review #{task.id} 10 Original feedback", 200)
    command('/stopexam')

    assert_includes command('/startexam'), 'Exam resumed in reviewing mode'
    assert_includes command('/answer 1 Replacement', 200), 'Exam not accepting answers now'
    assert_includes command('/startreview'), 'Exam currently not in answering mode'
    assert_equal ['Sample answer'], @db.answers.for_user(student.id, exam_id: exam.id).map(&:text)
    assert_equal tasks, @db.review_assignments.for_reviewer(student.id, exam_id: exam.id)
    assert_equal 'Original feedback', @db.reviews.find_by_assignment(task.id).text
  end

  it 'allows new answers after pausing and restarting the submission phase' do
    prepare_exam(200)
    command('/startexam')
    command('/answer 1 First draft', 200)
    command('/stopexam')
    command('/startexam')

    assert_includes command('/answer 1 Revised answer', 200), 'Answer recorded'
    assert_includes command('/lookup_answer 1', 200), 'Revised answer'
  end

  it 'delivers questions after Telegram times out confirming start or late registration' do
    prepare_exam(200)
    command('/enter exam', 300)
    send_message = @api.method(:send_message)
    flaky = lambda do |chat_id:, text:|
      raise Faraday::TimeoutError if text.start_with?('Exam started,', 'User 300 registered')

      send_message.call(chat_id: chat_id, text: text)
    end

    _, stderr = capture_io do
      @api.stub(:send_message, flaky) do
        assert_includes command('/startexam'), '200 : Question 1'
        assert_includes command('/join', 300), '300 : Question 1'
      end
    end

    exam = @db.exams.find_by_name('exam')

    assert_includes stderr, 'Telegram exam notification failed (Faraday::TimeoutError)'
    assert_equal 2, @db.user_questions.all.size
    assert_equal 0, @db.deliveries.pending_count(exam.id, :answering)
  end

  it 'retains review state when a stopped exam is reopened from disk' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'exam.db')
      DBLayer.new(path).tap do |db|
        exam = db.exams.create('practice')
        db.exams.set_state(exam.id, :reviewing)
        db.exams.pause(exam.id, from: :reviewing, to: :stopped)
        db.close
      end
      Handler.new(path, admin_id: 100) do |handler|
        actor = PseudoTGUser.new(100, 'Instructor')
        chat = PseudoChat.new(100)
        handler.process_message(@api, PseudoMessage.new(actor, chat, '/enterexam practice'))
        handler.process_message(@api, PseudoMessage.new(actor, chat, '/startexam'))

        assert_equal :reviewing, handler.dbl.exams.find_by_name('practice').state
        assert_includes @api.text!, 'Exam resumed in reviewing mode'
      end
    end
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
      File.write(valid, "\n \t\n===\nOriginal question\n")
      File.write(invalid, "===\nChanged question\n===\n---\nMissing variant\n")

      assert_equal 1, QuestionImporter.new(filename: valid, db: db).import!
      assert_raises(ArgumentError) { QuestionImporter.new(filename: invalid, db: db).import! }
      assert_equal teacher, db.users.find_by_telegram_id(100)
      assert_equal ['Original question'], db.questions.map(&:text)

      File.write(invalid, "\nFirst question without separator\n===\nSecond question\n")
      importer = QuestionImporter.new(filename: invalid, db: db, exam: 'truncated')
      error = assert_raises(ArgumentError) { importer.import! }

      assert_includes error.message, 'Line 2: expected === before the first question'
      assert_nil db.exams.find_by_name('truncated')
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

  it 'respects rate limits reported by a confirmation before draining the queue' do
    db = DBLayer.new(':memory:')
    exam = db.exams.create('exam')
    api = PseudoApi.new
    queue = ExamDeliveries.new(db, api, exam.id, :answering)
    queue.enqueue(200, 'Question')
    response = Faraday::Response.new(status: 429, body: '{"error_code":429,"parameters":{"retry_after":5}}')
    rejection = Telegram::Bot::Exceptions::ResponseError.new(response: response)

    capture_io do
      Time.stub(:now, Time.at(1_000)) do
        assert_equal(1, queue.drain { raise rejection })
        assert_empty api.text
      end
    end
    Time.stub(:now, Time.at(1_006)) do
      assert_equal 0, queue.drain
      assert_includes api.text, '200 : Question'
    end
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
      exam = replacement.exams.create('restored')
      student = replacement.users.upsert(telegram_id: 200, level: :regular, name: 'Restored student')
      replacement.memberships.join(exam.id, student.id)
      replacement.close
      File.rename(replacement_path, path)
      teacher = PseudoTGUser.new(100, 'Instructor')
      chat = PseudoChat.new(100)
      api = PseudoApi.new

      handler.process_message(api, PseudoMessage.new(teacher, chat, '/reload'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/enterexam restored'))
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
    command('/addexam algorithms peer_review')
    command('/addexam systems')
    command('/enterexam algorithms')
    command('/register Instructor')
  end

  after do
    @handler.shutdown
  end

  def command(text, id = 100)
    sender = PseudoTGUser.new(id, "User #{id}")
    @handler.process_message(@api, PseudoMessage.new(sender, PseudoChat.new(id), text))
    @api.text!
  end

  def select_exam(name, id = 100)
    command('/leaveexam', id)
    command(id == 100 ? "/enterexam #{name}" : "/enter #{name}", id)
  end

  it 'allows independent enrollment, submissions, reviews, and grades for two exams' do
    algorithms = @db.exams.find_by_name('algorithms')
    systems = @db.exams.find_by_name('systems')
    command('/addquestion 1 1 Describe a heap.')
    [200, 300, 400].each do |id|
      select_exam('algorithms', id)
      command('/join', id)
    end
    [200, 500, 600].each do |id|
      select_exam('systems', id)
      command('/join', id)
    end

    assert_includes command('/users'), 'User 300'
    refute_includes command('/users'), 'User 500'
    assert_includes command('/startexam systems'), 'Usage: /startexam'
    assert_equal :stopped, @db.exams.find_by_id(systems.id).state
    assert_includes command('/startexam'), '[algorithms] Question 1, variant 1: Describe a heap.'

    select_exam('systems')

    assert_includes command('/addquestion 1 1 Describe a page table.'), 'question added or updated'
    assert_includes command('/startexam'), '[systems] Question 1, variant 1: Describe a page table.'
    assert_includes command('/answer 1 Systems answer', 200), 'Answer recorded'

    command('/leaveexam', 200)

    assert_includes command('/exams', 200), 'systems | peer_review | answering | registration open, joined'
    assert_includes command('/answer 1 Ambiguous', 200), 'Unknown command /answer'

    select_exam('algorithms', 500)

    assert_includes command('/lookup_question 1', 500), "You don't have this question yet"

    select_exam('algorithms', 200)
    select_exam('systems', 500)
    [200, 300, 400].each { |id| command('/answer 1 Algorithms answer', id) }

    assert_includes command('/startreview'), 'At least 3 students'

    select_exam('algorithms')

    assert_includes command('/startreview'), '[algorithms] Review assignment:'

    select_exam('algorithms', 700)

    assert_includes command('/join', 700), 'review has started'

    select_exam('systems', 700)

    assert_includes command('/join', 700), '[systems] Question 1'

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

    assert_includes command('/setgrades'), '[algorithms] Your approx grade is 10'

    [500, 600].each { |id| command('/answer 1 Systems answer', id) }
    select_exam('systems')
    command('/startreview')
    select_exam('systems', 200)
    system_tasks = @db.review_assignments.for_reviewer(user.id, exam_id: systems.id)

    assert_equal 2, system_tasks.size
    assert_includes command("/review #{algorithm_tasks.first.id} 1 Old exam", 200), 'is not your review assignment'
    assert_includes command("/lookup_review #{algorithm_tasks.first.id}", 200), 'is not your review assignment'
    assert_includes command("/review #{system_tasks.first.id} 8 Good", 200), 'You sent 1 out of 2 required reviews'

    assert_equal :grading, @db.exams.find_by_id(algorithms.id).state
    assert_equal :reviewing, @db.exams.find_by_id(systems.id).state
    assert_includes command('/reviewsof 200'), 'Systems answer'

    select_exam('algorithms')

    refute_includes command('/answerstat'), 'User 500'
  end

  it 'rejects unknown types and question assignments across exam boundaries' do
    command('/leaveexam')

    assert_includes command('/addexam homework homework'), 'Unknown exam type'
    assert_nil @db.exams.find_by_name('homework')

    select_exam('algorithms', 200)
    command('/join', 200)
    select_exam('systems')
    command('/addquestion 1 1 A systems question')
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

      migrated.exams.delete('exam')

      assert_empty migrated.exams
      assert_nil migrated.answers.find_by_user_question(9)
      assert_nil migrated.reviews.find_by_assignment(11)
      assert_equal 3, migrated.users.to_a.size
      assert_empty migrated.execute('PRAGMA foreign_key_check')
    ensure
      migrated&.close
    end
  end
end
