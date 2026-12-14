# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for Telegram command handling and registration.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/spec'
require 'minitest/mock'
require 'ostruct'
require 'handlers'
require 'pseudoapi'

# Configure once at the beginning (disable for clean test output)
Logger.set_verbose(false)

describe Handler::Command do
  let(:dbname) { ':memory:' }
  let(:dbl) { DBLayer.new(dbname) }
  let(:tguser) { OpenStruct.new(id: 123, username: 'testuser') }

  before do
    dbl.clear_all! if dbl.respond_to?(:clear_all!)
  end

  it 'lets the configured instructor set a name' do
    dbl.users.bootstrap_administrator(tguser.id)
    mock_api = Minitest::Mock.new
    cmd = Handler::Command.new(mock_api, tguser, dbl)
    mock_api.expect(:send_message, nil) do |h|
      # puts ""
      # puts "+++ #{h[:text]}"
      h[:chat_id] == tguser.id && h[:text].include?('Test Name')
    end

    cmd.register('Test Name')

    dbuser = dbl.users.find_by_telegram_id(tguser.id)

    assert_equal :privileged, UserStates.to_sym(dbuser.privlevel)
    assert_equal 'Test Name', dbuser.username
    mock_api.verify
  end

  it 'registers next users as regular' do
    dbl.users.bootstrap_administrator(tguser.id)
    dbl.exams.create('exam')
    mock_api = Minitest::Mock.new

    tguser2 = OpenStruct.new(id: 456, username: 'second')

    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == tguser2.id && h[:text].include?('XXX')
    end
    session = Handler::Session.new('exam')
    Handler::NonPrivilegedCommand.new(mock_api, tguser2, dbl, session: session).register('XXX')

    dbuser = dbl.users.find_by_telegram_id(tguser2.id)

    assert_equal :regular, UserStates.to_sym(dbuser.privlevel)
    mock_api.verify
  end

  it 'uses username if name is not given' do
    dbl.users.bootstrap_administrator(tguser.id)
    mock_api = Minitest::Mock.new

    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('testuser')
    end

    cmd = Handler::Command.new(mock_api, tguser, dbl)
    cmd.register

    assert_equal 'testuser', dbl.users.find_by_telegram_id(tguser.id).username
    mock_api.verify
  end

  it 'uses userid as fallback name' do
    dbl.users.bootstrap_administrator(tguser.id)
    tguser_no_username = OpenStruct.new(id: 123, username: nil)
    mock_api = Minitest::Mock.new
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('123')
    end

    cmd = Handler::Command.new(mock_api, tguser_no_username, dbl)
    cmd.register

    assert_equal '123', dbl.users.find_by_telegram_id(tguser.id).username
    mock_api.verify
  end

  it 'changes an existing student name without drawing a new variant during the exam' do
    exam = dbl.exams.create('exam')
    dbl.exams.set_state(exam.id, :answering)
    dbl.users.upsert(telegram_id: 100, level: :privileged, name: 'Teacher')
    user = dbl.users.upsert(telegram_id: 123, level: :regular, name: 'user')
    dbl.questions.upsert(exam_id: exam.id, number: 1, variant: 1, text: 'Q1')
    original = dbl.questions.upsert(exam_id: exam.id, number: 1, variant: 2, text: 'Q2')
    dbl.memberships.join(exam.id, user.id)
    assignment = dbl.user_questions.assign(exam_id: exam.id, user_id: user.id, question_id: original.id)
    mock_api = Minitest::Mock.new
    mock_api.expect(:send_message, nil, chat_id: 123, text: 'User 123 name changed from user to New Name')

    session = Handler::Session.new(exam.name)
    cmd = Handler::NonPrivilegedCommand.new(mock_api, tguser, dbl, session: session)
    cmd.register('New Name')

    mock_api.verify
    assert_equal 'New Name', dbl.users.find_by_telegram_id(123).username
    assert_equal [assignment], dbl.user_questions.all
  end
end

