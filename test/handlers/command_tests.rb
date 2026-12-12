# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for Telegram command handling and registration.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/spec'
require 'minitest/mock'
require 'ostruct'
require 'handlers'

# Configure once at the beginning (disable for clean test output)
Logger.set_verbose(false)

describe Handler::Command do
  let(:dbname) { ':memory:' }
  let(:dbl) { DBLayer.new(dbname) }
  let(:tguser) { OpenStruct.new(id: 123, username: 'testuser') }

  before do
    dbl.clear_all! if dbl.respond_to?(:clear_all!)
  end

  it 'registers the first user as privileged' do
    assert_predicate dbl.users, :empty?
    mock_api = Minitest::Mock.new
    cmd = Handler::Command.new(mock_api, tguser, dbl)
    mock_api.expect(:send_message, nil) do |h|
      # puts ""
      # puts "+++ #{h[:text]}"
      h[:chat_id] == tguser.id && h[:text].include?('Test Name')
    end

    cmd.register('Test Name')

    dbuser = dbl.users.find_by_telegram_id(tguser.id)

    assert_equal :privileged, UserStates.to_sym(dbuser.privlevel)
    assert_equal 'Test Name', dbuser.username
    mock_api.verify
  end

  it 'registers next users as regular' do
    mock_api = Minitest::Mock.new
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == tguser.id && h[:text].include?('First')
    end
    Handler::Command.new(mock_api, tguser, dbl).register('First')

    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == tguser.id && h[:text].include?('added')
    end
    Handler::PrivilegedCommand.new(mock_api, tguser, dbl).addexam

    tguser2 = OpenStruct.new(id: 456, username: 'second')

    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == tguser2.id && h[:text].include?('XXX')
    end
    Handler::Command.new(mock_api, tguser2, dbl).register('XXX')

    dbuser = dbl.users.find_by_telegram_id(tguser2.id)

    assert_equal :regular, UserStates.to_sym(dbuser.privlevel)
    mock_api.verify
  end

  it 'uses username if name is not given' do
    mock_api = Minitest::Mock.new

    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('testuser')
    end

    cmd = Handler::Command.new(mock_api, tguser, dbl)
    cmd.register

    assert_equal 'testuser', dbl.users.find_by_telegram_id(tguser.id).username
    mock_api.verify
  end

  it 'uses userid as fallback name' do
    tguser_no_username = OpenStruct.new(id: 123, username: nil)
    mock_api = Minitest::Mock.new
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('123')
    end

    cmd = Handler::Command.new(mock_api, tguser_no_username, dbl)
    cmd.register

    assert_equal '123', dbl.users.find_by_telegram_id(tguser.id).username
    mock_api.verify
  end

  it 'assigns questions when a student registers with a new name during the exam' do
    exam = dbl.exams.create('exam')
    dbl.exams.set_state(exam.id, :answering)
    user = dbl.users.upsert(telegram_id: 123, level: :regular, name: 'user')

    dbl.questions.upsert(number: 1, variant: 1, text: 'Q1')
    dbl.questions.upsert(number: 2, variant: 1, text: 'Q2')
    dbl.questions.upsert(number: 1, variant: 2, text: 'Q3')
    dbl.questions.upsert(number: 2, variant: 2, text: 'Q4')

    assert_equal 2, dbl.questions.n_questions
    assert_equal 2, dbl.questions.n_variants
    refute_predicate dbl.exams, :empty?
    assert(dbl.users.regular.any? { |u| u.userid == user.userid })

    exam = dbl.exams.find_by_name('exam')

    refute_equal exam.state, :stopped

    mock_api = Minitest::Mock.new
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('name changed')
    end
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('Question 1, variant')
    end
    mock_api.expect(:send_message, nil) do |h|
      h[:chat_id] == 123 && h[:text].include?('Question 2, variant')
    end

    cmd = Handler::Command.new(mock_api, tguser, dbl)
    cmd.register
    mock_api.verify
  end
end
