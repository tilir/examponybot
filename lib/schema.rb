# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Defines the SQLite schema and formats database dumps.
#------------------------------------------------------------------------------

#
# Database Schema Relationships:
#
# users ||--o{ userquestions : "user→id"
#           | id (PK)
#           | userid (UNIQUE, Telegram ID)
#           | username
#           | privlevel (0-privileged, 1-regular, 2-nonexistent)
#
# questions ||--o{ userquestions : "question→id"
#             | id (PK)
#             | number (question #)
#             | variant (version #)
#             | question (text)
#             UNIQUE(number, variant)
#
# exams ||--o{ userquestions : "exam→id"
#         | id (PK)
#         | state (0-stopped, 1-answering, 2-reviewing, 3-grading)
#         | name
#
# userquestions }o--|| answers : "uqid→id"
#                  | id (PK)
#                  | exam_id (FK)
#                  | user_id (FK)
#                  | question_id (FK)
#
# userquestions }o--|| userreviews : "uqid→id"
#
# userreviews }o--|| reviews : "revid→id"
#               | id (PK)
#               | reviewer_id (FK to users)
#               | uqid (FK to userquestions)
#
# reviews
#       | id (PK)
#       | revid (FK to userreviews)
#       | grade (1-10)
#       | review (text)
#
# Key Business Rules:
# 1. Each exam has multiple user-question assignments
# 2. Each user-question pair has exactly one answer
# 3. The peer-review workflow assigns two other students to each answer.
# 4. Question variants are randomized per user
# 5. Privilege levels control command access
#
#------------------------------------------------------------------------------

class DBLayerError < StandardError
end

