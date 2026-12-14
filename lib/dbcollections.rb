# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# SQLite collections for users, exams, questions, assignments, answers, and
# reviews. Includes read-only queries for instructor reports.
#------------------------------------------------------------------------------

require_relative 'dbstructure'

module DBCollections
  class Users
    include Enumerable

    def initialize(db)
      @db = db
    end

    def each
      return enum_for(:each) unless block_given?

      @db.execute('SELECT id, userid, username, privlevel FROM users').each do |row|
        yield User.new(*row)
      end
      self
    end

    def empty?
      @db.get_first_value('SELECT 1 FROM users LIMIT 1').nil?
    end

    def regular
      @db.execute('SELECT id, userid, username, privlevel FROM users WHERE privlevel = ?', UserStates.to_i(:regular))
         .map { |row| User.new(*row) }
    end

    def administrator?
      @db.get_first_value('SELECT 1 FROM users WHERE privlevel = ? LIMIT 1', UserStates.to_i(:privileged)) == 1
    end

    def bootstrap_administrator(telegram_id)
      @db.transaction(:immediate) do
        next if administrator?

        user = find_by_telegram_id(telegram_id)
        upsert(telegram_id: telegram_id, level: :privileged, name: user&.username || telegram_id.to_s)
      end
    end

    def find_by_telegram_id(telegram_id)
      row = @db.get_first_row('SELECT id, userid, username, privlevel FROM users WHERE userid = ?', telegram_id)
      User.new(*row) if row
    end

    def upsert(telegram_id:, level:, name:)
      raise ArgumentError, 'telegram_id, level and name must be provided' if telegram_id.nil? || level.nil? || name.nil?

      level = UserStates.to_i(level) if level.is_a?(Symbol)
      @db.transaction(:immediate) do
        if find_by_telegram_id(telegram_id)
          @db.execute('UPDATE users SET privlevel = ?, username = ? WHERE userid = ?', level, name, telegram_id)
        else
          @db.execute('INSERT INTO users (userid, privlevel, username) VALUES (?, ?, ?)', telegram_id, level, name)
        end
        find_by_telegram_id(telegram_id)
      end
    end

    def update_name(id, name)
      @db.transaction(:immediate) do
        @db.execute('UPDATE users SET username = ? WHERE id = ?', name, id)
        row = @db.get_first_row('SELECT id, userid, username, privlevel FROM users WHERE id = ?', id)
        User.new(*row) if row
      end
    end
  end

  class Questions
    include Enumerable

    def initialize(db)
      @db = db
    end

    def each
      return enum_for(:each) unless block_given?

      @db.execute('SELECT id, number, variant, question FROM questions').each do |row|
        yield Question.new(*row)
      end
      self
    end

    def find_by_id(id)
      row = @db.get_first_row('SELECT id, number, variant, question FROM questions WHERE id = ?', id)
      Question.new(*row) if row
    end

    def find_for_user_question(user_question_id)
      row = @db.get_first_row(<<~SQL, user_question_id)
        SELECT q.id, q.number, q.variant, q.question
        FROM questions q
        JOIN userquestions uq ON uq.question = q.id
        WHERE uq.id = ?
      SQL
      Question.new(*row) if row
    end

    def assigned_to(exam_id:, user_id:)
      rows = @db.execute(<<~SQL, exam_id, user_id)
        SELECT q.id, q.number, q.variant, q.question
        FROM userquestions uq
        JOIN questions q ON q.id = uq.question
        WHERE uq.exam = ? AND uq.user = ?
        ORDER BY q.number, uq.id
      SQL
      rows.map { |row| Question.new(*row) }.uniq(&:number)
    end

    def for_exam(exam_id)
      @db.execute(<<~SQL, exam_id).map { |row| Question.new(*row) }
        SELECT id, number, variant, question FROM questions WHERE exam = ? ORDER BY number, variant
      SQL
    end

    def find_by_number_and_variant(number, variant, exam_id:)
      row = @db.get_first_row(
        'SELECT id, number, variant, question FROM questions WHERE exam = ? AND number = ? AND variant = ?',
        exam_id, number, variant
      )
      Question.new(*row) if row
    end

    def upsert(exam_id:, number:, variant:, text:)
      raise ArgumentError, 'number, variant and text must be provided' if number.nil? || variant.nil? || text.nil?

      @db.transaction(:immediate) do
        raise ArgumentError, 'The question bank is frozen' if frozen_bank?(exam_id)

        existing = find_by_number_and_variant(number, variant, exam_id: exam_id)
        if existing
          @db.execute('UPDATE questions SET question = ? WHERE id = ?', text, existing.id)
        else
          @db.execute('INSERT INTO questions (exam, number, variant, question) VALUES (?, ?, ?, ?)',
                      exam_id, number, variant, text)
        end
        find_by_number_and_variant(number, variant, exam_id: exam_id)
      end
    end

    def frozen_bank?(exam_id)
      @db.get_first_value('SELECT 1 FROM exam_question_banks WHERE exam = ?', exam_id) == 1
    end

    def valid_count(exam_id)
      groups = for_exam(exam_id).group_by(&:number)
      return unless groups.any? && groups.keys == (1..groups.size).to_a

      variants = (1..groups.fetch(1).size).to_a
      groups.size if groups.values.all? { |questions| questions.map(&:variant) == variants }
    end

    def n_questions(exam_id)
      @db.get_first_value('SELECT MAX(number) FROM questions WHERE exam = ?', exam_id)
    end

    def n_variants(exam_id)
      @db.get_first_value('SELECT MAX(variant) FROM questions WHERE exam = ?', exam_id)
    end
  end

  class Exams
    def initialize(db)
      @db = db
    end

    def empty?
      @db.get_first_value('SELECT 1 FROM exams LIMIT 1').nil?
    end

    def all
      @db.execute('SELECT id, state, name, type FROM exams ORDER BY id').map { |row| Exam.new(*row) }
    end

    def find_by_id(id)
      row = @db.get_first_row('SELECT id, state, name, type FROM exams WHERE id = ?', id)
      Exam.new(*row) if row
    end

    def find_by_name(name)
      row = @db.get_first_row('SELECT id, state, name, type FROM exams WHERE name = ? COLLATE NOCASE', name)
      Exam.new(*row) if row
    end

    def create(name, type: ExamWorkflows::DEFAULT)
      raise ArgumentError, 'Exam name must be provided' if name.nil? || name.empty?

      ExamWorkflows.fetch(type)
      @db.transaction(:immediate) do
        next if find_by_name(name)

        @db.execute(<<~SQL, ExamStates.to_i(:stopped), name, type.to_s)
          INSERT INTO exams (state, name, type) VALUES (?, ?, ?)
        SQL
        find_by_name(name)
      end
    end

    def delete(name)
      @db.transaction(:immediate) do
        exam = find_by_name(name)
        next unless exam

        # Older databases may have foreign keys without cascading deletes.
        @db.execute(<<~SQL, exam.id)
          DELETE FROM reviews WHERE revid IN (
            SELECT ur.id FROM userreviews ur JOIN userquestions uq ON uq.id = ur.uqid WHERE uq.exam = ?
          )
        SQL
        @db.execute('DELETE FROM userreviews WHERE uqid IN (SELECT id FROM userquestions WHERE exam = ?)', exam.id)
        @db.execute('DELETE FROM answers WHERE uqid IN (SELECT id FROM userquestions WHERE exam = ?)', exam.id)
        @db.execute('DELETE FROM exams WHERE id = ?', exam.id)
        exam
      end
    end

    def set_state(id, state)
      @db.transaction(:immediate) do
        @db.execute('UPDATE exams SET state = ?, paused_state = NULL WHERE id = ?', ExamStates.to_i(state), id)
        find_by_id(id)
      end
    end

    def pause(id, from:, to:)
      @db.get_first_value(<<~SQL, ExamStates.to_i(to), id, ExamStates.to_i(from))
        UPDATE exams SET paused_state = state, state = ? WHERE id = ? AND state = ? RETURNING id
      SQL
    end

    def paused_state(id)
      code = @db.get_first_value('SELECT paused_state FROM exams WHERE id = ?', id)
      ExamStates.to_sym(code) if code
    end

    def freeze_questions(id, count)
      @db.execute('INSERT OR IGNORE INTO exam_question_banks (exam, question_count) VALUES (?, ?)', id, count)
    end

    def question_count(id)
      @db.get_first_value('SELECT question_count FROM exam_question_banks WHERE exam = ?', id)
    end

    def close_registration(id)
      @db.execute('UPDATE exam_question_banks SET registration_closed = 1 WHERE exam = ?', id)
    end

    def registration_closed?(id)
      @db.get_first_value('SELECT registration_closed FROM exam_question_banks WHERE exam = ?', id) == 1
    end
  end

  class ExamMemberships
    def initialize(db)
      @db = db
    end

    def join(exam_id, user_id)
      @db.execute('INSERT OR IGNORE INTO exam_memberships (exam, user) VALUES (?, ?)', exam_id, user_id)
    end

    def member?(exam_id, user_id)
      @db.get_first_value('SELECT 1 FROM exam_memberships WHERE exam = ? AND user = ?', exam_id, user_id) == 1
    end

    def exams_for(user_id)
      @db.execute('SELECT exam FROM exam_memberships WHERE user = ?', user_id).flatten
    end

    def students(exam_id)
      @db.execute(<<~SQL, exam_id, UserStates.to_i(:nonexistent)).map { |row| User.new(*row) }
        SELECT u.id, u.userid, u.username, u.privlevel FROM exam_memberships m
        JOIN users u ON u.id = m.user
        WHERE m.exam = ? AND u.privlevel <> ?
        ORDER BY u.id
      SQL
    end
  end

  class UserQuestions
    def initialize(db)
      @db = db
    end

    def all
      @db.execute('SELECT id, exam, user, question FROM userquestions').map { |row| UserQuestion.new(*row) }
    end

    def find_by_id(id)
      row = @db.get_first_row('SELECT id, exam, user, question FROM userquestions WHERE id = ?', id)
      UserQuestion.new(*row) if row
    end

    def assign(exam_id:, user_id:, question_id:)
      @db.transaction(:immediate) do
        number = @db.get_first_value('SELECT number FROM questions WHERE id = ? AND exam = ?', question_id, exam_id)
        raise ArgumentError, "Unknown question ID #{question_id.inspect}" unless number

        existing = find_for_user(exam_id: exam_id, user_id: user_id, number: number)
        next existing if existing

        @db.execute('INSERT INTO userquestions (exam, user, question) VALUES (?, ?, ?)', exam_id, user_id, question_id)
        find_for_user(exam_id: exam_id, user_id: user_id, number: number)
      end
    end

    def find_for_user(exam_id:, user_id:, number:)
      # Use the first assignment if an older bot issued more than one variant.
      row = @db.get_first_row(<<~SQL, exam_id, user_id, number)
        SELECT uq.id, uq.exam, uq.user, uq.question
        FROM userquestions uq
        JOIN questions q ON uq.question = q.id
        WHERE uq.exam = ? AND uq.user = ? AND q.number = ?
        ORDER BY uq.id LIMIT 1
      SQL
      UserQuestion.new(*row) if row
    end
  end

  class Answers
    def initialize(db)
      @db = db
    end

    def all
      @db.execute('SELECT id, uqid, answer FROM answers').map { |row| Answer.new(*row) }
    end

    def find_by_user_question(user_question_id)
      row = @db.get_first_row('SELECT id, uqid, answer FROM answers WHERE uqid = ?', user_question_id)
      Answer.new(*row) if row
    end

    def upsert(user_question_id:, text:)
      @db.transaction(:immediate) do
        existing = find_by_user_question(user_question_id)
        if existing
          @db.execute('UPDATE answers SET answer = ? WHERE id = ?', text, existing.id)
        else
          @db.execute('INSERT INTO answers (uqid, answer) VALUES (?, ?)', user_question_id, text)
        end
        find_by_user_question(user_question_id)
      end
    end

    def for_user(user_id, exam_id:)
      @db.execute(<<~SQL, user_id, exam_id).map { |row| Answer.new(*row) }
        SELECT a.id, a.uqid, a.answer FROM answers a
        JOIN userquestions uq ON uq.id = a.uqid
        WHERE uq.user = ? AND uq.exam = ?
      SQL
    end

    def users_with_answers(exam_id:)
      @db.execute(<<~SQL, UserStates.to_i(:nonexistent), exam_id).map { |row| User.new(*row) }
        SELECT DISTINCT u.id, u.userid, u.username, u.privlevel FROM users u
        JOIN userquestions uq ON u.id = uq.user
        JOIN answers a ON uq.id = a.uqid
        JOIN exam_memberships m ON m.exam = uq.exam AND m.user = u.id
        WHERE u.privlevel <> ? AND uq.exam = ?
        ORDER BY u.id
      SQL
    end
  end

  class ReviewAssignments
    def initialize(db)
      @db = db
    end

    def assign(reviewer_id:, user_question_id:)
      query = 'SELECT id, reviewer, uqid FROM userreviews WHERE reviewer = ? AND uqid = ?'
      @db.transaction(:immediate) do
        author_id = @db.get_first_value('SELECT user FROM userquestions WHERE id = ?', user_question_id)
        raise ArgumentError, 'A student cannot review their own answer' if author_id == reviewer_id

        row = @db.get_first_row(query, reviewer_id, user_question_id)
        next ReviewAssignment.new(*row) if row

        @db.execute('INSERT INTO userreviews (reviewer, uqid) VALUES (?, ?)', reviewer_id, user_question_id)
        ReviewAssignment.new(*@db.get_first_row(query, reviewer_id, user_question_id))
      end
    end

    def find_for_reviewer(id, reviewer_id:, exam_id: nil)
      row = @db.get_first_row(<<~SQL, id, reviewer_id, exam_id)
        SELECT ur.id, ur.reviewer, ur.uqid FROM userreviews ur
        JOIN userquestions uq ON uq.id = ur.uqid
        WHERE ur.id = ? AND ur.reviewer = ? AND ur.reviewer <> uq.user
          AND uq.exam = COALESCE(?, uq.exam)
      SQL
      ReviewAssignment.new(*row) if row
    end

    def reviewers_for_question(user_question_id)
      @db.execute(<<~SQL, user_question_id, UserStates.to_i(:nonexistent)).flatten
        SELECT DISTINCT ur.reviewer FROM userreviews ur
        JOIN userquestions uq ON uq.id = ur.uqid
        JOIN users reviewer ON reviewer.id = ur.reviewer
        WHERE ur.uqid = ? AND ur.reviewer <> uq.user AND reviewer.privlevel <> ?
        ORDER BY ur.reviewer
      SQL
    end

    def for_reviewer(reviewer_id, exam_id:)
      @db.execute(<<~SQL, reviewer_id, exam_id).map { |row| ReviewAssignment.new(*row) }
        SELECT ur.id, ur.reviewer, ur.uqid FROM userreviews ur
        JOIN userquestions uq ON uq.id = ur.uqid
        WHERE ur.reviewer = ? AND uq.exam = ? AND ur.reviewer <> uq.user
      SQL
    end

    def count_for_reviewer(reviewer_id, exam_id:)
      @db.get_first_value(<<~SQL, reviewer_id, exam_id)
        SELECT COUNT(*) FROM userreviews ur
        JOIN userquestions uq ON uq.id = ur.uqid
        WHERE ur.reviewer = ? AND uq.exam = ? AND ur.reviewer <> uq.user
      SQL
    end
  end

  class Reviews
    def initialize(db)
      @db = db
    end

    def upsert(assignment_id:, grade:, text:)
      @db.transaction(:immediate) do
        existing = find_by_assignment(assignment_id)
        if existing
          @db.execute('UPDATE reviews SET grade = ?, review = ? WHERE id = ?', grade, text, existing.id)
        else
          @db.execute('INSERT INTO reviews (revid, grade, review) VALUES (?, ?, ?)', assignment_id, grade, text)
        end
        find_by_assignment(assignment_id)
      end
    end

    def find_by_assignment(assignment_id)
      row = @db.get_first_row('SELECT id, revid, grade, review FROM reviews WHERE revid = ?', assignment_id)
      Review.new(*row) if row
    end

    def for_user_question(user_question_id)
      @db.execute(<<~SQL, user_question_id, UserStates.to_i(:nonexistent)).map { |row| Review.new(*row) }
        SELECT r.id, r.revid, r.grade, r.review FROM reviews r
        JOIN userreviews ur ON r.revid = ur.id
        JOIN userquestions uq ON uq.id = ur.uqid
        JOIN users reviewer ON reviewer.id = ur.reviewer
        WHERE ur.uqid = ? AND ur.reviewer <> uq.user AND reviewer.privlevel <> ?
      SQL
    end

    def for_reviewer(reviewer_id, exam_id:)
      @db.execute(<<~SQL, reviewer_id, exam_id).map { |row| Review.new(*row) }
        SELECT r.id, r.revid, r.grade, r.review FROM reviews r
        JOIN userreviews ur ON r.revid = ur.id
        JOIN userquestions uq ON uq.id = ur.uqid
        WHERE ur.reviewer = ? AND uq.exam = ?
      SQL
    end

    def count_for_reviewer(reviewer_id, exam_id:)
      @db.get_first_value(<<~SQL, reviewer_id, exam_id)
        SELECT COUNT(r.id) FROM reviews r
        JOIN userreviews ur ON r.revid = ur.id
        JOIN userquestions uq ON uq.id = ur.uqid
        WHERE ur.reviewer = ? AND uq.exam = ? AND ur.reviewer <> uq.user
      SQL
    end
  end

  class Deliveries
    def initialize(db)
      @db = db
    end

    def enqueue(exam_id, stage, chat_id, body)
      @db.execute('INSERT INTO deliveries (exam, stage, chat_id, body) VALUES (?, ?, ?, ?)',
                  exam_id, ExamStates.to_i(stage), chat_id, body)
    end

    def pending(exam_id, stage, chat_id: nil)
      @db.execute(<<~SQL, exam_id, ExamStates.to_i(stage), chat_id, chat_id)
        SELECT id, chat_id, body FROM deliveries
        WHERE exam = ? AND stage = ? AND sent = 0 AND (? IS NULL OR chat_id = ?)
        ORDER BY id
      SQL
    end

    def pending_count(exam_id, stage, chat_id: nil)
      @db.get_first_value(<<~SQL, exam_id, ExamStates.to_i(stage), chat_id, chat_id)
        SELECT COUNT(*) FROM deliveries
        WHERE exam = ? AND stage = ? AND sent = 0 AND (? IS NULL OR chat_id = ?)
      SQL
    end

    def planned?(exam_id, stage)
      @db.get_first_value('SELECT 1 FROM deliveries WHERE exam = ? AND stage = ? LIMIT 1',
                          exam_id, ExamStates.to_i(stage)) == 1
    end

    def wait_until
      @db.get_first_value('SELECT MAX(retry_after) FROM deliveries WHERE sent = 0').to_i
    end

    def sent(id)
      @db.execute('UPDATE deliveries SET sent = 1 WHERE id = ?', id)
    end

    def defer(id, until_time)
      @db.execute('UPDATE deliveries SET retry_after = ? WHERE id = ?', until_time, id)
    end

    def defer_pending(exam_id, stage, until_time)
      @db.execute(<<~SQL, until_time, exam_id, ExamStates.to_i(stage))
        UPDATE deliveries SET retry_after = MAX(retry_after, ?) WHERE exam = ? AND stage = ? AND sent = 0
      SQL
    end

    def reset(exam_id, stage)
      @db.execute('DELETE FROM deliveries WHERE exam = ? AND stage = ?', exam_id, ExamStates.to_i(stage))
    end
  end

  class TelegramExitOffsets
    def initialize(db)
      @db = db
    end

    def remember(bot_id, offset, expires_at)
      @db.execute('INSERT OR REPLACE INTO telegram_exit_offsets (bot_id, next_offset, expires_at) VALUES (?, ?, ?)',
                  bot_id, offset, expires_at)
    end

    def pending(bot_id, now)
      @db.get_first_value('SELECT next_offset FROM telegram_exit_offsets WHERE bot_id = ? AND expires_at > ?',
                          bot_id, now)
    end

    def confirmed(bot_id, offset)
      @db.execute('DELETE FROM telegram_exit_offsets WHERE bot_id = ? AND next_offset = ?', bot_id, offset)
    end
  end

  class ExamReports
    def initialize(db)
      @db = db
    end

    ANSWER_STATS = <<~SQL
      SELECT u.userid, u.username, COUNT(a.id), GROUP_CONCAT(DISTINCT q.number)
      FROM users u
      JOIN userquestions uq ON u.id = uq.user
      JOIN answers a ON uq.id = a.uqid
      JOIN questions q ON q.id = uq.question
      WHERE u.privlevel <> ? AND uq.exam = ?
      GROUP BY u.id
    SQL

    def answer_stats(exam_id)
      rows = @db.execute(ANSWER_STATS, UserStates.to_i(:nonexistent), exam_id)
      rows.map do |telegram_id, username, total, question_ids|
        { telegram_id: telegram_id, username: username, total_answers: total,
          answered_questions: question_ids&.split(',')&.map(&:to_i) || [] }
      end
    end

    REVIEW_STATS = <<~SQL
      SELECT u.userid, u.username, COUNT(r.id), GROUP_CONCAT(DISTINCT ur.uqid)
      FROM users u
      JOIN userreviews ur ON u.id = ur.reviewer
      JOIN reviews r ON ur.id = r.revid
      JOIN userquestions uq ON uq.id = ur.uqid
      WHERE u.privlevel <> ? AND uq.exam = ?
      GROUP BY u.id
    SQL

    def review_stats(exam_id)
      rows = @db.execute(REVIEW_STATS, UserStates.to_i(:nonexistent), exam_id)
      rows.map do |telegram_id, username, total, answer_ids|
        { telegram_id: telegram_id, username: username, total_reviews: total,
          reviewed_answers: answer_ids&.split(',')&.map(&:to_i) || [] }
      end
    end

    RECEIVED_REVIEWS = <<~SQL
      SELECT r.id, r.grade, r.review, rev.username, q.number
      FROM reviews r
      JOIN userreviews ur ON r.revid = ur.id
      JOIN users rev ON ur.reviewer = rev.id
      JOIN userquestions uq ON ur.uqid = uq.id
      JOIN users target ON uq.user = target.id
      JOIN questions q ON uq.question = q.id
      WHERE target.userid = ? AND uq.exam = ?
    SQL

    def reviews_received(telegram_id, exam_id:)
      @db.execute(RECEIVED_REVIEWS, telegram_id, exam_id).map do |id, grade, text, reviewer_name, question|
        { id: id, grade: grade, text: text, reviewer_name: reviewer_name, question: question }
      end
    end
  end
end
