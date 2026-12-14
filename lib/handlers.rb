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
    COMMANDS = %w[help register exams join].freeze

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

      all_exams = @dbl.exams.all
      return reply('No exam to register') if all_exams.empty?
      return enroll(all_exams.first, name) if all_exams.one?

      if user&.regular?
        update_existing_user(user, name)
      else
        @dbl.users.upsert(telegram_id: @tguser.id, level: :regular, name: name)
        log_registration(@tguser.id, name, 'regular')
      end
      reply('Use /exams to see exam codes and /join <exam code> to register for one.')
    end

    def exams
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      joined = user ? @dbl.memberships.exams_for(user.id) : []
      available = @dbl.exams.all
      return reply('No exams yet') if available.empty?

      reply(available.map do |exam|
        details = registration_open?(exam) ? 'registration open' : 'registration closed'
        details += ', joined' if joined.include?(exam.id)
        "#{exam.name} | #{exam.type} | #{exam.state} | #{details}"
      end.join("\n"))
    end

    def join(rest = '')
      return reply('The instructor has not registered yet') unless @dbl.users.administrator?
      return reply('Instructors cannot enroll as students') if @dbl.users.find_by_telegram_id(@tguser.id)&.privileged?

      code, name = rest.strip.split(/\s+/, 2)
      return reply('Usage: /join <exam code> [name]') unless code

      exam = @dbl.exams.find_by_name(code)
      return reply("Unknown exam #{code.inspect}. Use /exams to list exam codes.") unless exam

      enroll(exam, name, preserve_name: name.nil?)
    end

    def help
      @api.send_message(chat_id: @tguser.id, text: help_text)
    end

    private

    def exam_context(rest = '', missing: 'No exam')
      code, arguments = rest.strip.split(/\s+/, 2)
      explicit = @dbl.exams.find_by_name(code) if code
      return [explicit, arguments.to_s] if explicit

      available = @dbl.exams.all
      return [available.first, rest.strip] if available.one?

      reply(available.empty? ? missing : 'Specify an exam code from /exams')
      nil
    end

    def registration_open?(exam)
      exam.workflow.allows?(exam.state, :join) && !@dbl.exams.registration_closed?(exam.id)
    end

    def enroll(exam, name, preserve_name: false)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      name = preserve_name && user ? user.username : determine_name(name.to_s)
      return reply('Exam not accepting registers now: review has started') unless registration_open?(exam)

      queue = deliveries(exam)
      result = @dbl.transaction(:immediate) do
        current = @dbl.exams.find_by_id(exam.id)
        next unless current && current.state == exam.state && registration_open?(current)

        user = @dbl.users.find_by_telegram_id(@tguser.id)
        next :existing if user && @dbl.memberships.member?(exam.id, user.id)

        user = @dbl.users.upsert(telegram_id: @tguser.id, level: :regular, name: name) unless user&.regular?
        @dbl.memberships.join(exam.id, user.id)
        assign_questions(user, exam, queue) if exam.workflow.allows?(exam.state, :receive_questions)
        user
      end
      return reply('Registration changed. Check the exam status and try again.') unless result
      return update_existing_user(user, name) if result == :existing

      log_registration(@tguser.id, result.username, 'regular')
      reply("Joined exam #{exam.name}") if exam_label(exam)
      queue.drain(chat_id: @tguser.id) if exam.workflow.allows?(exam.state, :receive_questions)
    end

    def exam_label(exam)
      exam.name unless exam.name == 'exam' && @dbl.exams.all.one?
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
      ExamDeliveries.new(@dbl, @api, exam.id, stage, label: exam_label(exam))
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
      n_questions = @dbl.questions.n_questions(exam.id)
      n_variants = @dbl.questions.n_variants(exam.id)
      prng = Random.new
      assigned = @dbl.questions.assigned_to(exam_id: exam.id, user_id: user.id)
                     .to_h { |question| [question.number, question] }

      (1..n_questions).each do |n|
        question = assigned[n] || assign_question(user, exam, n, prng.rand(1..n_variants))
        queue.enqueue(user.userid, question_message(question))
      end
    end

    def assign_question(user, exam, number, variant)
      question = @dbl.questions.find_by_number_and_variant(number, variant, exam_id: exam.id)
      raise "Question #{number}/#{variant} not found" unless question

      assignment = @dbl.user_questions.assign(exam_id: exam.id, user_id: user.id, question_id: question.id)
      return question if assignment.question_id == question.id

      @dbl.questions.find_by_id(assignment.question_id)
    end

    def question_message(question)
      "Question #{question.number}, variant #{question.variant}: #{question.text}"
    end

    def send_question(user, question, exam)
      label = exam_label(exam)
      text = question_message(question)
      @api.send_message(chat_id: user.userid, text: label ? "[#{label}] #{text}" : text)
    end

    def help_text
      <<~HELP
        Available commands:
        /exams - List exams
        /join <exam code> [name] - Register for an exam
        /register [name] - Set your name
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
      exam, arguments = exam_context(rest, missing: 'Use /addexam before adding questions')
      return unless exam
      return reply('The question bank is frozen for this exam') if @dbl.questions.frozen_bank?(exam.id)

      fields = arguments.match(/\A([1-9]\d{0,8})\s+([1-9]\d{0,8})\s+(\S.*)\z/m)
      return reply('Usage: /addquestion <exam code> <question number> <variant number> <text>') unless fields

      @dbl.questions.upsert(exam_id: exam.id, number: fields[1].to_i, variant: fields[2].to_i, text: fields[3])
      reply('question added or updated')
    end

    def questions(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /questions <exam code>') unless arguments.empty?

      reply('--- all questions ---')
      @dbl.questions.for_exam(exam.id).each { |question| reply("#{question.number} #{question.variant} #{question.text}") }
      reply('---')
      reply('Question bank must contain consecutive question numbers with the same variants') unless @dbl.questions.valid_count(exam.id)
    end

    def resendquestions(rest = '')
      return reply('Usage: /resendquestions <exam code> <Telegram ID or registered name>') if rest.strip.empty?

      exam, key = exam_context(rest, missing: 'No exam to resend questions for')
      return unless exam
      return reply('Usage: /resendquestions <exam code> <Telegram ID or registered name>') if key.empty?

      student = resend_recipient(key, exam)
      return unless student

      questions = @dbl.questions.assigned_to(exam_id: exam.id, user_id: student.id)
      recipient = "#{student.username} (#{student.userid})"
      return reply("No assigned questions for #{recipient}") if questions.empty?

      sent = questions.count { |question| send_question(student, question, exam) }
      reply("Resent #{sent}/#{questions.size} assigned questions to #{recipient}")
    end

    def addexam(rest = '')
      code, type, extra = rest.strip.split(/\s+/, 3)
      code ||= 'exam'
      type ||= ExamWorkflows::DEFAULT
      return reply('Usage: /addexam <exam code> [type]') if extra || !code.match?(/\A[a-z][a-z0-9_-]{0,39}\z/i)
      return reply("Unknown exam type #{type.inspect}. Available: #{ExamWorkflows::TYPES.keys.join(', ')}") unless ExamWorkflows.valid?(type)

      if @dbl.exams.create(code.downcase, type: type)
        reply("Exam added: #{code.downcase} (#{type})")
      else
        reply("Exam #{code.downcase} already exists")
      end
    end

    def startexam(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /startexam <exam code>') unless arguments.empty?
      return reply('Exam currently not in stopped mode') unless exam.workflow.allows?(exam.state, :start)

      phase = exam.workflow.next_phase(:start)
      queue = deliveries(exam, phase)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless @dbl.exams.find_by_id(exam.id)&.state == exam.state

        count = @dbl.questions.valid_count(exam.id)
        next false unless count

        @dbl.exams.freeze_questions(exam.id, count)
        @dbl.deliveries.reset(exam.id, phase)
        @dbl.memberships.students(exam.id).each { |user| assign_questions(user, exam, queue) }
        @dbl.exams.set_state(exam.id, phase)
      end
      return reply('Exam phase changed while preparing questions') if prepared == :phase_changed
      return reply('Cannot start exam: the question bank is empty or has missing questions or variants') unless prepared

      reply('Exam started, sending questions')
      report_deliveries(queue)
    end

    def stopexam(rest = '')
      exam, arguments = exam_context(rest, missing: 'No exam to stop')
      return unless exam
      return reply('Usage: /stopexam <exam code>') unless arguments.empty?
      return reply('Exam already stopped') if exam.state == :stopped

      @dbl.exams.set_state(exam.id, exam.workflow.next_phase(:stop))
      reply('Exam stopped')
    end

    def startreview(rest = '')
      exam, arguments = exam_context(rest, missing: 'No exam to start review')
      return unless exam
      return reply('Usage: /startreview <exam code> [force]') unless ['', 'force'].include?(arguments)

      phase = exam.workflow.next_phase(:start_review)
      return reply('This exam type has no separate review phase') unless phase

      legacy_review = exam.state == phase && !@dbl.deliveries.planned?(exam.id, phase)
      return reply('Exam currently not in answering mode') unless exam.workflow.allows?(exam.state, :start_review) || legacy_review
      return if deliveries_block_transition?(exam, arguments, 'startreview')

      queue = deliveries(exam, phase)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless @dbl.exams.find_by_id(exam.id)&.state == exam.state
        next :phase_changed if legacy_review && @dbl.deliveries.planned?(exam.id, phase)

        next false unless exam.workflow.new(@dbl, exam).plan_reviews(queue)

        @dbl.exams.set_state(exam.id, phase)
      end
      return reply('Exam phase changed while preparing reviews') if prepared == :phase_changed
      return reply("At least #{exam.workflow.minimum_participants} students must submit answers before peer review") unless prepared

      report_deliveries(queue)
    end

    def setgrades(rest = '')
      exam, arguments = exam_context(rest, missing: 'No exam to set grades')
      return unless exam
      return reply('Usage: /setgrades <exam code> [force]') unless ['', 'force'].include?(arguments)
      return reply('Exam currently not in reviewing mode') unless exam.workflow.allows?(exam.state, :grade)
      return if deliveries_block_transition?(exam, arguments, 'setgrades')

      count = @dbl.exams.question_count(exam.id)
      return reply('Cannot calculate grades without a valid frozen question bank') unless count&.positive?

      phase = exam.workflow.next_phase(:grade)
      queue = deliveries(exam, phase)
      prepared = @dbl.transaction(:immediate) do
        next :phase_changed unless @dbl.exams.find_by_id(exam.id)&.state == exam.state

        next false unless exam.workflow.new(@dbl, exam).plan_grades(queue, count)

        @dbl.exams.set_state(exam.id, phase)
      end
      return reply('Exam phase changed while preparing grades') if prepared == :phase_changed
      return reply('Cannot calculate grades before two peer reviewers are assigned to every answer') unless prepared

      report_deliveries(queue)
    end

    def retrydeliveries(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /retrydeliveries <exam code>') unless arguments.empty?
      return reply('There is no active exam stage') if exam.state == :stopped

      report_deliveries(deliveries(exam), confirm: true)
    end

    def answerstat(rest = '')
      exam, arguments = exam_context(rest, missing: "ANSWERS:\nNo exam")
      return unless exam
      return reply('Usage: /answerstat <exam code>') unless arguments.empty?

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
      return reply('Usage: /reviewstat <exam code>') unless arguments.empty?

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
      apitext = @dbl.reviews.for_reviewer(dbuser.id, exam_id: exam.id).filter_map do |dbreview|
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

    def resend_recipient(key, exam)
      students = if key.match?(/\A[0-9]+\z/)
                   user = @dbl.users.find_by_telegram_id(key)
                   user&.regular? ? [user] : []
                 else
                   @dbl.users.regular_by_name(key).select { |user| @dbl.memberships.member?(exam.id, user.id) }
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

      code = exam_label(exam)
      suffix = code ? " #{code}" : ''
      reply("#{pending} exam messages are pending. Use /retrydeliveries#{suffix} or /#{command}#{suffix} force to advance anyway.")
      true
    end

    def help_text
      <<~HELP
        /exams
        /addquestion exam n v text
        /questions exam
        /resendquestions exam <Telegram ID or registered name>
        /users
        /retrydeliveries exam
        /addexam exam [peer_review]
        /startexam exam
        /startreview exam [force]
        /setgrades exam [force]
        /stopexam exam
        /answersof exam tguser
        /answerstat exam
        /reviewsof exam tguser
        /reviewstat exam
        /reload
        /exit
      HELP
    end
  end

  class NonPrivilegedCommand < Command
    COMMANDS = (Command::COMMANDS + %w[answer lookup_question lookup_answer review lookup_review]).freeze

    def answer(rest = '')
      exam, arguments = exam_context(rest, missing: 'No exam to send answer')
      return unless exam
      return reply('Exam not accepting answers now') unless exam.workflow.allows?(exam.state, :submit)

      match = arguments.match(/\A(\d+)\s+(\S.*)\z/m)
      return reply('You need to specify question number and answer text') unless match

      number = match[1].to_i
      return unless check_question_number(exam, number)

      question = assigned_question(exam, number)
      return reply("You don't have this question yet.") unless question

      saved = @dbl.transaction(:immediate) do
        current = @dbl.exams.find_by_id(exam.id)
        next unless current.workflow.allows?(current.state, :submit)

        current.workflow.new(@dbl, current).record_answer(question, match[2])
      end
      return reply('Exam not accepting answers now') unless saved

      reply("Answer recorded to #{question.id}")
    end

    def lookup_question(rest = '')
      exam, number = exam_context(rest, missing: 'No exam to lookup')
      return unless exam
      return unless check_question_number(exam, question_number(number))

      assignment = assigned_question(exam, question_number(number))
      question = @dbl.questions.find_by_id(assignment.question_id) if assignment
      reply(question ? question.text : "You don't have this question yet.")
    end

    def lookup_answer(rest = '')
      exam, number = exam_context(rest, missing: 'No exam to lookup')
      return unless exam
      return unless check_question_number(exam, question_number(number))
      return reply('Exam not accepting answers now') unless exam.workflow.allows?(exam.state, :submit)

      assignment = assigned_question(exam, question_number(number))
      return reply("You don't have this question yet.") unless assignment

      answer = @dbl.answers.find_by_user_question(assignment.id)
      reply(answer ? answer.text : "You haven't answered yet.")
    end

    def review(rest = '')
      match = rest.strip.match(/\A(\d+)\s+(\-?\d+)\s+(\S.*)\z/m)
      return reply('You need to specify review number, grade and review text') unless match

      id, grade = match[1].to_i, match[2].to_i
      return reply('Grade shall be 1 .. 10') unless (1..10).cover?(grade)

      user = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = @dbl.review_assignments.find_for_reviewer(id, reviewer_id: user.id)
      return reply("#{id} is not your review assignment") unless assignment

      exam = exam_for_review(assignment)
      saved = @dbl.transaction(:immediate) do
        current = @dbl.exams.find_by_id(exam.id)
        next unless current.workflow.allows?(current.state, :review)

        current.workflow.new(@dbl, current).record_review(assignment, grade, match[3])
      end
      return reply('Exam not accepting reviews now') unless saved

      reply("Review assignment #{id} recorded/updated")
      required = @dbl.review_assignments.count_for_reviewer(user.id, exam_id: exam.id)
      submitted = @dbl.reviews.count_for_reviewer(user.id, exam_id: exam.id)
      reply("You sent #{submitted} out of #{required} required reviews")
    end

    def lookup_review(rest = '')
      id = question_number(rest)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = @dbl.review_assignments.find_for_reviewer(id, reviewer_id: user.id)
      return reply("#{id} is not your review assignment") unless assignment

      exam = exam_for_review(assignment)
      return reply('Exam not accepting reviews now') unless exam.workflow.allows?(exam.state, :review)

      review = @dbl.reviews.find_by_assignment(assignment.id)
      reply(review ? "#{id} review info. Grade: #{review.grade}. Text: #{review.text}" : "#{id} review not found")
    end

    private

    def exam_for_review(assignment)
      question = @dbl.user_questions.find_by_id(assignment.user_question_id)
      @dbl.exams.find_by_id(question.exam_id)
    end

    def assigned_question(exam, number)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      return unless @dbl.memberships.member?(exam.id, user.id)

      @dbl.user_questions.find_for_user(exam_id: exam.id, user_id: user.id, number: number)
    end

    def question_number(text)
      text.strip.match?(/\A[0-9]{1,16}\z/) ? text.to_i : 0
    end

    def check_question_number(exam, number)
      count = @dbl.questions.n_questions(exam.id).to_i
      return true if (1..count).cover?(number)

      reply("Question have incorrect number #{number}. Allowed range: [1 .. #{count}].")
      false
    end

    def help_text
      <<~HELP
        /exams -- list exams.
        /join exam [name] -- register for an exam.
        /register [name] -- change your name.
        /answer exam n text -- send an answer to question n.
        /lookup_question exam n -- look up question n.
        /lookup_answer exam n -- look up your answer to question n.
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
