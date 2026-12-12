# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Tests for outbound Telegram logging and forwarding of API calls.
#------------------------------------------------------------------------------

require 'minitest/autorun'
require 'minitest/mock'
require 'handlers'
require 'logged_telegram_api'
require 'pseudoapi'

describe LoggedTelegramApi do
  it 'logs registration and question messages with their destination in normal mode' do
    handler = Handler.new(':memory:')
    api = LoggedTelegramApi.new(PseudoApi.new)
    teacher = PseudoTGUser.new(100, 'Teacher')
    student = PseudoTGUser.new(200, 'Student')
    chat = PseudoChat.new(1)

    stdout, stderr = capture_io do
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/register'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/addexam'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/addquestion 1 1 Explain binary search.'))
      handler.process_message(api, PseudoMessage.new(student, chat, '/register'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/startexam'))
    end

    assert_includes stdout, 'Telegram sent to chat 100: message "User 100 registered as privileged: Teacher"'
    assert_includes stdout, 'Telegram sent to chat 200: message "User 200 registered as regular: Student"'
    assert_includes stdout, 'Telegram sent to chat 200: message "Question 1, variant 1: Explain binary search."'
    assert_empty stderr
  ensure
    handler&.shutdown
  end

  it 'logs multiline text and forwards options and the API response' do
    telegram = Minitest::Mock.new
    response = Object.new
    text = "Review assignment: 7\nReview the answer below."
    telegram.expect(:send_message, response, chat_id: 200, text: text, disable_notification: true)
    api = LoggedTelegramApi.new(telegram)

    stdout, = capture_io do
      actual = api.send_message(chat_id: 200, text: text, disable_notification: true)

      assert_same response, actual
    end

    assert_equal "Telegram sent to chat 200: message #{text.inspect}\n", stdout
    telegram.verify
  end

  it 'logs failed sends as errors and propagates the original exception' do
    telegram = Object.new
    def telegram.send_message(**)
      raise IOError, 'connection closed'
    end
    api = LoggedTelegramApi.new(telegram)

    stdout, stderr = capture_io do
      error = assert_raises(IOError) { api.send_message(chat_id: 200, text: 'Question') }

      assert_equal 'connection closed', error.message
    end

    assert_empty stdout
    assert_equal "Telegram send failed for chat 200: IOError\n", stderr
  end

  it 'logs a document caption and forwards the upload' do
    telegram = Minitest::Mock.new
    document = Object.new
    telegram.expect(:send_document, nil, chat_id: 100, document: document, caption: 'DB Dump')
    api = LoggedTelegramApi.new(telegram)

    stdout, = capture_io { api.send_document(chat_id: 100, document: document, caption: 'DB Dump') }

    assert_equal "Telegram sent to chat 100: document \"DB Dump\"\n", stdout
    telegram.verify
  end
end
