# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Manages the SQLite connection, transactions, and access to collections.
#------------------------------------------------------------------------------

require 'sqlite3'
require_relative 'dbcollections'
require_relative 'schema'
require_relative 'logger'

class DBLayer
  include Schema

  def initialize(dbname)
    @dbname = dbname
    setup_database
    initialize_collections
  end

  def clear_all!
    Logger.print 'Clear all'
    if in_memory_db? || @db.nil?
      reconnect_database
    else
      clear_tables
    end
  end

  # SQL interface used by the collections
  def execute(query, *params)
    safe_sql { @db.execute(query, params) }
  end

  def get_first_row(query, *params)
    safe_sql { @db.get_first_row(query, params) }
  end

  def get_first_value(query, *params)
    safe_sql { @db.get_first_value(query, params) }
  end

  def transaction(mode = nil, &block)
    safe_sql do
      if block && @db.transaction_active?
        block.call(@db)
      else
        @db.transaction(mode, &block)
      end
    end
  end

  def dumpdb
    log_database_contents @db if @db
  end

  attr_reader :users, :questions, :exams, :user_questions, :answers, :review_assignments, :reviews, :reports,
              :deliveries, :memberships, :telegram_exit_offsets

  def reload
    raise ArgumentError, 'Cannot reload an in-memory database' if in_memory_db?

    reconnect_database
  end

  def close
    @db&.close
  end

  private

  def setup_database
    replacement = SQLite3::Database.new(@dbname)
    replacement.results_as_hash = false
    prepare_schema(replacement)
    @db = replacement
  rescue StandardError
    replacement&.close
    raise
  end

  def reconnect_database
    previous = @db
    setup_database
    previous&.close
  end

  def clear_tables
    transaction do
      execute('PRAGMA defer_foreign_keys = ON')
      user_tables.each { |table| execute("DELETE FROM \"#{table.gsub('"', '""')}\"") }
    end
  end

  def user_tables
    execute("SELECT name FROM sqlite_master WHERE type='table'")
      .flatten
      .reject { |t| t.start_with?('sqlite_') }
  end

  def in_memory_db?
    @dbname == ':memory:'
  end

  def initialize_collections
    @users = DBCollections::Users.new(self)
    @questions = DBCollections::Questions.new(self)
    @exams = DBCollections::Exams.new(self)
    @user_questions = DBCollections::UserQuestions.new(self)
    @answers = DBCollections::Answers.new(self)
    @review_assignments = DBCollections::ReviewAssignments.new(self)
    @reviews = DBCollections::Reviews.new(self)
    @reports = DBCollections::ExamReports.new(self)
    @deliveries = DBCollections::Deliveries.new(self)
    @memberships = DBCollections::ExamMemberships.new(self)
    @telegram_exit_offsets = DBCollections::TelegramExitOffsets.new(self)
  end

  def safe_sql
    yield
  rescue SQLite3::Exception => e
    Logger.print "SQL Error: #{e.message}"
    Logger.print "Query: #{e.query}" if e.respond_to?(:query)
    raise DBLayerError, 'Database operation failed'
  end
end
