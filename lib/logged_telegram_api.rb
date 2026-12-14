# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Logs outgoing Telegram messages and documents with their destination chat.
#------------------------------------------------------------------------------

require 'faraday'
require_relative 'logger'
require_relative 'telegram_text'

class LoggedTelegramApi
  HANDSHAKE_RETRY_DELAYS = [0.25, 0.5].freeze

  def initialize(api)
    @api = api
  end

  def send_message(chat_id:, text:, **options)
    TelegramText.chunks(text).reduce(nil) do |_, part|
      response = log_send(chat_id, "message #{part.inspect}") do
        @api.send_message(chat_id: chat_id, text: part, **options)
      end
      break unless response

      response
    end
  end

  def send_document(chat_id:, document:, **options)
    caption = options[:caption]
    description = caption ? "document #{caption.inspect}" : 'document'
    log_send(chat_id, description) do
      @api.send_document(chat_id: chat_id, document: document, **options)
    end
  end

  def answer_callback_query(callback_query_id:)
    @api.answer_callback_query(callback_query_id: callback_query_id)
  end

  private

  def log_send(chat_id, description, &request)
    response = send_with_handshake_retry(chat_id, &request)
  rescue Faraday::SSLError => e
    Logger.error("Telegram send failed for chat #{chat_id}: #{e.class} - #{e.message}")
    nil
  rescue StandardError => e
    Logger.error("Telegram send failed for chat #{chat_id}: #{e.class}")
    raise
  else
    Logger.info("Telegram sent to chat #{chat_id}: #{description}")
    response
  end

  def send_with_handshake_retry(chat_id)
    delays = HANDSHAKE_RETRY_DELAYS.dup
    begin
      yield
    rescue Faraday::SSLError => e
      # SSL_connect failed before the request was sent. An EOF during a read is ambiguous.
      delay = delays.shift
      raise unless delay && e.message.match?(/\bSSL_connect\b.*unexpected eof while reading/i)

      Logger.error("Telegram TLS handshake interrupted for chat #{chat_id}, retrying send in #{delay}s")
      sleep(delay)
      retry
    end
  end
end
