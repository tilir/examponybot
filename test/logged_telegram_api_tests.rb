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
  let(:handshake_error) do
    Faraday::SSLError.new('SSL_connect returned=1 errno=0 state=error: unexpected eof while reading')
  end

  it 'logs registration and question messages with their destination in normal mode' do
    handler = Handler.new(':memory:', admin_id: 100)
    api = LoggedTelegramApi.new(PseudoApi.new)
    teacher = PseudoTGUser.new(100, 'Teacher')
    student = PseudoTGUser.new(200, 'Student')
    chat = PseudoChat.new(1)

    handler.dbl.exams.create('exam')
    stdout, stderr = capture_io do
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/enterexam exam'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/register'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/addquestion 1 1 Explain binary search.'))
      handler.process_message(api, PseudoMessage.new(student, chat, '/enter exam'))
      handler.process_message(api, PseudoMessage.new(student, chat, '/register'))
      handler.process_message(api, PseudoMessage.new(teacher, chat, '/startexam'))
    end

    assert_includes stdout, 'Telegram sent to chat 100: message "User 100 name changed from 100 to Teacher"'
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

  it 'retries the same message after a TLS handshake EOF' do
    telegram = PseudoApi.new
    api = LoggedTelegramApi.new(telegram)
    delays = []
    requests = []
    send_message = lambda do |**message|
      requests << message
      raise handshake_error if requests.one?

      :sent
    end

    stdout, stderr = capture_io do
      telegram.stub(:send_message, send_message) do
        api.stub(:sleep, ->(delay) { delays << delay }) do
          assert_equal :sent, api.send_message(chat_id: 200, text: 'Question')
        end
      end
    end

    assert_equal [{ chat_id: 200, text: 'Question' }] * 2, requests
    assert_equal [0.25], delays
    assert_equal "Telegram sent to chat 200: message \"Question\"\n", stdout
    assert_includes stderr, 'Telegram TLS handshake interrupted for chat 200'
  end

  it 'continues sending questions to other students after exhausting TLS retries' do
    handler = Handler.new(':memory:', admin_id: 100)
    telegram = PseudoApi.new
    api = LoggedTelegramApi.new(telegram)
    teacher = PseudoTGUser.new(100, 'Teacher')
    chat = PseudoChat.new(1)
    handler.dbl.exams.create('exam')
    handler.process_message(telegram, PseudoMessage.new(teacher, chat, '/enterexam exam'))
    handler.process_message(telegram, PseudoMessage.new(teacher, chat, '/addquestion 1 1 Explain binary search.'))
    [200, 300].each do |id|
      student = PseudoTGUser.new(id, "Student#{id}")
      handler.process_message(telegram, PseudoMessage.new(student, chat, '/enter exam'))
      handler.process_message(telegram, PseudoMessage.new(student, chat, '/register'))
    end

    requests = []
    send_message = lambda do |**message|
      requests << message
      raise handshake_error if message[:chat_id] == 200
    end

    stdout, stderr = capture_io do
      telegram.stub(:send_message, send_message) do
        api.stub(:sleep, nil) { handler.process_message(api, PseudoMessage.new(teacher, chat, '/startexam')) }
      end
    end

    assert_equal([100, 200, 200, 200, 300, 100], requests.map { |message| message[:chat_id] })
    assert_includes stdout, 'Telegram sent to chat 300: message "Question 1, variant 1: Explain binary search."'
    refute_includes stdout, 'Telegram sent to chat 200'
    assert_includes stderr, 'Telegram send failed for chat 200: Faraday::SSLError - SSL_connect'
    assert_equal 2, handler.dbl.user_questions.all.size
  ensure
    handler&.shutdown
  end

  it 'logs other TLS failures without retrying' do
    telegram = PseudoApi.new
    api = LoggedTelegramApi.new(telegram)
    send_message = ->(**) { raise Faraday::SSLError, 'SSL_read: unexpected eof while reading' }

    stdout, stderr = capture_io do
      telegram.stub(:send_message, send_message) do
        api.stub(:sleep, ->(*) { flunk 'Retried a send after a TLS read error' }) do
          assert_nil api.send_message(chat_id: 200, text: 'Question')
        end
      end
    end

    assert_empty stdout
    assert_includes stderr, 'Telegram send failed for chat 200: Faraday::SSLError - SSL_read'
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