module Schema
  private

  def prepare_schema(db)
    migrating = legacy_question_bank?(db)
    db.execute("PRAGMA foreign_keys = #{migrating ? 'OFF' : 'ON'}")
    db.transaction(:immediate) do
      if migrating && legacy_question_bank?(db)
        migrate_question_bank(db)
        create_schema(db)
        migrate_exam_memberships(db)
        validate_migrated_links(db)
      else
        create_schema(db)
      end
      add_paused_state(db)
    end
    db.execute('PRAGMA foreign_keys = ON')
  end

  def validate_migrated_links(db)
    return if db.execute('PRAGMA foreign_key_check').empty?

    raise DBLayerError, 'Legacy database contains invalid foreign keys'
  end

  def add_paused_state(db)
    return if db.execute('PRAGMA table_info(exams)').any? { |column| column[1] == 'paused_state' }

    db.execute('ALTER TABLE exams ADD COLUMN paused_state INTEGER')
  end

  def create_schema(db)
    db.execute_batch <<-SQL
    CREATE TABLE IF NOT EXISTS users (
      id INTEGER PRIMARY KEY,
      userid INTEGER UNIQUE,
      username TEXT,
      privlevel INTEGER
    );

    CREATE TABLE IF NOT EXISTS exams (
      id INTEGER PRIMARY KEY,
      state INTEGER NOT NULL,
      name TEXT NOT NULL COLLATE NOCASE UNIQUE,
      type TEXT NOT NULL DEFAULT 'peer_review',
      paused_state INTEGER
    );

    CREATE TABLE IF NOT EXISTS questions (
      id INTEGER PRIMARY KEY,
      exam INTEGER NOT NULL REFERENCES exams(id) ON DELETE CASCADE,
      number INTEGER NOT NULL,
      variant INTEGER NOT NULL,
      question TEXT NOT NULL,
      UNIQUE(exam, number, variant),
      UNIQUE(id, exam)
    );

    CREATE TABLE IF NOT EXISTS exam_memberships (
      exam INTEGER NOT NULL REFERENCES exams(id) ON DELETE CASCADE,
      user INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      PRIMARY KEY (exam, user)
    );

    CREATE TABLE IF NOT EXISTS userquestions (
      id INTEGER PRIMARY KEY,
      exam INTEGER REFERENCES exams(id) ON DELETE CASCADE,
      user INTEGER REFERENCES users(id) ON DELETE CASCADE,
      question INTEGER NOT NULL,
      FOREIGN KEY (question, exam) REFERENCES questions(id, exam) ON DELETE CASCADE
    );

    CREATE TABLE IF NOT EXISTS answers (
      id INTEGER PRIMARY KEY,
      uqid INTEGER REFERENCES userquestions(id) ON DELETE CASCADE,
      answer TEXT
    );

    CREATE TABLE IF NOT EXISTS userreviews (
      id INTEGER PRIMARY KEY,
      reviewer INTEGER REFERENCES users(id) ON DELETE CASCADE,
      uqid INTEGER REFERENCES userquestions(id) ON DELETE CASCADE
    );

    CREATE TABLE IF NOT EXISTS reviews (
      id INTEGER PRIMARY KEY,
      revid INTEGER REFERENCES userreviews(id) ON DELETE CASCADE,
      grade INTEGER,
      review TEXT
    );

    CREATE TABLE IF NOT EXISTS exam_question_banks (
      exam INTEGER PRIMARY KEY REFERENCES exams(id) ON DELETE CASCADE,
      question_count INTEGER NOT NULL CHECK (question_count >= 0),
      registration_closed INTEGER NOT NULL DEFAULT 0 CHECK (registration_closed IN (0, 1))
    );

    CREATE TABLE IF NOT EXISTS deliveries (
      id INTEGER PRIMARY KEY,
      exam INTEGER NOT NULL REFERENCES exams(id) ON DELETE CASCADE,
      stage INTEGER NOT NULL,
      chat_id INTEGER NOT NULL,
      body TEXT NOT NULL,
      retry_after INTEGER NOT NULL DEFAULT 0,
      sent INTEGER NOT NULL DEFAULT 0 CHECK (sent IN (0, 1))
    );
    CREATE INDEX IF NOT EXISTS pending_deliveries ON deliveries (exam, stage, sent, id);

    CREATE TABLE IF NOT EXISTS telegram_exit_offsets (
      bot_id TEXT PRIMARY KEY NOT NULL,
      next_offset INTEGER NOT NULL,
      expires_at INTEGER NOT NULL
    );

    INSERT OR IGNORE INTO exam_question_banks (exam, question_count, registration_closed)
      SELECT e.id, COALESCE((SELECT MAX(number) FROM questions q WHERE q.exam = e.id), 0),
        CASE WHEN e.state IN (2, 3) OR EXISTS (
          SELECT 1 FROM userreviews ur JOIN userquestions uq ON uq.id = ur.uqid WHERE uq.exam = e.id
        ) THEN 1 ELSE 0 END
      FROM exams e
      WHERE e.state <> 0 OR EXISTS (SELECT 1 FROM userquestions uq WHERE uq.exam = e.id);
    SQL
  end

  def legacy_question_bank?(db)
    columns = db.execute('PRAGMA table_info(questions)').map { |column| column[1] }
    !columns.empty? && !columns.include?('exam')
  end

  def migrate_question_bank(db)
    if db.get_first_value('SELECT COUNT(*) FROM exams') > 1
      raise DBLayerError, 'Cannot infer question ownership in a legacy database containing multiple exams'
    end

    db.execute_batch <<~SQL
      ALTER TABLE exams ADD COLUMN type TEXT NOT NULL DEFAULT 'peer_review';
      CREATE UNIQUE INDEX exam_names ON exams (name COLLATE NOCASE);
      INSERT INTO exams (state, name)
        SELECT 0, 'exam' WHERE NOT EXISTS (SELECT 1 FROM exams) AND EXISTS (SELECT 1 FROM questions);

      CREATE TABLE scoped_questions (
        id INTEGER PRIMARY KEY,
        exam INTEGER NOT NULL REFERENCES exams(id) ON DELETE CASCADE,
        number INTEGER NOT NULL,
        variant INTEGER NOT NULL,
        question TEXT NOT NULL,
        UNIQUE(exam, number, variant),
        UNIQUE(id, exam)
      );
      INSERT INTO scoped_questions (id, exam, number, variant, question)
        SELECT q.id, e.id, q.number, q.variant, q.question FROM questions q CROSS JOIN exams e;
      DROP TABLE questions;
      ALTER TABLE scoped_questions RENAME TO questions;

      CREATE TABLE scoped_userquestions (
        id INTEGER PRIMARY KEY,
        exam INTEGER NOT NULL REFERENCES exams(id) ON DELETE CASCADE,
        user INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        question INTEGER NOT NULL,
        FOREIGN KEY (question, exam) REFERENCES questions(id, exam) ON DELETE CASCADE
      );
      INSERT INTO scoped_userquestions SELECT id, exam, user, question FROM userquestions;
      DROP TABLE userquestions;
      ALTER TABLE scoped_userquestions RENAME TO userquestions;
    SQL
  end

  def migrate_exam_memberships(db)
    db.execute(<<~SQL, UserStates.to_i(:regular))
      INSERT INTO exam_memberships (exam, user)
      SELECT e.id, u.id FROM exams e CROSS JOIN users u WHERE u.privlevel = ?
    SQL
  end

  def log_database_contents(db)
    tables = %w[
      users
      questions
      exams
      exam_memberships
      userquestions
      answers
      userreviews
      reviews
      exam_question_banks
      deliveries
    ]

    result = String.new

    tables.each do |table|
      result << "--- Table: #{table} ---\n"
      rows = db.execute("SELECT * FROM #{table}")
      columns = db.execute("PRAGMA table_info(#{table})").map { |col| col[1] }

      if rows.empty?
        result << '(empty)\n'
      else
        rows.each_with_index do |row, idx|
          row_hash = columns.zip(row).to_h
          result << "#{idx + 1}. #{row_hash.inspect}\n"
        end
      end

      result << "---\n"
    end
    result
  end
end
