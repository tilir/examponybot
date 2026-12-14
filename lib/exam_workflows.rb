# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Exam types and the actions each type allows in each phase.
#------------------------------------------------------------------------------

module ExamWorkflows
  class PeerReview
    TYPE = 'peer_review'
    REVIEWERS = 2
    ACTIONS = {
      stopped: %i[join start],
      answering: %i[join submit receive_questions start_review],
      reviewing: %i[review grade],
      grading: []
    }.transform_values(&:freeze).freeze
    TRANSITIONS = {
      start: :answering,
      start_review: :reviewing,
      grade: :grading,
      stop: :stopped
    }.freeze

    def self.allows?(phase, action)
      ACTIONS.fetch(phase).include?(action)
    end

    def self.next_phase(action)
      TRANSITIONS[action]
    end

    def self.enough_reviewers?(participants)
      participants.size > REVIEWERS
    end

    def self.minimum_participants
      REVIEWERS + 1
    end

    def initialize(db, exam)
      @db = db
      @exam = exam
    end

    def record_answer(question, text)
      @db.answers.upsert(user_question_id: question.id, text: text)
    end

    def record_review(assignment, grade, text)
      @db.reviews.upsert(assignment_id: assignment.id, grade: grade, text: text)
    end

    def plan_reviews(queue)
      students = participants
      return unless self.class.enough_reviewers?(students)

      @db.deliveries.reset(@exam.id, self.class.next_phase(:start_review))
      queue_reviews(queue, students)
      @db.exams.close_registration(@exam.id)
      :prepared
    end

    def plan_grades(queue, question_count)
      students = participants
      return unless self.class.enough_reviewers?(students) && review_plan_complete?(students)

      @db.deliveries.reset(@exam.id, self.class.next_phase(:grade))
      students.each { |student| queue_grade(queue, student, question_count) }
      :prepared
    end

    private

    def participants
      @db.answers.users_with_answers(exam_id: @exam.id)
    end

    def answers_for(student)
      @db.answers.for_user(student.id, exam_id: @exam.id)
    end

    def reviewer_ids(answer)
      @db.review_assignments.reviewers_for_question(answer.user_question_id)
    end

    def review_plan_complete?(students)
      students.all? { |student| answers_for(student).all? { |answer| reviewer_ids(answer).size >= REVIEWERS } }
    end

    def queue_reviews(queue, students)
      students.each_with_index do |student, index|
        peers = students.rotate(index + 1).first(students.size - 1)
        answers_for(student).each { |answer| queue_review_tasks(queue, answer, peers) }
      end
    end

    def queue_review_tasks(queue, answer, peers)
      ids = reviewer_ids(answer)
      existing, available = peers.partition { |peer| ids.include?(peer.id) }
      question = @db.questions.find_for_user_question(answer.user_question_id)
      (existing + available.first([REVIEWERS - existing.size, 0].max)).each do |reviewer|
        assignment = @db.review_assignments.assign(reviewer_id: reviewer.id, user_question_id: answer.user_question_id)
        queue.enqueue(reviewer.userid, <<~TEXT)
          Review assignment: #{assignment.id}
          --- Question ---
          #{question.text}
          --- Answer ---
          #{answer.text}
        TEXT
        queue.enqueue(reviewer.userid, "You was assigned review #{assignment.id}. Please review it thoroughly.")
      end
    end

    def queue_grade(queue, user, question_count)
      reviewed = @db.reviews.count_for_reviewer(user.id, exam_id: @exam.id)
      required = @db.review_assignments.count_for_reviewer(user.id, exam_id: @exam.id)
      if reviewed < required
        queue.enqueue(user.userid, <<~TEXT.chomp)
          You haven't done your reviewing due.
          Done #{reviewed} of #{required}
          You will not be graded
        TEXT
        return
      end

      sum = answers_for(user).sum { |answer| queue_feedback(queue, user.userid, answer) }
      queue.enqueue(user.userid, "Your approx grade is #{(sum.to_f / question_count).round}")
    end

    def queue_feedback(queue, chat_id, answer)
      question = @db.questions.find_for_user_question(answer.user_question_id)
      reviews = @db.reviews.for_user_question(answer.user_question_id)
      if reviews.empty?
        queue.enqueue(chat_id, "Sorry, answer to question #{question.number} had no reviews")
        return 0
      end

      queue.enqueue(chat_id, "Reviews for your question #{question.number}\n--- Question text ---\n#{question.text}\n")
      reviews.each do |review|
        queue.enqueue(chat_id, <<~TEXT)
          --- Review text ---
          #{review.text}
          -------------------
          Review grade: #{review.grade}
        TEXT
      end
      (reviews.sum(&:grade).to_f / reviews.length).round
    end
  end

  DEFAULT = PeerReview::TYPE
  TYPES = { DEFAULT => PeerReview }.freeze

  def self.fetch(type)
    TYPES.fetch(type.to_s) { raise ArgumentError, "Unknown exam type #{type.inspect}" }
  end

  def self.valid?(type)
    TYPES.key?(type.to_s)
  end
end
