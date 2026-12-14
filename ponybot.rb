#!/usr/bin/env ruby
# frozen_string_literal: true

#------------------------------------------------------------------------------
# ExamPonyBot
# SPDX-License-Identifier: AGPL-3.0-only
#------------------------------------------------------------------------------
# Telegram bot entry point. Parses options and dispatches incoming messages.
#------------------------------------------------------------------------------

require 'bundler/setup'
require 'optparse'
require 'telegram/bot'
require_relative 'lib/handlers'
require_relative 'lib/logged_telegram_api'
require_relative 'lib/telegram_exit'

def parse_options
  options = { dbname: 'exam.db' }

  OptionParser.new do |opts|
    opts.banner = 'Usage: ./ponybot.rb [options]'
    opts.on('-h', '--help', 'Prints this help.') { show_help(opts) }

    opts.on('-t', '--token TOKEN', 'Your bot token (mandatory)') do |v|
      options[:token] = v
    end

    opts.on('-b', '--database NAME', "Database name. Default: #{options[:dbname]}.") do |v|
      options[:dbname] = v
    end

    opts.on('--admin-id ID', 'Create the first instructor with this Telegram ID on startup.') do |id|
      raise OptionParser::InvalidArgument, 'expected a numeric Telegram ID' unless id.match?(/\A[1-9][0-9]{0,15}\z/)

      options[:admin_id] = id.to_i
    end

    opts.on('-v', '--[no-]verbose', 'Log incoming commands and diagnostics.') do |v|
      options[:verbose] = v
    end
  end.parse!

  raise 'You need to specify token' if options[:token].nil?

  options
end

def show_help(parser)
  puts parser
  exit
end

def process_update(handler, api, event)
  case event
  when Telegram::Bot::Types::Message
    return false unless event.from && event.chat.type == 'private'

    handler.process_message(api, event)
  when Telegram::Bot::Types::CallbackQuery
    handler.process_callback(api, event)
  end
rescue Telegram::Bot::Exceptions::ResponseError => e
  Logger.error("Telegram API error #{e.error_code} for user #{event.from.id}")
  false
rescue StandardError => e
  Logger.error("Unhandled error while processing update: #{e.class}")
  Logger.print(e.backtrace&.join("\n"))
  false
end

def announce_shutdown(shutdown, api, user)
  shutdown.remember
  api.send_message(chat_id: user.id, text: 'Bot is shutting down.')
rescue StandardError => e
  Logger.error("Could not announce Telegram shutdown (#{e.class})")
end

def run_bot(bot, handler, token)
  bot.options[:allowed_updates] = %w[message callback_query]
  api = LoggedTelegramApi.new(bot.api)
  shutdown = TelegramExit.new(bot, handler.dbl.telegram_exit_offsets, token)
  shutdown.resume

  loop do
    bot.listen do |event|
      next unless process_update(handler, api, event)

      announce_shutdown(shutdown, api, event.from)
      break
    end
    shutdown.confirm
    break
  rescue Faraday::SSLError,
         Faraday::ConnectionFailed,
         Faraday::TimeoutError,
         Net::OpenTimeout,
         Net::ReadTimeout,
         Errno::ECONNRESET,
         EOFError => e
    Logger.error("Telegram connection error: #{e.class}: #{e.message}")
  end
end

def main
  $stdout.sync = true
  $stderr.sync = true
  options = parse_options
  Logger.verbose = options[:verbose]
  Handler.new(options[:dbname], admin_id: options[:admin_id]) do |handler|
    abort 'Specify --admin-id ID to initialize the instructor for this database' unless handler.dbl.users.administrator?

    Telegram::Bot::Client.run(options[:token]) { |bot| run_bot(bot, handler, options[:token]) }
  end
end

main
