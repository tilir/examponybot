# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Sends queued exam messages and records Telegram acknowledgements.
#------------------------------------------------------------------------------

require 'telegram/bot'
require_relative 'telegram_text'
require_relative 'logger'

class ExamDeliveries
  def initialize(db, api, exam_id, stage, label: nil)
    @store = db.deliveries
    @api = api
    @exam_id = exam_id
    @stage = stage
    @label = label
  end

  def enqueue(chat_id, text)
    text = "[#{@label}] #{text}" if @label
    TelegramText.chunks(text).each { |part| @store.enqueue(@exam_id, @stage, chat_id, part) }
  end

  def drain(chat_id: nil, &)
    notify(&) if block_given?
    messages = @store.pending(@exam_id, @stage, chat_id: chat_id)
    return messages.size if rate_limited?

    blocked = Set.new
    messages.each do |id, recipient, body|
      next if blocked.include?(recipient)

      outcome = deliver(id, recipient, body)
      break if outcome == :rate_limited

      blocked.add(recipient) unless outcome == :sent
    end
    @store.pending_count(@exam_id, @stage, chat_id: chat_id)
  end

  def rate_limited?
    @store.wait_until > Time.now.to_i
  end

  private

  def notify
    yield
  rescue Telegram::Bot::Exceptions::ResponseError => e
    Logger.error("Telegram rejected exam notification (#{e.error_code})")
    @store.defer_pending(@exam_id, @stage, retry_at(e)) if e.error_code.to_i == 429
  rescue Faraday::Error, IOError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout => e
    Logger.error("Telegram exam notification failed (#{e.class})")
  end

  def deliver(id, recipient, body)
    return unless @api.send_message(chat_id: recipient, text: body)

    @store.sent(id)
    :sent
  rescue Telegram::Bot::Exceptions::ResponseError => e
    handle_rejection(id, recipient, e)
  rescue Faraday::Error, IOError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout => e
    Logger.error("Telegram delivery #{id} failed for chat #{recipient} (#{e.class})")
    nil
  end

  def handle_rejection(id, recipient, error)
    Logger.error("Telegram rejected queued message #{id} for chat #{recipient} (#{error.error_code})")
    return unless error.error_code.to_i == 429

    @store.defer(id, retry_at(error))
    :rate_limited
  end

  def retry_at(error)
    parameters = error.data['parameters'] || {}
    delay = [parameters.fetch('retry_after', 1).to_i, 1].max
    Time.now.to_i + delay + 1
  end
end
