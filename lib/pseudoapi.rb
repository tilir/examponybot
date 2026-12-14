# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Fake Telegram API and message objects for tests and offline imports.
#------------------------------------------------------------------------------

require_relative 'logger'

# Configure once at the beginning (disable for clean test output)
Logger.set_verbose(false)

class PseudoApi
  attr_reader :text

  def initialize
    @text = String.new
  end

  def text!
    @text.tap { @text = String.new }
  end

  def send_message(chat_id:, text:, **options)
    @text << "#{chat_id} : #{text}\n"
    Logger.print @text
    { chat_id: chat_id, text: text, **options }
  end
end

class PseudoTGUser
  attr_accessor :id, :username

  def initialize(id, username)
    @id = id
    @username = username
  end
end

class PseudoChat
  attr_accessor :id

  def initialize(id)
    @id = id
  end
end

class PseudoMessage
  attr_accessor :from, :chat, :text

  def initialize(from, chat, text)
    @from = from
    @chat = chat
    @text = text
  end
end