describe 'Resending assigned questions' do
  before do
    @handler = Handler.new(':memory:')
    @db = @handler.dbl
    @api = PseudoApi.new
    @chat = PseudoChat.new(1)
    @teacher = PseudoTGUser.new(100, 'Teacher')
    @student = PseudoTGUser.new(200, 'student')
    @db.users.upsert(telegram_id: @teacher.id, level: :privileged, name: 'Teacher')
    @student_record = @db.users.upsert(telegram_id: @student.id, level: :regular, name: 'Иван Петров')
    @exam = @db.exams.create('exam')
    @db.memberships.join(@exam.id, @student_record.id)
    run_command('/enterexam exam')
    run_command('/enter exam', @student)
  end

  after do
    @handler.shutdown
  end

  def assign_variant(number, variant, text, student = @student_record)
    question = @db.questions.upsert(exam_id: @exam.id, number: number, variant: variant, text: text)
    @db.user_questions.assign(exam_id: @exam.id, user_id: student.id, question_id: question.id)
  end

  def run_command(text, sender = @teacher)
    @handler.process_message(@api, PseudoMessage.new(sender, @chat, text))
    @api.text!
  end

  it 'resends only the saved variants to the requested Telegram ID in question order' do
    assign_variant(2, 1, 'Second question')
    assign_variant(1, 2, 'First question')
    other_student = @db.users.upsert(telegram_id: 300, level: :regular, name: 'Other Student')
    assign_variant(1, 1, 'Other variant', other_student)
    @db.exams.set_state(@exam.id, :reviewing)
    @db.execute('PRAGMA query_only = ON')

    output = run_command('/resendquestions 200')

    assert_equal <<~TEXT, output
      200 : Question 1, variant 2: First question
      200 : Question 2, variant 1: Second question
      100 : Resent 2/2 assigned questions to Иван Петров (200)
    TEXT
  end

  it 'finds a student by an exact name with spaces' do
    assign_variant(1, 2, 'First question')

    assert_includes run_command('/resendquestions Иван Петров'), '200 : Question 1, variant 2: First question'
  end

  it 'shows only the saved variants for the selected exam and replies only to the instructor' do
    assign_variant(2, 1, 'Second question')
    assign_variant(1, 2, 'First question')
    other_exam = @db.exams.create('other')
    @db.memberships.join(other_exam.id, @student_record.id)
    question = @db.questions.upsert(exam_id: other_exam.id, number: 1, variant: 1, text: 'Other exam question')
    @db.user_questions.assign(exam_id: other_exam.id, user_id: @student_record.id, question_id: question.id)
    @db.execute('PRAGMA query_only = ON')

    expected = <<~TEXT
      100 : Assigned questions for Иван Петров (200)
      Question 1, variant 2: First question
      Question 2, variant 1: Second question
    TEXT

    assert_equal expected, run_command('/questionsof 200')
    assert_equal expected, run_command('/questionsof Иван Петров')
    assert_includes run_command('/questionsof 200', @student), 'Unknown command /questionsof'
  end

  it 'asks for an ID when several students have the same registered name' do
    assign_variant(1, 2, 'First question')
    other = @db.users.upsert(telegram_id: 300, level: :regular, name: @student_record.username)
    @db.memberships.join(@exam.id, other.id)

    assert_equal "100 : Multiple students match \"Иван Петров\". Use a Telegram ID from /users.\n",
                 run_command('/resendquestions Иван Петров')
  end

  it 'reports missing students and assignments' do
    assert_equal "100 : No student found in this exam for \"999\"\n", run_command('/resendquestions 999')
    assert_equal "100 : No student found in this exam for \"100\"\n", run_command('/resendquestions 100')
    assert_equal "100 : No assigned questions for Иван Петров (200)\n", run_command('/resendquestions 200')
  end

  it 'exposes the command only to instructors' do
    assign_variant(1, 2, 'First question')

    assert_includes run_command('/help'), '/resendquestions'

    output = run_command('/resendquestions 200', @student)

    assert_includes output, 'Unknown command /resendquestions'
    refute_includes output, 'First question'
  end

  it 'reports how many questions Telegram accepted when a send fails' do
    assign_variant(1, 2, 'First question')
    assign_variant(2, 1, 'Second question')
    send_message = @api.method(:send_message)
    transport = lambda do |chat_id:, text:|
      send_message.call(chat_id: chat_id, text: text) unless chat_id == @student.id && text.include?('First question')
    end

    output = @api.stub(:send_message, transport) { run_command('/resendquestions 200') }

    assert_includes output, '200 : Question 2, variant 1: Second question'
    assert_includes output, '100 : Resent 1/2 assigned questions to Иван Петров (200)'
  end

  it 'reuses saved assignments when an instructor starts the exam again' do
    @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Other variant')
    assignment = assign_variant(1, 2, 'Original variant')
    @db.exams.set_state(@exam.id, :answering)

    run_command('/stopexam')
    output = run_command('/startexam')

    assert_includes output, '200 : Question 1, variant 2: Original variant'
    refute_includes output, 'Other variant'
    assert_equal [assignment], @db.user_questions.all
  end

  it 'uses the first of several legacy assignments for lookup, answers, and resending' do
    original = assign_variant(1, 2, 'Original variant')
    duplicate = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Extra variant')
    @db.execute('INSERT INTO userquestions (exam, user, question) VALUES (?, ?, ?)',
                @exam.id, @student_record.id, duplicate.id)
    @db.exams.set_state(@exam.id, :answering)
    assignments = @db.user_questions.all

    assert_equal "200 : Original variant\n", run_command('/lookup_question 1', @student)
    assert_equal "200 : Answer recorded to #{original.id}\n", run_command('/answer 1 My answer', @student)
    assert_equal 'My answer', @db.answers.find_by_user_question(original.id).text

    output = run_command('/resendquestions 200')

    assert_includes output, '200 : Question 1, variant 2: Original variant'
    refute_includes output, 'Extra variant'
    assert_equal assignments, @db.user_questions.all
  end
end
