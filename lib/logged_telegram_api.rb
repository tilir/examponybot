# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Logs outgoing Telegram messages and documents with their destination chat.
#------------------------------------------------------------------------------

require_relative 'logger'

class LoggedTelegramApi
  def initialize(api)
    @api = api
  end

  def send_message(chat_id:, text:, **options)
    log_send(chat_id, "message #{text.inspect}") do
      @api.send_message(chat_id: chat_id, text: text, **options)
    end
  end

  def send_document(chat_id:, document:, **options)
    caption = options[:caption]
    description = caption ? "document #{caption.inspect}" : 'document'
    log_send(chat_id, description) do
      @api.send_document(chat_id: chat_id, document: document, **options)
    end
  end

  private

  def log_send(chat_id, description)
    response = yield
  rescue StandardError => e
    Logger.error("Telegram send failed for chat #{chat_id}: #{e.class}")
    raise
  else
    Logger.info("Telegram sent to chat #{chat_id}: #{description}")
    response
  end
end
