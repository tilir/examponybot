# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Instructor commands for inspecting exam submissions and reviews.
#------------------------------------------------------------------------------

module InstructorReports
  def answerstat(rest = '')
    exam, arguments = exam_context(rest)
    return unless exam
    return reply('Usage: /answerstat') unless arguments.empty?

    stat = @dbl.reports.answer_stats(exam.id)

    apitext = stat.map do |student|
      <<~REPORT
        Student: @#{student[:username]} (#{student[:telegram_id]})
        Answers submitted: #{student[:total_answers]}
        Answered questions: #{student[:answered_questions].join(', ')}
        ---
      REPORT
    end.join("\n")

    @api.send_message(chat_id: @tguser.id, text: "ANSWERS:\n#{apitext}")
  end

  def answersof(rest = '')
    exam, tgid = exam_context(rest)
    return unless exam

    if tgid.empty?
      @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
      return
    end
    dbuser = @dbl.users.find_by_telegram_id(tgid)
    unless dbuser
      @api.send_message(chat_id: @tguser.id, text: "No such user: #{tgid}")
      return
    end
    apitext = @dbl.answers.for_user(dbuser.id, exam_id: exam.id).map do |dbansw|
      dbqst = @dbl.questions.find_for_user_question(dbansw.user_question_id)
      <<~REPORT
        Question:
        ---
        #{dbqst.text}
        ---
        #{dbansw.text}
      REPORT
    end.join("\n")

    apitext = "+++ ANSWERS +++\n#{apitext}"

    apitext.scan(/.{1,1000}/m) do |chunk|
      @api.send_message(chat_id: @tguser.id, text: chunk.to_s)
    end
  end

  def reviewstat(rest = '')
    exam, arguments = exam_context(rest)
    return unless exam
    return reply('Usage: /reviewstat') unless arguments.empty?

    stat = @dbl.reports.review_stats(exam.id)
    apitext = stat.map do |student|
      <<~REPORT
        Student: @#{student[:username]} (#{student[:telegram_id]})
        Reviews submitted: #{student[:total_reviews]}
        Answers reviewed: #{student[:reviewed_answers].join(', ')}
        ---
      REPORT
    end.join("\n")

    @api.send_message(chat_id: @tguser.id, text: "REVIEWS:\n#{apitext}")
  end

  def reviewsof(rest = '')
    exam, tgid = exam_context(rest)
    return unless exam

    if tgid.empty?
      @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
      return
    end
    dbuser = @dbl.users.find_by_telegram_id(tgid)
    unless dbuser
      @api.send_message(chat_id: @tguser.id, text: "No such user: #{tgid}")
      return
    end
    reviews = @dbl.reviews.for_reviewer(dbuser.id, exam_id: exam.id)
    apitext = reviews.filter_map { |review| written_review(exam, dbuser, review) }.join("\n")

    @api.send_message(chat_id: @tguser.id, text: "REVIEWS:\n#{apitext}")
  end

  def written_review(exam, reviewer, review)
    assignment = @dbl.review_assignments.find_for_reviewer(
      review.assignment_id, reviewer_id: reviewer.id, exam_id: exam.id
    )
    return unless assignment

    answer = @dbl.answers.find_by_user_question(assignment.user_question_id)
    question = @dbl.questions.find_for_user_question(assignment.user_question_id)
    return unless answer && question

    <<~REPORT
      Review:
      ---
      #{question.text}
      ---
      #{answer.text}
      ---
      Grade: #{review.grade}
      Text: #{review.text}
    REPORT
  end
  private :written_review

  def reviewsfor(rest = '')
    exam, tgid = exam_context(rest)
    return unless exam

    if tgid.empty?
      @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
      return
    end
    reviews = @dbl.reports.reviews_received(tgid, exam_id: exam.id)

    apitext = reviews.map do |review|
      <<~REVIEW
        *Review ##{review[:id]}*
        ---
        *Question #{review[:question]}*
        #{review[:text]}

        *Grade*: #{review[:grade]}
        *From*: #{review[:reviewer_name]}
        ---
      REVIEW
    end.join("\n")

    if reviews.empty?
      @api.send_message(chat_id: @tguser.id, text: 'No reviews received yet')
    else
      @api.send_message(
        chat_id: @tguser.id,
        text: "*Your Reviews*\n\n#{apitext}"
      )
    end
  end
end
