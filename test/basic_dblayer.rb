# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Integration tests for the database collections using in-memory SQLite.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe 'Database Layer' do
  before do
    @db = DBLayer.new(':memory:')
  end

  after do
    @db.close
  end

  describe 'User operations' do
    it 'adds and retrieves a user' do
      user = @db.users.upsert(telegram_id: 123, level: UserStates.to_i(:regular), name: 'Alice')

      assert_kind_of Integer, user.id

      found = @db.users.find_by_telegram_id(123)

      assert_equal 'Alice', found.username
      assert_equal UserStates.to_i(:regular), found.privlevel
    end

    it 'updates existing user' do
      user1 = @db.users.upsert(telegram_id: 123, level: UserStates.to_i(:regular), name: 'Alice')
      user2 = @db.users.upsert(telegram_id: 123, level: UserStates.to_i(:privileged), name: 'Alice Updated')

      assert_equal user1.id, user2.id
      assert_equal 'Alice Updated', user2.username
      assert_predicate user2, :privileged?
    end
  end

  describe 'Question operations' do
    before { @exam = @db.exams.create('Test Exam') }

    it 'adds and finds a question' do
      q = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'What is Ruby?')
      found = @db.questions.find_by_number_and_variant(1, 1, exam_id: @exam.id)

      assert_equal q.text, found.text
    end

    it 'updates existing question' do
      q1 = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Old text')
      q2 = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'New text')

      assert_equal q1.id, q2.id
      assert_equal 'New text', q2.text
    end
  end

  describe 'Exam operations' do
    it 'creates and manages exams' do
      exam = @db.exams.create('Final Exam')

      assert_equal :stopped, exam.state

      exam = @db.exams.set_state(exam.id, :answering)

      assert_equal :answering, exam.state
    end
  end

  describe 'UserQuestion operations' do
    before do
      @user = @db.users.upsert(telegram_id: 1, level: UserStates.to_i(:regular), name: 'Test User')
      @exam = @db.exams.create('Test Exam')
      @question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Q?')
    end

    it 'links user with question' do
      uq = @db.user_questions.assign(exam_id: @exam.id, user_id: @user.id, question_id: @question.id)

      assert_equal @question.id, uq.question_id
    end

    it 'finds user questions by number' do
      @db.user_questions.assign(exam_id: @exam.id, user_id: @user.id, question_id: @question.id)
      found = @db.user_questions.find_for_user(exam_id: @exam.id, user_id: @user.id, number: 1)

      assert_equal @question.id, found.question_id
    end
  end

  describe 'Answer operations' do
    before do
      user = @db.users.upsert(telegram_id: 1, level: 1, name: 'U')
      @exam = @db.exams.create('E')
      question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Q')
      @uq = @db.user_questions.assign(exam_id: @exam.id, user_id: user.id, question_id: question.id)
    end

    it 'records and finds answers' do
      answer = @db.answers.upsert(user_question_id: @uq.id, text: '42')

      assert_equal '42', answer.text

      found = @db.answers.find_by_user_question(@uq.id)

      assert_equal answer.text, found.text
    end
  end

  describe 'Review operations' do
    before do
      user = @db.users.upsert(telegram_id: 1, level: 1, name: 'Student')
      reviewer = @db.users.upsert(telegram_id: 2, level: UserStates.to_i(:privileged), name: 'Teacher')
      @exam = @db.exams.create('E')
      question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Q')
      @uq = @db.user_questions.assign(exam_id: @exam.id, user_id: user.id, question_id: question.id)
      @assignment = @db.review_assignments.assign(reviewer_id: reviewer.id, user_question_id: @uq.id)
    end

    it 'creates and queries reviews' do
      review = @db.reviews.upsert(assignment_id: @assignment.id, grade: 5, text: 'Good work')

      assert_equal 5, review.grade

      found = @db.reviews.find_by_assignment(@assignment.id)

      assert_equal review.text, found.text
    end

    it 'counts reviews per reviewer' do
      @db.reviews.upsert(assignment_id: @assignment.id, grade: 4, text: 'Not bad')

      assert_equal 1, @db.reviews.count_for_reviewer(@assignment.reviewer_id, exam_id: @exam.id)
    end
  end
end
