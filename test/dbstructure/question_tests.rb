# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for question lookup, enumeration, and updates to assigned questions.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe DBCollections::Questions do
  before do
    @db = DBLayer.new(':memory:')
    @exam = @db.exams.create('Exam')
  end

  after do
    @db.close
  end

  it 'supports Enumerable and looks up a question by number and variant' do
    question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 2, text: 'Question text')

    assert_equal [question.id], @db.questions.each.map(&:id)
    assert_equal(question, @db.questions.find { |item| item.variant == 2 })
    assert_equal question, @db.questions.find_by_number_and_variant(1, 2, exam_id: @exam.id)
    assert_nil @db.questions.find_by_number_and_variant(1, 1, exam_id: @exam.id)
  end

  it 'rejects incomplete questions before inserting a row' do
    assert_raises(ArgumentError) { @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: nil) }
    refute_predicate @db.questions, :any?
  end

  it 'updates an assigned question without replacing its database row' do
    @db.execute('PRAGMA foreign_keys = ON')
    user = @db.users.upsert(telegram_id: 42, level: :regular, name: 'Student')
    question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Original')
    assignment = @db.user_questions.assign(exam_id: @exam.id, user_id: user.id, question_id: question.id)

    updated = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Updated')

    assert_equal question.id, updated.id
    assert_equal assignment, @db.user_questions.find_by_id(assignment.id)
    assert_equal updated, @db.questions.find_for_user_question(assignment.id)
  end
end
