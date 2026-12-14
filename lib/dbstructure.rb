# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# In-memory records for users, exams, questions, assignments, and results.
#------------------------------------------------------------------------------

require_relative 'examstate'
require_relative 'exam_workflows'
require_relative 'userstate'

User = Data.define(:id, :userid, :username, :privlevel) do
  UserStates::STATES.each_key do |state|
    define_method("#{state}?") { privlevel == UserStates.to_i(state) }
  end

  def level
    UserStates.to_sym(privlevel)
  end

  def to_s
    <<~TEXT.chomp
      User: #{id || '(not in DB)'}
      \tUserID: #{userid}
      \tUsername: #{username || '(none)'}
      \tPrivilege: #{level} (#{privlevel})
    TEXT
  end
end

Question = Data.define(:id, :number, :variant, :text) do
  def to_s
    <<~TEXT.chomp
      Question #{id}:
      \tNumber:  #{number}
      \tVariant: #{variant}
      \tText:    #{text}
    TEXT
  end
end

Exam = Data.define(:id, :state_code, :name, :type) do
  def state
    ExamStates.to_sym(state_code)
  end

  def workflow
    ExamWorkflows.fetch(type)
  end

  def to_s
    <<~TEXT.chomp
      Exam: #{id}
      \tName: #{name}
      \tType: #{type}
      \tState: #{state} (#{state_code})
    TEXT
  end
end

UserQuestion = Data.define(:id, :exam_id, :user_id, :question_id) do
  def to_s
    <<~TEXT.chomp
      UserQuestion #{id}:
      \tExam: #{exam_id}
      \tUser: #{user_id}
      \tQuestion: #{question_id}
    TEXT
  end
end

Answer = Data.define(:id, :user_question_id, :text) do
  def to_s
    <<~TEXT.chomp
      Answer #{id}:
      \tUserQuestion: #{user_question_id}
      \tText: #{text}
    TEXT
  end
end

ReviewAssignment = Data.define(:id, :reviewer_id, :user_question_id) do
  def to_s
    <<~TEXT.chomp
      UserReview #{id}:
      \tReviewer: #{reviewer_id}
      \tUserQuestion: #{user_question_id}
    TEXT
  end
end

Review = Data.define(:id, :assignment_id, :grade, :text) do
  def to_s
    <<~TEXT.chomp
      Review #{id}:
      \tAssignment: #{assignment_id}
      \tGrade: #{grade}
      \tText: #{text}
    TEXT
  end
end
