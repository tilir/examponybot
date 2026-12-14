# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Confirms the /exit update with Telegram before shutdown.
#------------------------------------------------------------------------------

require 'digest'
require 'telegram/bot'
require_relative 'logger'

class TelegramExit
  UPDATE_RETENTION_SECONDS = 86_400

  def initialize(bot, offsets, token)
    @bot = bot
    @offsets = offsets
    @bot_id = token[/\A\d+(?=:)/] || Digest::SHA256.hexdigest(token)
  end

  def resume
    offset = @offsets.pending(@bot_id, Time.now.to_i)
    return unless offset

    @bot.options[:offset] = offset
    confirm(offset)
  end

  def remember
    @offsets.remember(@bot_id, @bot.options.fetch(:offset), Time.now.to_i + UPDATE_RETENTION_SECONDS)
  end

  def confirm(offset = @bot.options.fetch(:offset))
    # Telegram confirms only updates below offset. A later update returned here stays queued.
    @bot.api.get_updates(offset: offset, limit: 1, timeout: 0)
    @offsets.confirmed(@bot_id, offset)
  rescue Telegram::Bot::Exceptions::ResponseError, Faraday::Error, IOError, SystemCallError => e
    Logger.error("Could not confirm Telegram shutdown update (#{e.class}); will resume at offset #{offset}")
  end
end
