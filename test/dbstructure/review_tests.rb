# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for review assignments, submissions, and lookups.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'dblayer'

describe 'Review assignments and submissions' do
  before do
    @db = DBLayer.new(':memory:')
    @exam = @db.exams.create('Exam')
    question = @db.questions.upsert(exam_id: @exam.id, number: 1, variant: 1, text: 'Question')
    author = @db.users.upsert(telegram_id: 100, level: :regular, name: 'Author')
    @reviewer = @db.users.upsert(telegram_id: 200, level: :regular, name: 'Reviewer')
    @question_assignment = @db.user_questions.assign(exam_id: @exam.id, user_id: author.id, question_id: question.id)
    @assignment = @db.review_assignments.assign(reviewer_id: @reviewer.id, user_question_id: @question_assignment.id)
  end

  after do
    @db.close
  end

  it 'stores an assignment separately from a submitted review' do
    assigned_again = @db.review_assignments.assign(reviewer_id: @reviewer.id, user_question_id: @question_assignment.id)

    assert_equal @reviewer.id, @assignment.reviewer_id
    assert_equal @question_assignment.id, @assignment.user_question_id
    assert_equal @assignment, assigned_again
    assert_equal @assignment, @db.review_assignments.find_for_reviewer(@assignment.id, reviewer_id: @reviewer.id)
    assert_nil @db.review_assignments.find_for_reviewer(@assignment.id, reviewer_id: @question_assignment.user_id)
    assert_equal 1, @db.review_assignments.count_for_reviewer(@reviewer.id, exam_id: @exam.id)
    assert_equal 0, @db.reviews.count_for_reviewer(@reviewer.id, exam_id: @exam.id)
    assert_nil @db.reviews.find_by_assignment(@assignment.id)
  end

  it 'finds submitted reviews from the assignment, reviewer, and reviewed question' do
    review = @db.reviews.upsert(assignment_id: @assignment.id, grade: 9, text: 'Good work')

    assert_equal @assignment.id, review.assignment_id
    assert_equal 9, review.grade
    assert_equal 'Good work', review.text
    assert_equal review, @db.reviews.find_by_assignment(@assignment.id)
    assert_equal [review], @db.reviews.for_reviewer(@reviewer.id, exam_id: @exam.id)
    assert_equal [review], @db.reviews.for_user_question(@question_assignment.id)
    assert_includes review.to_s, 'Grade: 9'
    assert_includes review.to_s, 'Text: Good work'
    assert_includes @assignment.to_s, "Reviewer: #{@reviewer.id}"
  end

  it 'updates a submitted review in place' do
    first = @db.reviews.upsert(assignment_id: @assignment.id, grade: 9, text: 'Good work')
    updated = @db.reviews.upsert(assignment_id: @assignment.id, grade: 8, text: 'Updated')

    assert_equal first.id, updated.id
    assert_equal 8, updated.grade
    assert_equal 'Updated', updated.text
    assert_equal 1, @db.reviews.count_for_reviewer(@reviewer.id, exam_id: @exam.id)
  end
end
