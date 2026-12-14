# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Validates and imports a question bank in one SQLite transaction.
#------------------------------------------------------------------------------

class QuestionImporter
  def initialize(filename:, db:, exam: 'exam', type: nil)
    @filename = filename
    @db = db
    @exam = exam
    @type = type
  end

  def import!
    groups = parse_file
    @db.transaction(:immediate) do
      exam = @db.exams.find_by_name(@exam) || @db.exams.create(@exam, type: @type || ExamWorkflows::DEFAULT)
      raise ArgumentError, "Exam #{exam.name} has type #{exam.type}" if @type && exam.type != @type

      count = groups.first.size
      validate_destination(exam.id, groups.size, count)
      groups.each_with_index { |variants, question| import_variants(exam.id, question + 1, variants) }
      groups.size * count
    end
  end

  private

  def parse_file
    preamble, *groups = File.read(@filename).split(/^[ \t]*===[ \t]*\r?$/, -1)
    invalid_line = preamble.to_s.lines.find_index { |line| !line.strip.empty? }
    raise ArgumentError, "Line #{invalid_line + 1}: expected === before the first question" if invalid_line

    questions = groups.map { |group| group.strip.split(/^[ \t]*---[ \t]*\r?$/, -1).map(&:strip) }
    validate_questions(questions)
    questions
  end

  def validate_questions(questions)
    if questions.empty? || questions.any? { |variants| variants.empty? || variants.include?('') }
      raise ArgumentError, 'Question bank contains an empty question or variant'
    end
    raise ArgumentError, 'Questions must have the same number of variants' unless questions.map(&:size).uniq.one?
  end

  def validate_destination(exam_id, question_count, variant_count)
    raise ArgumentError, 'The question bank is frozen' if @db.questions.frozen_bank?(exam_id)

    return if @db.questions.for_exam(exam_id).all? do |question|
      question.number.between?(1, question_count) && question.variant.between?(1, variant_count)
    end

    raise ArgumentError, 'The database contains questions outside the imported bank'
  end

  def import_variants(exam_id, number, variants)
    variants.each_with_index do |text, variant|
      @db.questions.upsert(exam_id: exam_id, number: number, variant: variant + 1, text: text)
    end
  end
end
