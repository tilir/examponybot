# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Handles Telegram commands and coordinates the exam workflow.
#------------------------------------------------------------------------------

require 'tempfile'
require_relative 'dblayer'
require_relative 'exam_deliveries'

N_REVIEWERS = 2

class Handler
  attr_accessor :dbl # test purposes only

  def initialize(dbname, admin_id: nil)
    @dbl = DBLayer.new(dbname)
    @admin_id = admin_id
    return unless block_given?

    begin
      yield self
    ensure
      shutdown
    end
  end

  class Command
    COMMANDS = %w[help register].freeze

    def initialize(api, tguser, dbl, admin_id: nil)
      @api = api
      @tguser = tguser
      @dbl = dbl
      @admin_id = admin_id
    end

    def try_call(meth, *args)
      if self.class::COMMANDS.include?(meth)
        public_send(meth, *args)
        meth == 'exit'
      else
        handle_unknown_command(meth)
        false
      end
    rescue StandardError => e
      handle_error(e)
      false
    end

    def register(name = '')
      name = determine_name(name)
      return register_instructor(name) unless @dbl.users.administrator?

      user = @dbl.users.find_by_telegram_id(@tguser.id)
      return update_existing_user(user, name) if user&.privileged?

      exam = exam_record
      return reply('No exam to register') unless exam
      if %i[reviewing grading].include?(exam.state) || @dbl.exams.registration_closed?(exam.id)
        return reply('Exam not accepting registers now: review has started')
      end
      return update_existing_user(user, name) if user&.regular?

      queue = deliveries(exam, :answering)
      created = @dbl.transaction(:immediate) do
        next unless @dbl.exams.find_by_name(exam.name)&.state == exam.state
        next if @dbl.exams.registration_closed?(exam.id) || @dbl.users.find_by_telegram_id(@tguser.id)&.regular?

        user = @dbl.users.upsert(telegram_id: @tguser.id, level: :regular, name: name)
        assign_questions(user, exam, queue) if exam.state == :answering
        user
      end
      return reply('Registration changed. Check the exam status and try again.') unless created

      log_registration(@tguser.id, name, 'regular')
      queue.drain(chat_id: @tguser.id) if exam.state == :answering
    end

    def help
      @api.send_message(chat_id: @tguser.id, text: help_text)
    end

    private

    def exam_record
      @dbl.exams.find_by_name('exam')
    end

    def determine_name(name)
      name.empty? ? (@tguser.username || @tguser.id.to_s) : name
    end

    def reply(text)
      @api.send_message(chat_id: @tguser.id, text: text)
    end

    def register_instructor(name)
      return reply('The instructor has not registered yet') unless @tguser.id == @admin_id

      created = @dbl.transaction(:immediate) do
        next if @dbl.users.administrator?

        @dbl.users.upsert(telegram_id: @tguser.id, level: :privileged, name: name)
      end
      return reply('An instructor is already registered') unless created

      log_registration(@tguser.id, name, 'privileged')
    end

    def deliveries(exam, stage = exam.state)
      ExamDeliveries.new(@dbl, @api, exam.id, stage)
    end

    def update_existing_user(user, name)
      if user.username == name
        log_already_registered(user.userid, name)
      else
        @dbl.users.update_name(user.id, name)
        log_name_change(user.userid, user.username, name)
      end
    end

    def log_registration(userid, name, type)
      @api.send_message(chat_id: @tguser.id,
                        text: "User #{userid} registered as #{type}: #{name}")
    end

    def log_name_change(userid, old_name, new_name)
      @api.send_message(chat_id: @tguser.id,
                        text: "User #{userid} name changed from #{old_name} to #{new_name}")
    end

    def log_already_registered(userid, name)
      @api.send_message(chat_id: @tguser.id,
                        text: "User #{userid} already registered as #{name}")
    end

    def assign_questions(user, exam, queue)
      Logger.print "Assigning questions for user: #{user.username}"
      n_questions = @dbl.questions.n_questions
      n_variants = @dbl.questions.n_variants
      prng = Random.new
      assigned = @dbl.questions.assigned_to(exam_id: exam.id, user_id: user.id)
                     .to_h { |question| [question.number, question] }

      (1..n_questions).each do |n|
        question = assigned[n] || assign_question(user, exam, n, prng.rand(1..n_variants))
        queue.enqueue(user.userid, question_message(question))
      end
    end

    def assign_question(user, exam, number, variant)
      question = @dbl.questions.find_by_number_and_variant(number, variant)
      raise "Question #{number}/#{variant} not found" unless question

      assignment = @dbl.user_questions.assign(exam_id: exam.id, user_id: user.id, question_id: question.id)
      return question if assignment.question_id == question.id

      @dbl.questions.find_by_id(assignment.question_id)
    end

    def question_message(question)
      "Question #{question.number}, variant #{question.variant}: #{question.text}"
    end

    def send_question(user, question)
      @api.send_message(chat_id: user.userid, text: question_message(question))
    end

    def help_text
      <<~HELP
        Available commands:
        /register [name] - Register yourself as user
        /help - Show this help
      HELP
    end

    def handle_unknown_command(command)
      @api.send_message(
        chat_id: @tguser.id,
        text: <<~TXT
          Unknown command /#{command}
          ---
          #{help_text}
        TXT
      )
    end

    def handle_error(error)
      Logger.error("Command failed for Telegram user #{@tguser.id}: #{error.class}")
      Logger.print(error.backtrace&.join("\n"))
      return if error.is_a?(Faraday::Error) || error.is_a?(Telegram::Bot::Exceptions::ResponseError)

      reply('The bot could not complete the command. Contact the instructor if the problem persists.')
    rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error, IOError, SystemCallError => e
      Logger.error("Could not send command failure to Telegram user #{@tguser.id}: #{e.class}")
    end

  end

  class PrivilegedCommand < Command
    COMMANDS = (Command::COMMANDS + %w[
      users addquestion questions resendquestions addexam startexam stopexam
      startreview setgrades retrydeliveries answerstat answersof reviewstat reviewsof reviewsfor dumpdb reload exit
    ]).freeze

    # interface commands
    def users
      @api.send_message(chat_id: @tguser.id, text: '--- all users ---')
      @dbl.users.each do |usr|
        @api.send_message(chat_id: @tguser.id, text: "#{usr.userid} #{usr.username} #{usr.privlevel}")
      end
      @api.send_message(chat_id: @tguser.id, text: '---')
    end

    def addquestion(rest = '')
      return reply('The question bank is frozen for this exam') if @dbl.questions.frozen_bank?

      fields = rest.match(/\A([1-9]\d{0,8})\s+([1-9]\d{0,8})\s+(\S.*)\z/m)
      return reply('Usage: /addquestion <question number> <variant number> <text>') unless fields

      @dbl.questions.upsert(number: fields[1].to_i, variant: fields[2].to_i, text: fields[3])
      reply('question added or updated')
    end

    def questions
      allq = @dbl.questions.to_a
      @api.send_message(chat_id: @tguser.id, text: '--- all questions ---')
      allq.each do |qst|
        @api.send_message(chat_id: @tguser.id, text: "#{qst.number} #{qst.variant} #{qst.text}")
      end
      @api.send_message(chat_id: @tguser.id, text: '---')

      reply('Question bank must contain consecutive question numbers with the same variants') unless @dbl.questions.valid_count
    end

    def resendquestions(rest = '')
      key = rest.strip
      if key.empty?
        @api.send_message(chat_id: @tguser.id, text: 'Usage: /resendquestions <Telegram ID or registered name>')
        return
      end

      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to resend questions for')
        return
      end

      student = resend_recipient(key)
      return unless student

      questions = @dbl.questions.assigned_to(exam_id: exam.id, user_id: student.id)
      recipient = "#{student.username} (#{student.userid})"
      if questions.empty?
        @api.send_message(chat_id: @tguser.id, text: "No assigned questions for #{recipient}")
        return
      end

      sent = questions.count { |question| send_question(student, question) }
      @api.send_message(chat_id: @tguser.id, text: "Resent #{sent}/#{questions.size} assigned questions to #{recipient}")
    end

    def addexam(_rest = '')
      if @dbl.exams.create('exam')
        @api.send_message(chat_id: @tguser.id, text: 'Exam added')
      else
        @api.send_message(chat_id: @tguser.id, text: 'Exam already exists, currently only one exam possible')
      end
    end

    def startexam(_rest = '')
      exam = exam_record || @dbl.exams.create('exam')
      return reply('Exam currently not in stopped mode') unless exam&.state == :stopped

      queue = deliveries(exam, :answering)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless exam_record&.state == :stopped

        count = @dbl.questions.valid_count
        next false unless count

        @dbl.exams.freeze_questions(exam.id, count)
        @dbl.deliveries.reset(exam.id, :answering)
        @dbl.users.regular.each { |user| assign_questions(user, exam, queue) }
        @dbl.exams.set_state(exam.id, :answering)
      end
      return reply('Exam phase changed while preparing questions') if prepared == :phase_changed
      return reply('Cannot start exam: the question bank is empty or has missing questions or variants') unless prepared

      reply('Exam started, sending questions')
      report_deliveries(queue)
    end

    def stopexam(_rest = '')
      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to stop')
        return
      end
      if exam.state == :stopped
        @api.send_message(chat_id: @tguser.id, text: 'Exam already stopped')
        return
      end
      @dbl.exams.set_state(exam.id, :stopped)
      @api.send_message(chat_id: @tguser.id, text: 'Exam stopped')
    end

    def startreview(rest = '')
      exam = exam_record
      return reply('No exam to start review') unless exam
      legacy_review = exam.state == :reviewing && !@dbl.deliveries.planned?(exam.id, :reviewing)
      return reply('Exam currently not in answering mode') unless exam.state == :answering || legacy_review
      return if deliveries_block_transition?(exam, rest, 'startreview')

      queue = deliveries(exam, :reviewing)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless exam_record&.state == exam.state
        next :phase_changed if legacy_review && @dbl.deliveries.planned?(exam.id, :reviewing)

        students = @dbl.answers.users_with_answers
        next false if students.size <= N_REVIEWERS

        @dbl.deliveries.reset(exam.id, :reviewing)
        students.each_with_index do |student, index|
          peers = students.rotate(index + 1).first(students.size - 1)
          @dbl.answers.for_user(student.id).each { |answer| queue_review_tasks(queue, answer, peers) }
        end
        @dbl.exams.close_registration(exam.id)
        @dbl.exams.set_state(exam.id, :reviewing)
      end
      return reply('Exam phase changed while preparing reviews') if prepared == :phase_changed
      return reply("At least #{N_REVIEWERS + 1} students must submit answers before peer review") unless prepared

      report_deliveries(queue)
    end

    def setgrades(rest = '')
      exam = exam_record
      return reply('No exam to set grades') unless exam
      return reply('Exam currently not in reviewing mode') unless exam.state == :reviewing
      return if deliveries_block_transition?(exam, rest, 'setgrades')

      count = @dbl.exams.question_count(exam.id)
      return reply('Cannot calculate grades without a valid frozen question bank') unless count&.positive?

      queue = deliveries(exam, :grading)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless exam_record&.state == :reviewing

        students = @dbl.answers.users_with_answers
        next false unless review_plan_complete?(students)

        @dbl.deliveries.reset(exam.id, :grading)
        students.each { |user| queue_grade(queue, user, count) }
        @dbl.exams.set_state(exam.id, :grading)
      end
      return reply('Exam phase changed while preparing grades') if prepared == :phase_changed
      return reply('Cannot calculate grades before two peer reviewers are assigned to every answer') unless prepared

      report_deliveries(queue)
    end

    def retrydeliveries(_rest = '')
      exam = exam_record
      return reply('There is no active exam stage') unless exam && exam.state != :stopped

      report_deliveries(deliveries(exam), confirm: true)
    end

    def answerstat(_rest = '')
      stat = @dbl.reports.answer_stats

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
      re = /(.+)/m
      tgid = rest.match(re).to_s
      unless tgid
        @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
        return
      end
      dbuser = @dbl.users.find_by_telegram_id(tgid)
      unless dbuser
        @api.send_message(chat_id: @tguser.id, text: "No such user: #{tgid}")
        return
      end
      apitext = @dbl.answers.for_user(dbuser.id).map do |dbansw|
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

    def reviewstat(_rest = '')
      stat = @dbl.reports.review_stats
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
      re = /(.+)/m
      tgid = rest.match(re).to_s
      unless tgid
        @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
        return
      end
      dbuser = @dbl.users.find_by_telegram_id(tgid)
      unless dbuser
        @api.send_message(chat_id: @tguser.id, text: "No such user: #{tgid}")
        return
      end
      apitext = @dbl.reviews.for_reviewer(dbuser.id).filter_map do |dbreview|
        assignment = @dbl.review_assignments.find_for_reviewer(dbreview.assignment_id, reviewer_id: dbuser.id)
        next unless assignment

        dbansw = @dbl.answers.find_by_user_question(assignment.user_question_id)
        dbqst = @dbl.questions.find_for_user_question(assignment.user_question_id)
        next if dbansw.nil? || dbqst.nil?

        <<~REPORT
          Review:
          ---
          #{dbqst.text}
          ---
          #{dbansw.text}
          ---
          Grade: #{dbreview.grade}
          Text: #{dbreview.text}
        REPORT
      end.join("\n")

      @api.send_message(chat_id: @tguser.id, text: "REVIEWS:\n#{apitext}")
    end

    def reviewsfor(rest = '')
      re = /(.+)/m
      tgid = rest.match(re).to_s
      unless tgid
        @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify tgid')
        return
      end
      reviews = @dbl.reports.reviews_received(tgid)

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

    def dumpdb(_rest = '')
      Tempfile.create('db_dump.txt') do |f|
        f.write(@dbl.dumpdb)
        f.rewind
        @api.send_document(
          chat_id: @tguser.id,
          document: Faraday::UploadIO.new(f.path, 'text/plain'),
          caption: "DB Dump #{Time.now}"
        )
      end
    end

    def reload
      @dbl.reload
      reply('Database reloaded')
    end

    def exit
      true
    end

    private

    def resend_recipient(key)
      students = if key.match?(/\A[0-9]+\z/)
                   user = @dbl.users.find_by_telegram_id(key)
                   user&.regular? ? [user] : []
                 else
                   @dbl.users.regular_by_name(key)
                 end
      return students.first if students.one?

      text = if students.empty?
               "No regular student found for #{key.inspect}"
             else
               "Multiple students match #{key.inspect}. Use a Telegram ID from /users."
             end
      @api.send_message(chat_id: @tguser.id, text: text)
      nil
    end

    def report_deliveries(queue, confirm: false)
      pending = queue.drain
      if pending.positive?
        reply("Pending exam messages: #{pending}. Use /retrydeliveries to resume sending.")
      elsif confirm
        reply('No pending exam messages for this stage')
      end
    end

    def deliveries_block_transition?(exam, rest, command)
      return false if rest.strip == 'force'

      pending = @dbl.deliveries.pending_count(exam.id, exam.state)
      return false if pending.zero?

      reply("#{pending} exam messages are pending. Use /retrydeliveries or /#{command} force to advance anyway.")
      true
    end

    def review_plan_complete?(students)
      students.size > N_REVIEWERS && students.all? do |student|
        @dbl.answers.for_user(student.id).all? do |answer|
          @dbl.review_assignments.reviewers_for_question(answer.user_question_id).size >= N_REVIEWERS
        end
      end
    end

    def queue_grade(queue, user, question_count)
      reviewed = @dbl.reviews.count_for_reviewer(user.id)
      required = @dbl.review_assignments.count_for_reviewer(user.id)
      if reviewed < required
        queue.enqueue(user.userid, "You haven't done your reviewing due.\nDone #{reviewed} of #{required}\nYou will not be graded")
        return
      end

      sum = @dbl.answers.for_user(user.id).sum { |answer| queue_feedback(queue, user.userid, answer) }
      queue.enqueue(user.userid, "Your approx grade is #{(sum.to_f / question_count).round}")
    end

    def queue_feedback(queue, chat_id, answer)
      question = @dbl.questions.find_for_user_question(answer.user_question_id)
      reviews = @dbl.reviews.for_user_question(answer.user_question_id)
      if reviews.empty?
        queue.enqueue(chat_id, "Sorry, answer to question #{question.number} had no reviews")
        return 0
      end

      queue.enqueue(chat_id, "Reviews for your question #{question.number}\n--- Question text ---\n#{question.text}\n")
      reviews.each do |review|
        queue.enqueue(chat_id, "--- Review text ---\n#{review.text}\n-------------------\nReview grade: #{review.grade}\n")
      end
      (reviews.sum(&:grade).to_f / reviews.length).round
    end

    def queue_review_tasks(queue, answer, peers)
      existing_ids = @dbl.review_assignments.reviewers_for_question(answer.user_question_id)
      existing, available = peers.partition { |peer| existing_ids.include?(peer.id) }
      reviewers = existing + available.first([N_REVIEWERS - existing.size, 0].max)
      question = @dbl.questions.find_for_user_question(answer.user_question_id)
      reviewers.each do |reviewer|
        assignment = @dbl.review_assignments.assign(reviewer_id: reviewer.id, user_question_id: answer.user_question_id)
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

    def help_text
      <<~HELP
        /addquestion n v text
        /questions
        /resendquestions <Telegram ID or registered name>
        /users
        /retrydeliveries
        /addexam
        /startexam
        /startreview [force]
        /setgrades [force]
        /stopexam
        /answersof tguser
        /answerstat
        /reviewsof tguser
        /reviewstat
        /reload
        /exit
      HELP
    end
  end

  class NonPrivilegedCommand < Command
    COMMANDS = (Command::COMMANDS + %w[answer lookup_question lookup_answer review lookup_review]).freeze

    def answer(rest = '')
      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to send answer')
        return
      end
      if exam.state != :answering
        @api.send_message(chat_id: @tguser.id, text: 'Exam not accepting answers now')
        return
      end

      re = /(?<qid>\d+)\s+(?<answer>.+)/m
      match = rest.match(re)
      Logger.print "<#{rest}> -> <#{match}>"

      unless match && match[:qid] && match[:answer]
        @api.send_message(chat_id: @tguser.id, text: 'You need to specify question number and answer text')
        return
      end

      n = match[:qid].to_i
      t = match[:answer]

      return unless check_question_number(n)

      uqst = assigned_question(exam, n)

      if uqst.nil?
        @api.send_message(chat_id: @tguser.id, text: "You don't have this question yet.")
        return
      end

      answ = @dbl.answers.upsert(user_question_id: uqst.id, text: t)
      raise 'uqid changed in process' unless answ.user_question_id == uqst.id

      @api.send_message(chat_id: @tguser.id, text: "Answer recorded to #{uqst.id}")
    end

    def lookup_question(rest = '')
      re = /(\d+)/m
      m = rest.match(re).to_a
      n = m[1].to_i

      return unless check_question_number(n)

      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to lookup')
        return
      end

      uqst = assigned_question(exam, n)

      if uqst.nil?
        @api.send_message(chat_id: @tguser.id, text: "You don't have this question yet.")
        return
      end

      qst = @dbl.questions.find_by_id(uqst.question_id)

      if qst.nil?
        @api.send_message(chat_id: @tguser.id, text: "You don't have this question yet.")
        return
      end

      @api.send_message(chat_id: @tguser.id, text: qst.text)
    end

    def lookup_answer(rest = '')
      re = /(\d+)/m
      m = rest.match(re).to_a
      n = m[1].to_i

      unless n
        @api.send_message(chat_id: @tguser.id, text: 'Wrong command format: specify n')
        return
      end

      return unless check_question_number n

      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to lookup')
        return
      end


      if exam.state != :answering
        @api.send_message(chat_id: @tguser.id, text: 'Exam not accepting answers now')
        return
      end

      uqst = assigned_question(exam, n)

      if uqst.nil?
        @api.send_message(chat_id: @tguser.id, text: "You don't have this question yet.")
        return
      end

      answ = @dbl.answers.find_by_user_question(uqst.id)

      if answ.nil?
        @api.send_message(chat_id: @tguser.id, text: "You haven't answered yet.")
        return
      end

      @api.send_message(chat_id: @tguser.id, text: answ.text)
    end

    def review(rest = '')
      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to post review')
        return
      end


      if exam.state != :reviewing
        @api.send_message(chat_id: @tguser.id, text: 'Exam not accepting reviews now')
        return
      end

      re = /(?<urid>\d+)\s+(?<grade>-?\d+)\s+(?<review>.+)/m
      match = rest.match(re)

      Logger.print "<#{rest}> -> <#{match}>"

      unless match && match[:urid] && match[:grade] && match[:review]
        @api.send_message(chat_id: @tguser.id, text: 'You need to specify review number, grade and review text')
        return
      end

      urid = match[:urid].to_i
      g = match[:grade].to_i
      t = match[:review]

      if (g < 1) || (g > 10)
        @api.send_message(chat_id: @tguser.id, text: 'Grade shall be 1 .. 10')
        return
      end

      dbuser = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = @dbl.review_assignments.find_for_reviewer(urid, reviewer_id: dbuser.id)
      unless assignment
        @api.send_message(chat_id: @tguser.id, text: "#{urid} is not your review assignment")
        return
      end

      @dbl.reviews.upsert(assignment_id: assignment.id, grade: g, text: t)
      @api.send_message(chat_id: @tguser.id, text: "Review assignment #{urid} recorded/updated")

      userreq = @dbl.review_assignments.count_for_reviewer(dbuser.id)
      userrevs = @dbl.reviews.count_for_reviewer(dbuser.id)
      @api.send_message(chat_id: @tguser.id, text: "You sent #{userrevs} out of #{userreq} required reviews")
    end

    def lookup_review(rest = '')
      re = /(\d+)/m
      m = rest.match(re).to_a
      urid = m[1].to_i

      exam = exam_record
      unless exam
        @api.send_message(chat_id: @tguser.id, text: 'No exam to post review')
        return
      end


      if exam.state != :reviewing
        @api.send_message(chat_id: @tguser.id, text: 'Exam not accepting reviews now')
        return
      end

      dbuser = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = @dbl.review_assignments.find_for_reviewer(urid, reviewer_id: dbuser.id)
      unless assignment
        @api.send_message(chat_id: @tguser.id, text: "#{urid} is not your review assignment")
        return
      end
      review = @dbl.reviews.find_by_assignment(assignment.id)
      if review.nil?
        @api.send_message(chat_id: @tguser.id, text: "#{urid} review not found")
        return
      end
      @api.send_message(chat_id: @tguser.id, text: "#{urid} review info. Grade: #{review.grade}. Text: #{review.text}")
    end

    private

    def assigned_question(exam, number)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      @dbl.user_questions.find_for_user(exam_id: exam.id, user_id: user.id, number: number)
    end

    def check_question_number(n)
      nn = @dbl.questions.n_questions
      if (n > nn) || (n < 1)
        @api.send_message(chat_id: @tguser.id,
                          text: "Question have incorrect number #{n}. Allowed range: [1 .. #{nn}].")
        return false
      end
      true
    end

    def help_text
      <<~HELP
        /register [name] -- change your name.
        /answer n text -- send answer to nth question in your exam ticket. Text can be multi-line.
        /lookup_question n -- lookup your nth question.
        /lookup_answer n -- lookup your answer to nth question.
        /review r grade text -- send review assignment r, set grade (from 1 to 10), send explanation.
        /lookup_review r -- lookup your review assignment in r's review.
      HELP
    end
  end

  # returns true if we need to exit
  def process_message(api, message)
    Logger.print "process_message: #{message.text}"

    Logger.print 'nil message' if message.text.nil?
    return false if message.text.nil?

    Logger.print 'incorrect message' unless message.text.start_with?('/')
    return false unless message.text.start_with?('/')

    match = message.text.match(/\A\/([a-z][a-z0-9_]*)(?:\s+(.*))?\z/m)
    return false unless match

    command, rest = match.captures
    tguser = message.from
    tgchat = message.chat
    Logger.print "C: /#{command} from <#{tguser.id}> in chat <#{tgchat.id}> with rest <#{rest}>"
    cmnd = get_command(api, tguser)
    rest.nil? || rest.empty? ? cmnd.try_call(command) : cmnd.try_call(command, rest)
  end

  def shutdown
    @dbl.close
  end

  private

  def get_command(api, tguser)
    dbuser = @dbl.users.find_by_telegram_id(tguser.id)

    # case when no user present
    return Command.new(api, tguser, @dbl, admin_id: @admin_id) unless dbuser

    # regular case
    case UserStates.to_sym(dbuser.privlevel)
    when :nonexistent
      Command.new(api, tguser, @dbl, admin_id: @admin_id)
    when :privileged
      PrivilegedCommand.new(api, tguser, @dbl)
    else
      NonPrivilegedCommand.new(api, tguser, @dbl)
    end
  end
end
