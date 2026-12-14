# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Instructor commands for starting, pausing, and advancing an exam.
#------------------------------------------------------------------------------

module ExamPhaseCommands
  def startexam(rest = '')
    exam, arguments = exam_context(rest)
    return unless exam
    return reply('Usage: /startexam') unless arguments.empty?
    return reply('Exam currently not in stopped mode') unless exam.workflow.allows?(exam.state, :start)

    prepared = prepare_start(exam)
    return reply('Exam phase changed while preparing questions') if prepared == :phase_changed
    return reply('Cannot start exam: the question bank is empty or has missing questions or variants') unless prepared

    report_deliveries(deliveries(exam, prepared)) { reply(start_notice(exam, prepared)) }
  end

  def stopexam(rest = '')
    exam, arguments = exam_context(rest)
    return unless exam
    return reply('Usage: /stopexam') unless arguments.empty?
    return reply('Exam already stopped') if exam.state == :stopped

    stopped = @dbl.exams.pause(exam.id, from: exam.state, to: exam.workflow.next_phase(:stop))
    return reply('Exam phase changed before it could be stopped') unless stopped

    reply('Exam stopped')
  end

  def startreview(rest = '')
    exam, arguments = exam_context(rest)
    return unless exam
    return reply('Usage: /startreview [force]') unless ['', 'force'].include?(arguments)

    phase = exam.workflow.next_phase(:start_review)
    return reply('This exam type has no separate review phase') unless phase

    return reply('Exam currently not in answering mode') unless can_start_review?(exam, phase)
    return if deliveries_block_transition?(exam, arguments, 'startreview')

    queue = deliveries(exam, phase)
    prepared = prepare_transition(exam, phase) do |workflow|
      next :phase_changed unless can_start_review?(exam, phase)

      workflow.plan_reviews(queue)
    end
    return reply('Exam phase changed while preparing reviews') if prepared == :phase_changed
    unless prepared
      return reply("At least #{exam.workflow.minimum_participants} students must submit answers before peer review")
    end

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
    prepared = prepare_transition(exam, phase) { |workflow| workflow.plan_grades(queue, count) }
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

  private

  def start_notice(exam, phase)
    return 'Exam started, sending questions' if phase == exam.workflow.next_phase(:start)

    "Exam resumed in #{phase} mode"
  end

  def can_start_review?(exam, phase)
    return true if exam.workflow.allows?(exam.state, :start_review)

    exam.state == phase && !@dbl.deliveries.planned?(exam.id, phase)
  end

  def prepare_transition(exam, phase)
    @dbl.transaction(:immediate) do
      next :phase_changed unless @dbl.exams.find_by_id(exam.id)&.state == exam.state

      result = yield exam.workflow.new(@dbl, exam)
      @dbl.exams.set_state(exam.id, phase) if result == :prepared
      result
    end
  end

  def prepare_start(exam)
    @dbl.transaction(:immediate) do
      next :phase_changed unless @dbl.exams.find_by_id(exam.id)&.state == exam.state

      phase = resumable_phase(exam)
      next unless phase || prepare_questions(exam)

      phase ||= exam.workflow.next_phase(:start)
      @dbl.exams.set_state(exam.id, phase)
      phase
    end
  end

  def resumable_phase(exam)
    paused = @dbl.exams.paused_state(exam.id)
    return paused if paused && paused != exam.workflow.next_phase(:start)
    return unless @dbl.exams.registration_closed?(exam.id)

    grade = exam.workflow.next_phase(:grade)
    return grade if grade && @dbl.deliveries.planned?(exam.id, grade)

    exam.workflow.next_phase(:start_review)
  end

  def prepare_questions(exam)
    count = @dbl.questions.valid_count(exam.id)
    return unless count

    phase = exam.workflow.next_phase(:start)
    queue = deliveries(exam, phase)
    @dbl.exams.freeze_questions(exam.id, count)
    @dbl.deliveries.reset(exam.id, phase)
    @dbl.memberships.students(exam.id).each { |user| assign_questions(user, exam, queue) }
    true
  end

  def report_deliveries(queue, confirm: false, &notification)
    pending = queue.drain(&notification)
    return if queue.rate_limited?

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
end
