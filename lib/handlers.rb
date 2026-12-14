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

  Session = Struct.new(:exam_name, :instructor_exam_name, :student_mode)

  def initialize(dbname, admin_id: nil)
    @dbl = DBLayer.new(dbname)
    @sessions = {}
    @dbl.users.bootstrap_administrator(admin_id) if admin_id
    return unless block_given?

    begin
      yield self
    ensure
      shutdown
    end
  end

  class Command
    def initialize(api, tguser, dbl, session: nil, sessions: {})
      @api = api
      @tguser = tguser
      @dbl = dbl
      @session = session
      @sessions = sessions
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
      return reply('An instructor has not been configured yet') unless @dbl.users.administrator?

      user = @dbl.users.find_by_telegram_id(@tguser.id)
      name = determine_name(name)
      return update_existing_user(user, name) if user&.privileged? && !student_mode?

      exam, = exam_context
      enroll(exam, name) if exam
    end

    def leaveexam
      @session.exam_name = nil
      self.class::DASHBOARD.new(@api, @tguser, @dbl, session: @session).exams
    end

    def help
      @api.send_message(chat_id: @tguser.id, text: help_text)
    end

    def exit
      true
    end

    private

    def exam_context(rest = '')
      exam = @dbl.exams.find_by_name(@session.exam_name)
      return [exam, rest.strip] if exam

      @session.exam_name = nil
      reply('The selected exam is no longer available. Use /exams to list exams.')
      nil
    end

    def registration_open?(exam)
      exam.workflow.allows?(exam.state, :join) && !@dbl.exams.registration_closed?(exam.id)
    end

    def student_mode?
      @session&.student_mode
    end

    def enroll(exam, name, preserve_name: false)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      return reply('Use /studentmode to enroll as a student') if user&.privileged? && !student_mode?

      name = preserve_name && user ? user.username : determine_name(name.to_s)
      return reply('Exam not accepting registers now: review has started') unless registration_open?(exam)

      queue = deliveries(exam)
      result = @dbl.transaction(:immediate) do
        current = @dbl.exams.find_by_id(exam.id)
        next unless current && current.state == exam.state && registration_open?(current)

        user = @dbl.users.find_by_telegram_id(@tguser.id)
        next :existing if user && @dbl.memberships.member?(exam.id, user.id)

        user = nil if user&.nonexistent?
        user ||= @dbl.users.upsert(telegram_id: @tguser.id, level: :regular, name: name)
        @dbl.memberships.join(exam.id, user.id)
        assign_questions(user, exam, queue) if exam.workflow.allows?(exam.state, :receive_questions)
        user
      end
      return reply('Registration changed. Check the exam status and try again.') unless result
      return update_existing_user(user, name) if result == :existing

      if student_mode?
        reply("Joined exam #{exam.name} in student mode")
      else
        log_registration(@tguser.id, result.username, 'regular')
        reply("Joined exam #{exam.name}") if exam_label(exam)
      end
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

  class Dashboard < Command
    EXAMS_PER_MESSAGE = 25

    def exams
      available = @dbl.exams.all
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      joined = user ? @dbl.memberships.exams_for(user.id) : []
      return send_page([empty_dashboard], action_buttons) if available.empty?

      available.each_slice(EXAMS_PER_MESSAGE) do |exams|
        descriptions = exams.map { |exam| describe_exam(exam, joined) }
        buttons = exams.filter_map { |exam| exam_button(exam) }.map { |button| [button] }
        send_page(descriptions, buttons + action_buttons)
      end
    end

    private

    def describe_exam(exam, joined)
      details = registration_open?(exam) ? 'registration open' : 'registration closed'
      details += ', joined' if joined.include?(exam.id)
      "#{exam.name} | #{exam.type} | #{exam.state} | #{details}"
    end

    def exam_button(exam)
      data = "/#{self.class::ENTER_COMMAND} #{exam.name}"
      { text: "Open #{exam.name}", callback_data: data } if data.bytesize <= 64
    end

    def send_page(descriptions, buttons)
      text = ([help_text, ''] + descriptions).join("\n")
      return reply(text) if buttons.empty?

      @api.send_message(chat_id: @tguser.id, text: text, reply_markup: { inline_keyboard: buttons })
    end

    def enter_exam(name)
      name = name.strip
      return exams if name.empty?

      exam = @dbl.exams.find_by_name(name)
      return reply("Unknown exam #{name.inspect}. Use /exams to list exam codes.") unless exam

      @session.exam_name = exam.name
      reply("Entered exam #{exam.name}. Use /help for commands or /leaveexam to return to the dashboard.")
    end

    def action_buttons
      []
    end

    def empty_dashboard
      'No exams yet'
    end

    def help_text
      "Exam dashboard\n/exams\n/#{self.class::ENTER_COMMAND} <name>"
    end
  end

  class StudentDashboard < Dashboard
    ENTER_COMMAND = 'enter'
    COMMANDS = %w[exams enter].freeze

    def enter(name = '')
      enter_exam(name)
    end
  end

  class InstructorDashboard < Dashboard
    ENTER_COMMAND = 'enterexam'
    COMMANDS = %w[help exams enterexam addexam deleteexam reload exit].freeze

    def help
      exams
    end

    def enterexam(name = '')
      enter_exam(name)
    end

    def addexam(rest = '')
      code, type, extra = rest.strip.split(/\s+/, 3)
      return reply('Usage: /addexam <exam code> [type]') if extra || !code&.match?(/\A[a-z][a-z0-9_-]{0,39}\z/i)

      type ||= ExamWorkflows::DEFAULT
      unless ExamWorkflows.valid?(type)
        return reply("Unknown exam type #{type.inspect}. Available: #{ExamWorkflows::TYPES.keys.join(', ')}")
      end

      exam = @dbl.exams.create(code.downcase, type: type)
      return reply("Exam #{code.downcase} already exists") unless exam

      @api.send_message(
        chat_id: @tguser.id,
        text: "Exam added: #{exam.name} (#{exam.type})",
        reply_markup: { inline_keyboard: [[exam_button(exam)]] }
      )
    end

    def deleteexam(rest = '')
      name = rest.strip
      return reply('Usage: /deleteexam <exam code> --confirm') if name.empty?

      unless name.end_with?(' --confirm')
        exam = @dbl.exams.find_by_name(name)
        return reply("Unknown exam #{name.inspect}. Use /exams to list exam codes.") unless exam

        return reply("To permanently delete #{exam.name} and its data, send /deleteexam #{exam.name} --confirm")
      end

      name = name.delete_suffix(' --confirm').rstrip
      deleted = @dbl.exams.delete(name)
      return reply("Unknown exam #{name.inspect}. Use /exams to list exam codes.") unless deleted

      @sessions.each_value do |session|
        session.exam_name = nil if session.exam_name == deleted.name
        session.instructor_exam_name = nil if session.instructor_exam_name == deleted.name
      end
      reply("Exam deleted: #{deleted.name}")
    end

    def reload
      @dbl.reload
      reply('Database reloaded')
    end

    private

    def action_buttons
      [
        [{ text: 'Add exam', callback_data: '/addexam' }, { text: 'Delete exam', callback_data: '/deleteexam' }],
        [{ text: 'Reload database', callback_data: '/reload' }, { text: 'Shut down bot', callback_data: '/exit' }]
      ]
    end

    def help_text
      "#{super}\n/addexam <exam code> [type]\n/deleteexam <exam code> --confirm\n/help\n/reload\n/exit"
    end
  end

  class PrivilegedCommand < Command
    DASHBOARD = InstructorDashboard
    COMMANDS = %w[
      help register leaveexam exit
      users addquestion questions questionsof resendquestions startexam stopexam
      startreview setgrades retrydeliveries answerstat answersof reviewstat reviewsof reviewsfor
      dumpdb studentmode
    ].freeze

    # interface commands
    def users
      exam, = exam_context
      return unless exam

      @api.send_message(chat_id: @tguser.id, text: "--- users in #{exam.name} ---")
      @dbl.memberships.students(exam.id).each do |usr|
        @api.send_message(chat_id: @tguser.id, text: "#{usr.userid} #{usr.username} #{usr.privlevel}")
      end
      @api.send_message(chat_id: @tguser.id, text: '---')
    end

    def addquestion(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('The question bank is frozen for this exam') if @dbl.questions.frozen_bank?(exam.id)

      fields = arguments.match(/\A([1-9]\d{0,8})\s+([1-9]\d{0,8})\s+(\S.*)\z/m)
      return reply('Usage: /addquestion <question number> <variant number> <text>') unless fields

      @dbl.questions.upsert(exam_id: exam.id, number: fields[1].to_i, variant: fields[2].to_i, text: fields[3])
      reply('question added or updated')
    end

    def questions(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /questions') unless arguments.empty?

      reply('--- all questions ---')
      @dbl.questions.for_exam(exam.id).each { |question| reply("#{question.number} #{question.variant} #{question.text}") }
      reply('---')
      reply('Question bank must contain consecutive question numbers with the same variants') unless @dbl.questions.valid_count(exam.id)
    end

    def questionsof(rest = '')
      exam, key = exam_context(rest)
      return unless exam
      return reply('Usage: /questionsof <Telegram ID or registered name>') if key.empty?

      student = find_participant(key, exam)
      return unless student

      questions = @dbl.questions.assigned_to(exam_id: exam.id, user_id: student.id)
      recipient = "#{student.username} (#{student.userid})"
      return reply("No assigned questions for #{recipient}") if questions.empty?

      messages = ["Assigned questions for #{recipient}"]
      messages.concat(questions.map { |question| question_message(question) })
      reply(messages.join("\n"))
    end

    def resendquestions(rest = '')
      exam, key = exam_context(rest)
      return unless exam
      return reply('Usage: /resendquestions <Telegram ID or registered name>') if key.empty?

      student = find_participant(key, exam)
      return unless student

      questions = @dbl.questions.assigned_to(exam_id: exam.id, user_id: student.id)
      recipient = "#{student.username} (#{student.userid})"
      return reply("No assigned questions for #{recipient}") if questions.empty?

      sent = questions.count { |question| send_question(student, question, exam) }
      reply("Resent #{sent}/#{questions.size} assigned questions to #{recipient}")
    end

    def startexam(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /startexam') unless arguments.empty?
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
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /stopexam') unless arguments.empty?
      return reply('Exam already stopped') if exam.state == :stopped

      @dbl.exams.set_state(exam.id, exam.workflow.next_phase(:stop))
      reply('Exam stopped')
    end

    def startreview(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /startreview [force]') unless ['', 'force'].include?(arguments)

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
      exam, arguments = exam_context(rest)
      return unless exam
      return reply('Usage: /setgrades [force]') unless ['', 'force'].include?(arguments)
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
      return reply('Usage: /retrydeliveries') unless arguments.empty?
      return reply('There is no active exam stage') if exam.state == :stopped

      report_deliveries(deliveries(exam), confirm: true)
    end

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

    def studentmode
      @session.instructor_exam_name = @session.exam_name
      @session.student_mode = true
      reply('Student mode enabled. Use /join to enroll and /adminmode to return to instructor commands.')
    end

    private

    def find_participant(key, exam)
      members = @dbl.memberships.students(exam.id)
      students = if key.match?(/\A[0-9]+\z/)
                   members.select { |user| user.userid == key.to_i }
                 else
                   members.select { |user| user.username == key }
                 end
      return students.first if students.one?

      text = if students.empty?
               "No student found in this exam for #{key.inspect}"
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

    def help_text
      <<~HELP
        Exam #{@session.exam_name}
        /addquestion n v text
        /questions
        /questionsof <Telegram ID or registered name>
        /resendquestions <Telegram ID or registered name>
        /users
        /retrydeliveries
        /startexam
        /startreview [force]
        /setgrades [force]
        /stopexam
        /answersof tguser
        /answerstat
        /reviewsof tguser
        /reviewsfor tguser
        /reviewstat
        /register [name]
        /dumpdb
        /studentmode
        /leaveexam
        /exit
      HELP
    end
  end

  class NonPrivilegedCommand < Command
    DASHBOARD = StudentDashboard
    COMMANDS = %w[help register join leaveexam answer lookup_question lookup_answer review lookup_review].freeze

    def join(name = '')
      return reply('An instructor has not been configured yet') unless @dbl.users.administrator?

      exam, = exam_context
      name = name.strip
      enroll(exam, name, preserve_name: name.empty?) if exam
    end

    def answer(rest = '')
      exam, arguments = exam_context(rest)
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
      exam, number = exam_context(rest)
      return unless exam
      return unless check_question_number(exam, question_number(number))

      assignment = assigned_question(exam, question_number(number))
      question = @dbl.questions.find_by_id(assignment.question_id) if assignment
      reply(question ? question.text : "You don't have this question yet.")
    end

    def lookup_answer(rest = '')
      exam, number = exam_context(rest)
      return unless exam
      return unless check_question_number(exam, question_number(number))
      return reply('Exam not accepting answers now') unless exam.workflow.allows?(exam.state, :submit)

      assignment = assigned_question(exam, question_number(number))
      return reply("You don't have this question yet.") unless assignment

      answer = @dbl.answers.find_by_user_question(assignment.id)
      reply(answer ? answer.text : "You haven't answered yet.")
    end

    def review(rest = '')
      exam, arguments = exam_context(rest)
      return unless exam

      match = arguments.match(/\A(\d+)\s+(-?\d+)\s+(\S.*)\z/m)
      return reply('You need to specify review number, grade and review text') unless match

      id, grade = match[1].to_i, match[2].to_i
      return reply('Grade shall be 1 .. 10') unless (1..10).cover?(grade)

      reviewer = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = review_assignment(exam, reviewer, id)
      return reply("#{id} is not your review assignment") unless assignment

      saved = @dbl.transaction(:immediate) do
        current = @dbl.exams.find_by_id(exam.id)
        next unless current.workflow.allows?(current.state, :review)

        current.workflow.new(@dbl, current).record_review(assignment, grade, match[3])
      end
      return reply('Exam not accepting reviews now') unless saved

      reply("Review assignment #{id} recorded/updated")
      required = @dbl.review_assignments.count_for_reviewer(reviewer.id, exam_id: exam.id)
      submitted = @dbl.reviews.count_for_reviewer(reviewer.id, exam_id: exam.id)
      reply("You sent #{submitted} out of #{required} required reviews")
    end

    def lookup_review(rest = '')
      exam, number = exam_context(rest)
      return unless exam

      id = question_number(number)
      reviewer = @dbl.users.find_by_telegram_id(@tguser.id)
      assignment = review_assignment(exam, reviewer, id)
      return reply("#{id} is not your review assignment") unless assignment

      return reply('Exam not accepting reviews now') unless exam.workflow.allows?(exam.state, :review)

      review = @dbl.reviews.find_by_assignment(assignment.id)
      reply(review ? "#{id} review info. Grade: #{review.grade}. Text: #{review.text}" : "#{id} review not found")
    end

    private

    def review_assignment(exam, reviewer, id)
      return unless reviewer

      @dbl.review_assignments.find_for_reviewer(id, reviewer_id: reviewer.id, exam_id: exam.id)
    end

    def assigned_question(exam, number)
      user = @dbl.users.find_by_telegram_id(@tguser.id)
      return unless user && @dbl.memberships.member?(exam.id, user.id)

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
        Exam #{@session.exam_name}
        /join [name] -- register for this exam.
        /register [name] -- register or change your name.
        /answer n text -- send an answer to question n.
        /lookup_question n -- look up question n.
        /lookup_answer n -- look up your answer to question n.
        /review r grade text -- send review assignment r, set grade (from 1 to 10), send explanation.
        /lookup_review r -- lookup your review assignment in r's review.
        /leaveexam -- return to the dashboard.
      HELP
    end
  end

  module StudentMode
    def adminmode
      @session.exam_name = @session.instructor_exam_name
      @session.instructor_exam_name = nil
      @session.student_mode = false
      return InstructorDashboard.new(@api, @tguser, @dbl, session: @session).exams unless @session.exam_name

      reply("Instructor mode enabled for exam #{@session.exam_name}. Use /help to see instructor commands.")
    end

    private

    def help_text
      "#{super.chomp}\n/adminmode -- return to instructor mode."
    end
  end

  class StudentModeDashboard < StudentDashboard
    include StudentMode

    COMMANDS = (StudentDashboard::COMMANDS + %w[adminmode]).freeze
  end

  class StudentModeCommand < NonPrivilegedCommand
    include StudentMode

    DASHBOARD = StudentModeDashboard
    COMMANDS = (NonPrivilegedCommand::COMMANDS + %w[adminmode]).freeze
  end

  # returns true if we need to exit
  def process_message(api, message)
    process_command(api, message.from, message.chat, message.text)
  end

  def process_callback(api, callback)
    chat = callback.message&.chat
    return false unless chat&.type == 'private' && chat.id == callback.from.id

    api.answer_callback_query(callback_query_id: callback.id)
    return false unless callback.data&.match?(%r{\A/(?:addexam|deleteexam|reload|exit|enter(?:exam)? [^\n]+)\z})

    process_command(api, callback.from, chat, callback.data)
  end

  def shutdown
    @dbl.close
  end

  private

  def process_command(api, tguser, chat, text)
    match = text&.match(%r{\A/([a-z][a-z0-9_]*)(?:\s+(.*))?\z}m)
    return false unless match

    command, rest = match.captures
    Logger.print "C: /#{command} from <#{tguser.id}> in chat <#{chat.id}> with rest <#{rest}>"
    cmnd = get_command(api, tguser)
    rest.nil? || rest.empty? ? cmnd.try_call(command) : cmnd.try_call(command, rest)
  end

  def get_command(api, tguser)
    dbuser = @dbl.users.find_by_telegram_id(tguser.id)
    session = @sessions[tguser.id] ||= Session.new
    command = command_class(dbuser, session)
    command.new(api, tguser, @dbl, session: session, sessions: @sessions)
  end

  def command_class(dbuser, session)
    return session.exam_name ? NonPrivilegedCommand : StudentDashboard unless dbuser&.privileged?
    return session.exam_name ? StudentModeCommand : StudentModeDashboard if session.student_mode

    session.exam_name ? PrivilegedCommand : InstructorDashboard
  end
end
