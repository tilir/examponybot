# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for question assignments, answers, and transaction rollback.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe 'Question assignments and answers' do
  before do
    @db = DBLayer.new(':memory:')
    @exam = @db.exams.create('Exam')
    @user = @db.users.upsert(telegram_id: 100, level: :regular, name: 'Student')
    @db.memberships.join(@exam.id, @user.id)
    @question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Question')
  end

  after do
    @db.close
  end

  def assign_question
    @db.user_questions.assign(exam_id: @exam.id, user_id: @user.id, question_id: @question.id)
  end

  it 'finds a question assignment without issuing a new assignment' do
    assert_nil @db.user_questions.find_for_user(exam_id: @exam.id, user_id: @user.id, number: 1)
    assignment = assign_question

    assert_equal @exam.id, assignment.exam_id
    assert_equal @user.id, assignment.user_id
    assert_equal @question.id, assignment.question_id
    assert_equal assignment, @db.user_questions.find_for_user(exam_id: @exam.id, user_id: @user.id, number: 1)
    assert_equal assignment, assign_question
    assert_equal [assignment], @db.user_questions.all
  end

  it 'keeps the first assignment when asked to assign another variant of the same question' do
    first = assign_question
    other_variant = @db.questions.upsert(exam_id: @exam.id, number: @question.number, variant: 2,
                                         text: 'Another variant')
    second = @db.user_questions.assign(exam_id: @exam.id, user_id: @user.id, question_id: other_variant.id)

    assert_equal first, second
    assert_equal [first], @db.user_questions.all
  end

  it 'returns nil for an unanswered question' do
    assignment = assign_question

    assert_nil @db.answers.find_by_user_question(assignment.id)
    assert_empty @db.answers.for_user(@user.id, exam_id: @exam.id)
  end

  it 'finds existing answers without writing to the database' do
    assignment = assign_question
    answer = @db.answers.upsert(user_question_id: assignment.id, text: 'First answer')
    @db.execute('PRAGMA query_only = ON')

    assert_equal assignment.id, answer.user_question_id
    assert_equal 'First answer', answer.text
    assert_equal answer, @db.answers.find_by_user_question(assignment.id)
    assert_equal [answer], @db.answers.for_user(@user.id, exam_id: @exam.id)
    assert_equal [@user], @db.answers.users_with_answers(exam_id: @exam.id)
  end

  it 'updates an answer in place' do
    assignment = assign_question
    first = @db.answers.upsert(user_question_id: assignment.id, text: 'First')
    updated = @db.answers.upsert(user_question_id: assignment.id, text: 'Updated')

    assert_equal first.id, updated.id
    assert_equal 'Updated', updated.text
    assert_equal [updated], @db.answers.for_user(@user.id, exam_id: @exam.id)
  end

  it 'rolls back assignments and answers together in an outer transaction' do
    assert_raises(RuntimeError) do
      @db.transaction(:immediate) do
        assignment = assign_question
        @db.answers.upsert(user_question_id: assignment.id, text: 'Rolled back')
        raise 'Cancel exam changes'
      end
    end

    assert_empty @db.user_questions.all
    assert_empty @db.answers.for_user(@user.id, exam_id: @exam.id)
  end
end
