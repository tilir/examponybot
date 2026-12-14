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
# 3. Each answer receives 2-3 reviews (N_REVIEWERS)
# 4. Question variants are randomized per user
# 5. Privilege levels control command access
#
#------------------------------------------------------------------------------

class DBLayerError < StandardError
end

module Schema
  private

  def create_schema(db)
    db.execute_batch <<-SQL
    CREATE TABLE IF NOT EXISTS users (
      id INTEGER PRIMARY KEY,
      userid INTEGER UNIQUE,
      username TEXT,
      privlevel INTEGER
    );

    CREATE TABLE IF NOT EXISTS questions (
      id INTEGER PRIMARY KEY,
      number INTEGER,
      variant INTEGER,
      question TEXT,
      UNIQUE(number, variant) ON CONFLICT REPLACE
    );

    CREATE TABLE IF NOT EXISTS exams (
      id INTEGER PRIMARY KEY,
      state INTEGER,
      name TEXT
    );

    CREATE TABLE IF NOT EXISTS userquestions (
      id INTEGER PRIMARY KEY,
      exam INTEGER REFERENCES exams(id) ON DELETE CASCADE,
      user INTEGER REFERENCES users(id) ON DELETE CASCADE,
      question INTEGER REFERENCES questions(id) ON DELETE CASCADE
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

    INSERT OR IGNORE INTO exam_question_banks (exam, question_count, registration_closed)
      SELECT e.id, COALESCE((SELECT MAX(number) FROM questions), 0),
        CASE WHEN e.state IN (2, 3) OR EXISTS (
          SELECT 1 FROM userreviews ur JOIN userquestions uq ON uq.id = ur.uqid WHERE uq.exam = e.id
        ) THEN 1 ELSE 0 END
      FROM exams e
      WHERE e.state <> 0 OR EXISTS (SELECT 1 FROM userquestions uq WHERE uq.exam = e.id);
    SQL
  end

  def log_database_contents(db)
    tables = %w[
      users
      questions
      exams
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
